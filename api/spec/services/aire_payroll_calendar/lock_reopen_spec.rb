# frozen_string_literal: true

require "rails_helper"

# Reopen lock: an admin reopens an AIRE period time tracking already locked
# (Oct 1-15, payday Oct 31, locked Oct 22 at 5:00 PM Guam), so managers can
# approve more time before it locks again. Double-pay safety first.
RSpec.describe AirePayrollCalendar::LockReopen do
  include_context "aire cutoff change fixture"

  let(:calendar) { pay_period.aire_payroll_calendar_period }
  let(:new_cutoff) { guam.local(2026, 10, 27, 17) }
  let(:old_batch_id) { "AIRE-PAY-20261022-OLD000000001" }
  let(:manager) { create(:user, company: company, organization: company.organization, role: "manager") }

  # AIRE's finalization event for a batch, received and verified.
  def receive_batch!(publication, batch_id, cutoff_at:, event_id: SecureRandom.uuid)
    payload = {
      "schema_version" => "1.0", "event_id" => event_id, "event_type" => "payroll_batch.finalized",
      "occurred_at" => (cutoff_at + 1.minute).iso8601, "source" => "aire_services",
      "payroll_period" => publication.payload.except("schema_version").merge(
        "external_pay_period_id" => calendar.external_pay_period_id, "status" => "finalized", "cutoff_state" => "finalized",
        "payroll_batch_id" => batch_id
      ),
      "payroll_batch" => {
        "id" => batch_id, "checksum" => Digest::SHA256.hexdigest(batch_id), "schema_version" => "2.0",
        "start_date" => "2026-10-01", "end_date" => "2026-10-15", "cutoff_at" => cutoff_at.iso8601,
        "finalized_at" => (cutoff_at + 1.minute).iso8601, "summary" => {}, "issues" => {}
      }
    }
    event = deliver_event(payload)
    event.update_columns(verification_status: "verified", verified_at: Time.current, next_verification_attempt_at: nil)
    [ event, payload ]
  end

  def deliver_event(payload)
    AirePayrollEvents::Receiver.new(payload: payload, shared_secret: source.shared_secret, idempotency_key: payload.fetch("event_id")).call.event
  end

  # Sends the batch the admin was shown, as the dialog does: the live one.
  def reopen!(cutoff_at: new_cutoff, reason: "Give managers more time to approve the 35 pending shifts", actor: org_admin, **options)
    options[:expected_payroll_batch_id] = calendar.reload.latest_live_event&.payroll_batch_id unless options.key?(:expected_payroll_batch_id)
    described_class.new(pay_period: pay_period, cutoff_at: cutoff_at.iso8601, reason: reason, actor: actor, **options).call
  end

  before do
    allow(AirePayrollEvent).to receive(:dispatch_one!)
    allow(AirePayrollCalendarSourceRefreshJob).to receive(:perform_later)
    @lock_publication = publish_delivered_calendar!
    travel_to(guam.local(2026, 10, 22, 18))
    @old_event, @old_payload = receive_batch!(@lock_publication, old_batch_id, cutoff_at: policy_cutoff)
  end

  it "records the reopen, republishes it to AIRE, and holds the old batch back from import while AIRE confirms" do
    result = reopen!

    override = result.override
    expect(override).to have_attributes(action: "reopen", cutoff_at: new_cutoff, previous_cutoff_at: policy_cutoff,
      superseded_aire_payroll_event: @old_event, superseded_payroll_batch_id: old_batch_id, set_by: org_admin)
    expect(override.reopen_state).to eq("pending")
    payload = result.publication.payload
    expect(payload).to include("cutoff_at" => "2026-10-27T17:00:00+10:00", "cutoff_source" => "override", "schedule_version" => 2)
    expect(payload.fetch("cutoff_override")).to include("action" => "reopen", "override_id" => override.override_id,
      "supersedes_payroll_batch_id" => old_batch_id, "previous_cutoff_at" => "2026-10-22T17:00:00+10:00")
    audit = AuditLog.find_by!(action: "aire_payroll_calendar#lock_reopened")
    expect(audit.metadata).to include("superseded_payroll_batch_id" => old_batch_id, "reason" => override.reason)

    # Pending: the old batch can't be imported, and Payroll doesn't treat the period as locked.
    expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
    expect(calendar.reload.latest_live_event).to be_nil
    state = AirePayrollCalendar::Presenter.call(pay_period.reload)
    expect(state.fetch(:lock_reopen)).to include(available: false, used: 0, max: 2)
    expect(state.fetch(:lock_reopen).fetch(:history).first).to include(state: "pending", set_by_name: "Chels")
    expect(state.fetch(:cutoff_delivery)).to include(state: "pending", action: "reopen")
  end

  it "accepts and verifies the new batch after AIRE confirms, and never resurrects the superseded one" do
    publication = reopen!.publication
    confirm_delivery!(publication)

    state = AirePayrollCalendar::Presenter.call(pay_period.reload)
    expect(state.fetch(:finalized_batch)).to be_nil
    expect(state.fetch(:lock_reopen)).to include(used: 1, locked: false)
    expect(state.fetch(:lock_reopen).fetch(:history).first).to include(state: "applied", superseded_payroll_batch_id: old_batch_id)
    expect(state.fetch(:cutoff_control)).to include(available: true)

    # A replay of the old event is answered from the retained row and changes nothing.
    expect(deliver_event(@old_payload)).to eq(@old_event)
    expect(calendar.reload.latest_live_event).to be_nil
    # The old batch under a new event ID is refused.
    replayed = @old_payload.merge("event_id" => SecureRandom.uuid)
    expect { deliver_event(replayed) }.to raise_error(AirePayrollEvents::Receiver::ConflictError)

    travel_to(new_cutoff + 2.minutes)
    new_event, = receive_batch!(publication, "AIRE-PAY-20261027-NEW000000001", cutoff_at: new_cutoff)
    expect(calendar.reload.latest_live_event).to eq(new_event)
    expect(calendar.latest_verified_event).to eq(new_event)
    state = AirePayrollCalendar::Presenter.call(pay_period.reload)
    expect(state.fetch(:finalized_batch)).to include(payroll_batch_id: "AIRE-PAY-20261027-NEW000000001")
    expect(state.fetch(:cutoff_state)).to eq("batch_verified")
    expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
    expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: new_event.payroll_batch_id)).to be(false)
  end

  describe "double-pay guards on import" do
    let(:import) do
      create(:time_tracking_import, :finalized_aire_batch, pay_period: pay_period, time_tracking_source: source,
        external_batch_id: old_batch_id)
    end

    it "refuses to apply a preview of the superseded batch" do
      import
      reopen!
      service = TimeTracking::ApplyImportService.new(import: import, mappings: [], applied_by: org_admin)
      allow(service).to receive(:validate_preview_provenance!)
      expect { service.call }.to raise_error(ArgumentError, /replaced when its lock was reopened/)
    end

    it "refuses to reopen once the batch was added to a pay run" do
      import.update_columns(status: "applied", applied_at: Time.current)
      expect { reopen! }.to raise_error(described_class::Error, /already added to a pay run/)
      expect(AirePayrollCutoffOverride.where(action: "reopen")).to be_empty
    end

    it "refuses to reopen once late hours from this period are being paid" do
      adjustment = create(:pay_period, company: company, start_date: pay_period.start_date, end_date: pay_period.end_date,
        pay_date: Date.new(2026, 10, 24), run_purpose: "adjustment")
      TimeTrackingLateHoursRun.create!(company: company, time_tracking_source: source, origin_pay_period: pay_period,
        adjustment_pay_period: adjustment, created_by: org_admin, command_id: SecureRandom.uuid, state: "pending",
        request_payload: {}, rate_snapshot: [], selection_snapshot: [])

      expect { reopen! }.to raise_error(described_class::Error, /Late hours from this period/)
    end
  end

  describe "refusals" do
    it "lets only super and org admins reopen, with a reason" do
      expect { reopen!(actor: manager) }.to raise_error(described_class::Error) { |error| expect(error.status).to eq(:forbidden) }
      expect { reopen!(reason: " ") }.to raise_error(described_class::Error, /Enter a reason/)
      expect { reopen!(reason: "x" * 501) }.to raise_error(described_class::Error, /under 500/)
      expect(AirePayrollCutoffOverride.where(action: "reopen")).to be_empty
    end

    it "keeps the new lock within Change lock time's bounds" do
      expect { reopen!(cutoff_at: guam.local(2026, 10, 30, 9)) }.to raise_error(described_class::Error, /two days before payday/)
      expect { reopen!(cutoff_at: Time.current + 5.minutes) }.to raise_error(described_class::Error, /15 minutes/)
    end

    it "refuses when it is too close to payday to lock again" do
      travel_to(guam.local(2026, 10, 29, 23, 50))
      expect { reopen!(cutoff_at: guam.local(2026, 10, 29, 23, 59)) }.to raise_error(described_class::Error, /too close to payday/)
    end

    it "refuses before time tracking locks the period" do
      AirePayrollEvent.where(id: @old_event.id).update_all(payroll_batch_id: old_batch_id) # unchanged, still live
      allow_any_instance_of(AirePayrollCalendarPeriod).to receive(:latest_live_event).and_return(nil)
      expect { reopen! }.to raise_error(described_class::Error, /hasn't locked this period yet/)
    end

    it "caps reopens at two per period" do
      first = reopen!.publication
      confirm_delivery!(first)
      travel_to(new_cutoff + 2.minutes)
      receive_batch!(first, "AIRE-PAY-SECOND-LOCK", cutoff_at: new_cutoff)
      second = reopen!(cutoff_at: guam.local(2026, 10, 28, 17)).publication
      confirm_delivery!(second)
      travel_to(guam.local(2026, 10, 28, 17, 2))
      receive_batch!(second, "AIRE-PAY-THIRD-LOCK", cutoff_at: guam.local(2026, 10, 28, 17))

      expect { reopen!(cutoff_at: guam.local(2026, 10, 29, 17)) }.to raise_error(described_class::Error, /already reopened 2 times/)
      expect(AirePayrollCalendar::Presenter.call(pay_period.reload).fetch(:lock_reopen)).to include(used: 2, available: false)
    end

    it "keeps the batch when AIRE refuses the reopen, and stops delivering it" do
      publication = reopen!.publication
      reject_delivery!(publication, "A late-hours payment for these hours was recorded after the lock, so this lock can't be reopened.", status: 409)

      expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(false)
      expect(calendar.reload.latest_live_event).to eq(@old_event)
      expect(AirePayrollCutoffOverride.current_for(pay_period)).to be_nil
      state = AirePayrollCalendar::Presenter.call(pay_period.reload)
      expect(state.fetch(:cutoff_state)).to eq("batch_verified")
      expect(state.fetch(:needs_revision)).to be(false)
      expect(state.fetch(:lock_reopen)).to include(available: true, refused_message: /late-hours payment/)
      expect(state.fetch(:lock_reopen).fetch(:history).first).to include(state: "refused")

      delivery = AirePayrollCalendar::Delivery.new(publication_id: publication.id)
      expect(delivery.send(:retry_allowed?, publication.reload, rejected: true)).to be(false)
    end

    it "refuses to reopen a lock other than the one the admin was shown" do
      first = reopen!(expected_payroll_batch_id: old_batch_id).publication
      confirm_delivery!(first)
      travel_to(new_cutoff + 2.minutes)
      receive_batch!(first, "AIRE-PAY-20261027-NEW000000001", cutoff_at: new_cutoff)

      # A second admin's dialog still shows the first lock.
      expect { reopen!(cutoff_at: guam.local(2026, 10, 28, 17), expected_payroll_batch_id: old_batch_id) }
        .to raise_error(described_class::Error, "This lock changed since you opened it. Reload the page and check it again.") { |error|
          expect(error.status).to eq(:conflict)
        }
      expect { reopen!(cutoff_at: guam.local(2026, 10, 28, 17), expected_payroll_batch_id: nil) }
        .to raise_error(described_class::Error, /changed since you opened it/)
      expect(AirePayrollCutoffOverride.where(action: "reopen").count).to eq(1)
    end

    it "replays the same request and refuses a reused request ID with different details" do
      request_id = SecureRandom.uuid
      first = reopen!(request_id: request_id)
      expect(reopen!(request_id: request_id).idempotent).to be(true)
      expect(AirePayrollCutoffOverride.where(action: "reopen").count).to eq(1)
      expect { reopen!(request_id: request_id, reason: "Different") }.to raise_error(described_class::Error, /already used/)
      expect(first.override.reload.reopen_state).to eq("pending")
    end
  end

  it "keeps reopen history append-only" do
    override = reopen!.override
    expect { override.update!(reason: "changed") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect do
      AirePayrollCutoffOverride.transaction(requires_new: true) { AirePayrollCutoffOverride.where(id: override.id).update_all(reason: "x") }
    end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end

  it "pins the reopen publication AIRE receives (spec/fixtures/files/aire_lock_reopen_publication.json)" do
    fixture = JSON.parse(file_fixture("aire_lock_reopen_publication.json").read)
    payload = reopen!.publication.payload
    expect(payload.keys).to match_array(fixture.keys)
    expect(payload.fetch("cutoff_override").keys).to match_array(fixture.fetch("cutoff_override").keys)
    expect(payload.fetch("cutoff_override").slice("action")).to eq(fixture.fetch("cutoff_override").slice("action"))
    expect(payload.except("publication_id", "cutoff_override", "overtime_policy").keys.sort).to eq(
      fixture.except("publication_id", "cutoff_override", "overtime_policy").keys.sort
    )
  end

  describe "fix round: no double pay while AIRE's answer is unknown" do
    def lost_answer!(publication)
      publication.update_columns(delivery_status: "failed", delivery_attempts: 1, last_response_status: nil,
        last_error: "Net::ReadTimeout", next_delivery_attempt_at: nil)
      publication
    end

    it "keeps an ambiguous reopen pending and retrying, with the old batch still blocked" do
      publication = lost_answer!(reopen!.publication)
      travel_to(guam.local(2026, 10, 29, 12)) # past the new lock time

      override = AirePayrollCutoffOverride.find_by!(action: "reopen")
      expect(override.reopen_state).to eq("pending")
      expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
      delivery = AirePayrollCalendar::Delivery.new(publication_id: publication.id)
      expect(delivery.send(:retry_allowed?, publication.reload, rejected: false)).to be(true)
      expect(AirePayrollCalendar::Presenter.call(pay_period.reload).fetch(:lock_reopen).fetch(:history).first)
        .to include(state: "pending")
    end

    it "refuses a late send of the old batch that lands after the reopen was recorded, changing nothing" do
      reopen! # pending: AIRE may be committing it while its old send is still in flight
      events_before = AirePayrollEvent.count
      state_before = AirePayrollCalendar::Presenter.call(pay_period.reload).except(:lock_reopen, :cutoff_control)

      # The in-flight send is the same finalized event Payroll already verified: answered from the stored row.
      expect(deliver_event(@old_payload)).to eq(@old_event)
      # Any other delivery for the replaced batch is refused.
      expect { deliver_event(@old_payload.merge("event_id" => SecureRandom.uuid)) }
        .to raise_error(AirePayrollEvents::Receiver::ConflictError, /replaced when its lock was reopened/)

      expect(AirePayrollEvent.count).to eq(events_before)
      expect(@old_event.reload.verification_status).to eq("verified")
      expect(calendar.reload.latest_live_event).to be_nil
      expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
      expect(AirePayrollCalendar::Presenter.call(pay_period.reload).except(:lock_reopen, :cutoff_control)).to eq(state_before)
    end

    it "keeps retrying when AIRE answers busy (503), with the old batch still blocked" do
      publication = reopen!.publication
      busy = Object.new
      busy.define_singleton_method(:publish_payroll_calendar_period) do |**|
        raise TimeTracking::Client::Error.new("A payroll batch is being sent to Cornerstone Payroll right now. Retry this publication.",
          response_status: 503)
      end
      result = AirePayrollCalendar::Delivery.new(publication_id: publication.id, client_factory: ->(_source) { busy }).call
      expect(result).to include(status: "failed")
      publication.reload

      expect(publication).to have_attributes(last_response_status: 503, delivery_attempts: 1)
      expect(publication.next_delivery_attempt_at).to be_present
      expect(publication).not_to be_rejected
      expect(publication.reopen_redelivery_blocked_reason).to be_nil
      travel_to(guam.local(2026, 10, 29, 12)) do # past the new lock time, still waiting on AIRE
        expect(AirePayrollCutoffOverride.find_by!(action: "reopen").reopen_state).to eq("pending")
        expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
      end
    end

    it "treats a reopen that was never sent and expired as refused" do
      publication = reopen!.publication
      publication.update_columns(delivery_status: "failed", delivery_attempts: 0, next_delivery_attempt_at: nil)
      expect(AirePayrollCutoffOverride.find_by!(action: "reopen").reopen_state).to eq("refused")
    end

    it "never sends a refused reopen again" do
      publication = reopen!.publication
      reject_delivery!(publication, "Hours were already claimed", status: 409)
      publication.update_columns(next_delivery_attempt_at: Time.current)

      expect(TimeTracking::Client).not_to receive(:new)
      result = AirePayrollCalendar::Delivery.new(publication_id: publication.id).send(:claim!)
      expect(result).to include(status: "refused")
      expect(publication.reload.next_delivery_attempt_at).to be_nil
    end

    it "never sends a reopen once the old batch was added to a pay run" do
      publication = lost_answer!(reopen!.publication)
      create(:time_tracking_import, :finalized_aire_batch, pay_period: pay_period, time_tracking_source: source,
        external_batch_id: old_batch_id, status: "applied", applied_at: Time.current)
      publication.update_columns(next_delivery_attempt_at: Time.current)

      expect(publication.reload.reopen_redelivery_blocked_reason).to match(/already added to a pay run/)
      result = AirePayrollCalendar::Delivery.new(publication_id: publication.id).send(:claim!)
      expect(result).to include(status: "refused")
    end

    it "flags a preview of the replaced batch so the operator previews again" do
      import = create(:time_tracking_import, :finalized_aire_batch, pay_period: pay_period, time_tracking_source: source,
        external_batch_id: old_batch_id)
      reopen!
      expect(import.reload.status).to eq("previewed")
      expect(import.warnings).to include(include("code" => "batch_superseded"))
    end

    it "shows each refused reopen with its own message" do
      publication = reopen!.publication
      reject_delivery!(publication, "Hours were already claimed", status: 409)
      history = AirePayrollCalendar::Presenter.call(pay_period.reload).fetch(:lock_reopen).fetch(:history)
      expect(history.first).to include(state: "refused", refused_message: "Hours were already claimed")
    end
  end

  describe "fix round: corrections, reconciliation and committed runs" do
    let(:import) do
      create(:time_tracking_import, :finalized_aire_batch, pay_period: pay_period, time_tracking_source: source,
        external_batch_id: old_batch_id)
    end

    it "refuses to reopen once a correction was recorded for the batch" do
      relation = instance_double(ActiveRecord::Relation, exists?: true)
      allow(TimeTrackingCorrectionDisposition).to receive(:where).and_call_original
      allow(TimeTrackingCorrectionDisposition).to receive(:where)
        .with(time_tracking_source_id: source.id, batch_id: old_batch_id).and_return(relation)
      expect { reopen! }.to raise_error(described_class::Error, /accounting correction/)
      expect(AirePayrollCutoffOverride.where(action: "reopen")).to be_empty
    end

    it "refuses a correction of the replaced batch after a reopen" do
      import
      reopen!
      service = TimeTracking::ExactLineCorrectionService.new(import: import.reload, source_user_id: "1",
        source_time_entry_id: "1", line_key: "regular", actor: org_admin)
      allow(service).to receive(:validate_actor!)
      expect { service.send(:validated_context!, remote_proof: nil) }
        .to raise_error(ArgumentError, /replaced when its lock was reopened/)
    end

    it "refuses to reconcile the replaced batch after a reopen" do
      import
      reopen!
      service = TimeTracking::ReconcileCommittedImportService.new(import: import.reload, mappings: [],
        reconciled_by: org_admin, reconciliation_note: "Reconcile the committed hours")
      # Reach the import lock as a committed run would; the check under it is the one tested.
      allow(Timekeeping::PeriodOwnershipFence).to receive(:require_external_writable!)
      allow_any_instance_of(TimeTrackingSource).to receive(:connector).and_return(double(require!: true))
      allow_any_instance_of(PayPeriod).to receive(:committed?).and_return(true)
      allow_any_instance_of(PayPeriod).to receive(:voided?).and_return(false)
      expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
      expect { service.call }.to raise_error(ArgumentError, /replaced when its lock was reopened/)
    end

    it "refuses to reopen a committed pay run" do
      allow(pay_period).to receive(:can_edit?).and_return(false)
      expect { reopen! }.to raise_error(described_class::Error, /already committed/)
    end
  end

  describe "round 2: no wedge between late hours, previews and a pending reopen" do
    def late_hours_service
      TimeTracking::LateHoursRunService.new(pay_period: pay_period, source: source, actor: org_admin)
    end

    # Reach the source lock as a valid request would; the check under it is the one tested.
    def create_late_hours!
      service = late_hours_service
      allow(service).to receive(:authorize!)
      allow(service).to receive(:normalize_request).and_return({ "cases" => [] })
      allow(service).to receive(:create_intent!) { raise "late hours must not be recorded during a pending reopen" }
      service.create!(command_id: SecureRandom.uuid, cases: [], pay_date: "2026-10-31", expected_version: 1)
    end

    [
      [ "AIRE answered busy (503)", { last_response_status: 503, last_error: "TimeTracking::Client::Error: busy" } ],
      [ "AIRE applied it but the answer was lost", { last_response_status: nil, last_error: "Net::ReadTimeout" } ]
    ].each do |label, failure|
      it "refuses late hours while a reopen is pending because #{label}, and keeps the reopen retrying" do
        publication = reopen!.publication
        publication.update_columns(delivery_status: "failed", delivery_attempts: 1,
          next_delivery_attempt_at: 5.minutes.from_now, **failure)

        expect { create_late_hours! }.to raise_error(TimeTracking::LateHoursRunService::Error, /still on its way to time tracking/)
        expect(TimeTrackingLateHoursRun.where(origin_pay_period_id: pay_period.id)).to be_empty
        allow_any_instance_of(TimeTracking::Client).to receive(:payroll_cockpit_late_hours).and_return({ "cases" => [], "period_version" => 1 })
        expect(late_hours_service.review).to include("blocked_reason" => /still on its way/)

        expect(publication.reload.reopen_redelivery_blocked_reason).to be_nil
        expect(AirePayrollCutoffOverride.find_by!(action: "reopen").reopen_state).to eq("pending")
      end
    end

    it "refuses late hours once the old batch is replaced and the new lock hasn't arrived" do
      confirm_delivery!(reopen!.publication)
      expect { create_late_hours! }.to raise_error(TimeTracking::LateHoursRunService::Error, /locking this period again after a reopen/)
    end

    it "ends a reopen that can never be sent again in a visible blocked state, with the old batch still held" do
      publication = reopen!.publication
      publication.update_columns(delivery_status: "failed", delivery_attempts: 1, last_error: "Net::ReadTimeout",
        next_delivery_attempt_at: Time.current)
      # A late-hours run that got past every check (as Gemini's race would have it).
      adjustment = create(:pay_period, company: company, start_date: pay_period.start_date, end_date: pay_period.end_date,
        pay_date: Date.new(2026, 10, 24), run_purpose: "adjustment")
      TimeTrackingLateHoursRun.create!(company: company, time_tracking_source: source, origin_pay_period: pay_period,
        adjustment_pay_period: adjustment, created_by: org_admin, command_id: SecureRandom.uuid, state: "pending",
        request_payload: {}, rate_snapshot: [], selection_snapshot: [])

      expect(AirePayrollCalendar::Delivery.new(publication_id: publication.id).send(:claim!)).to include(status: "refused")
      override = AirePayrollCutoffOverride.find_by!(action: "reopen")
      expect(override.reopen_state).to eq("blocked")
      expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
      state = AirePayrollCalendar::Presenter.call(pay_period.reload).fetch(:lock_reopen)
      expect(state.fetch(:history).first).to include(state: "blocked", blocked_message: /Late hours from this period/)
      expect(state).to include(available: false, unavailable_reason: /couldn't finish/)
    end

    it "never sends a reopen that expired unsent, or once a correction or a commit happened" do
      publication = reopen!.publication
      publication.update_columns(delivery_status: "failed", delivery_attempts: 0, next_delivery_attempt_at: nil)
      expect(publication.reload.reopen_redelivery_blocked_reason).to match(/wasn't sent before its lock time/)

      publication.update_columns(delivery_attempts: 1, next_delivery_attempt_at: Time.current)
      relation = instance_double(ActiveRecord::Relation, exists?: true)
      allow(TimeTrackingCorrectionDisposition).to receive(:where).and_call_original
      allow(TimeTrackingCorrectionDisposition).to receive(:where)
        .with(time_tracking_source_id: source.id, batch_id: old_batch_id).and_return(relation)
      expect(publication.reload.reopen_redelivery_blocked_reason).to match(/accounting correction/)

      allow_any_instance_of(PayPeriod).to receive(:can_edit?).and_return(false)
      expect(publication.reload.reopen_redelivery_blocked_reason).to match(/already committed/)
    end

    it "re-checks a preview of the replaced batch under the source lock before saving it" do
      reopen!
      service = TimeTracking::BatchImportPreviewService.new(pay_period: pay_period, source: source)
      raw = { "batch_id" => old_batch_id, "export" => { "checksum" => Digest::SHA256.hexdigest(old_batch_id) },
              "schema_version" => "2.0", "cutoff_at" => policy_cutoff.iso8601 }
      expect { service.send(:persist_preview!, raw, { rows: [] }, []) }
        .to raise_error(ArgumentError, /replaced when its lock was reopened/)
      expect(TimeTrackingImport.where(external_batch_id: old_batch_id)).to be_empty
    end
  end

  describe "round 3: no commit or send while a reopen is unsettled" do
    def pay_late_hours_here!
      adjustment = create(:pay_period, company: company, start_date: pay_period.start_date, end_date: pay_period.end_date,
        pay_date: Date.new(2026, 10, 24), run_purpose: "adjustment")
      TimeTrackingLateHoursRun.create!(company: company, time_tracking_source: source, origin_pay_period: pay_period,
        adjustment_pay_period: adjustment, created_by: org_admin, command_id: SecureRandom.uuid, state: "pending",
        request_payload: {}, rate_snapshot: [], selection_snapshot: [])
    end

    def commit_errors
      period = PayPeriod.find(pay_period.id)
      period.status = "committed"
      period.valid?
      period.errors.full_messages.grep(/reopen of this period's time tracking lock/)
    end

    it "refuses to commit the pay run while a reopen is pending, as a validation error the commit endpoint answers 422 for" do
      reopen!
      expect(commit_errors).to contain_exactly(/still on its way\. Commit once time tracking confirms or refuses it/)
      # PayPeriodLifecycleService#commit! saves with update!, and the commit
      # endpoint answers ActiveRecord::RecordInvalid with 422 and this message.
      expect { PayPeriod.find(pay_period.id).update!(status: "committed") }
        .to raise_error(ActiveRecord::RecordInvalid, /still on its way/)
      expect(pay_period.reload.status).not_to eq("committed")
    end

    it "refuses to commit while a reopen is blocked" do
      publication = reopen!.publication
      publication.update_columns(delivery_status: "failed", delivery_attempts: 1, last_error: "Net::ReadTimeout")
      pay_late_hours_here!
      expect(AirePayrollCutoffOverride.find_by!(action: "reopen").reopen_state).to eq("blocked")
      expect(commit_errors).to contain_exactly(/couldn't finish\. Ask Cornerstone to check it with time tracking before committing/)
    end

    it "allows the commit once AIRE confirmed the reopen and the new lock arrived, or AIRE refused it" do
      publication = reopen!.publication
      confirm_delivery!(publication)
      travel_to(new_cutoff + 2.minutes)
      new_event, = receive_batch!(publication, "AIRE-PAY-20261027-NEW000000001", cutoff_at: new_cutoff)
      expect(calendar.reload.latest_live_event).to eq(new_event)
      expect(commit_errors).to be_empty

      expect(AirePayrollCutoffOverride.where(action: "reopen").map(&:reopen_state)).to eq([ "applied" ])
    end

    it "allows the commit once AIRE refused the reopen" do
      reject_delivery!(reopen!.publication, "Hours were already claimed", status: 409)
      expect(commit_errors).to be_empty
    end

    it "sends nothing when a commit lands between the claim and the send, and ends the reopen blocked" do
      publication = reopen!.publication
      publication.update_columns(next_delivery_attempt_at: Time.current)
      client = Object.new
      client.define_singleton_method(:publish_payroll_calendar_period) { |**| raise "no PUT may go out" }
      delivery = AirePayrollCalendar::Delivery.new(publication_id: publication.id, client_factory: ->(_source) { client })
      allow(delivery).to receive(:claim!).and_wrap_original do |original|
        claimed = original.call
        # The commit that landed after the claim was saved (as a path outside the guard would).
        PayPeriod.where(id: pay_period.id).update_all(status: "committed")
        claimed
      end

      result = delivery.call
      expect(result).to include(status: "blocked", error: /already committed/)
      publication.reload
      expect(publication).to have_attributes(delivery_status: "failed", delivery_attempts: 1, next_delivery_attempt_at: nil,
        delivery_enqueued_until: nil, last_error: /already committed/)
      expect(publication).not_to be_delivered
      expect(AirePayrollCutoffOverride.find_by!(action: "reopen").reopen_state).to eq("blocked")
      expect(AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: old_batch_id)).to be(true)
    end

    it "takes the pay period, source and publication locks in that order before claiming" do
      publication = reopen!.publication
      publication.update_columns(next_delivery_attempt_at: Time.current)
      order = []
      allow(PayPeriod).to receive(:lock).and_wrap_original { |m, *a| order << :pay_period; m.call(*a) }
      allow(TimeTrackingSource).to receive(:lock).and_wrap_original { |m, *a| order << :source; m.call(*a) }
      allow(AirePayrollCalendarPublication).to receive(:lock).and_wrap_original { |m, *a| order << :publication; m.call(*a) }

      AirePayrollCalendar::Delivery.new(publication_id: publication.id).send(:claim!)
      expect(order.first(3)).to eq(%i[pay_period source publication])
    end

    it "reads a reopen as blocked as soon as it can't be sent, while a retry is still scheduled, and offers no retry" do
      publication = reopen!.publication
      publication.update_columns(delivery_status: "failed", delivery_attempts: 1, last_error: "Net::ReadTimeout",
        next_delivery_attempt_at: 6.hours.from_now)
      expect(AirePayrollCalendar::Presenter.call(pay_period.reload)).to include(can_retry: true)

      pay_late_hours_here!
      expect(AirePayrollCutoffOverride.find_by!(action: "reopen").reopen_state).to eq("blocked")
      state = AirePayrollCalendar::Presenter.call(pay_period.reload)
      expect(state).to include(can_retry: false)
      expect(state.fetch(:lock_reopen).fetch(:history).first).to include(state: "blocked")
    end
  end

  describe "round 4: a stopped reopen reads as stopped, and keeps AIRE's refusal" do
    def pay_late_hours_here!
      adjustment = create(:pay_period, company: company, start_date: pay_period.start_date, end_date: pay_period.end_date,
        pay_date: Date.new(2026, 10, 24), run_purpose: "adjustment")
      TimeTrackingLateHoursRun.create!(company: company, time_tracking_source: source, origin_pay_period: pay_period,
        adjustment_pay_period: adjustment, created_by: org_admin, command_id: SecureRandom.uuid, state: "pending",
        request_payload: {}, rate_snapshot: [], selection_snapshot: [])
    end

    it "ends a reopen the claim finds blocked as failed, so the card stops saying it is waiting, with no retry" do
      publication = reopen!.publication
      # Mid-retry: still pending, one attempt sent, the next one due.
      publication.update_columns(delivery_status: "pending", delivery_attempts: 1, next_delivery_attempt_at: Time.current)
      pay_late_hours_here!

      expect(TimeTracking::Client).not_to receive(:new)
      result = AirePayrollCalendar::Delivery.new(publication_id: publication.id).call
      expect(result).to include(status: "refused", error: /Late hours from this period/)
      expect(publication.reload).to have_attributes(delivery_status: "failed", next_delivery_attempt_at: nil,
        delivery_enqueued_until: nil, last_error: /Late hours from this period/)
      state = AirePayrollCalendar::Presenter.call(pay_period.reload)
      expect(state).to include(cutoff_state: "publication_failed", can_retry: false)
      expect(state.fetch(:lock_reopen).fetch(:history).first).to include(state: "blocked")
    end

    it "keeps AIRE's refusal message when the claim stops a refused reopen" do
      publication = reopen!.publication
      reject_delivery!(publication, "Hours were already claimed", status: 409)
      publication.update_columns(next_delivery_attempt_at: Time.current)

      AirePayrollCalendar::Delivery.new(publication_id: publication.id).send(:claim!)
      publication.reload
      expect(publication.last_error).to eq("TimeTracking::Client::Error: Hours were already claimed")
      expect(publication.rejection_message).to eq("Hours were already claimed")
      history = AirePayrollCalendar::Presenter.call(pay_period.reload).fetch(:lock_reopen).fetch(:history)
      expect(history.first).to include(state: "refused", refused_message: "Hours were already claimed")
    end

    it "keeps AIRE's refusal message when the final re-check before the send stops a refused reopen" do
      publication = reopen!.publication
      reject_delivery!(publication, "Hours were already claimed", status: 409)

      result = AirePayrollCalendar::Delivery.new(publication_id: publication.id).send(:block_reopen!, publication.reload)
      expect(result).to include(status: "blocked")
      expect(publication.reload).to have_attributes(delivery_status: "failed", next_delivery_attempt_at: nil)
      expect(publication.rejection_message).to eq("Hours were already claimed")
    end

    it "sends a reopen with one deadline for connecting and the response" do
      publication = reopen!.publication
      publication.update_columns(next_delivery_attempt_at: Time.current)
      client = instance_double(TimeTracking::Client)
      expect(client).to receive(:publish_payroll_calendar_period)
        .with(hash_including(deadline_seconds: AirePayrollCalendar::Delivery::REOPEN_SEND_DEADLINE_SECONDS))
        .and_raise(TimeTracking::Client::Error, "Net::ReadTimeout")
      AirePayrollCalendar::Delivery.new(publication_id: publication.id, client_factory: ->(_source) { client }).call
      expect(AirePayrollCalendar::Delivery::REOPEN_SEND_DEADLINE_SECONDS).to be_between(10, 15)
    end
  end
end
