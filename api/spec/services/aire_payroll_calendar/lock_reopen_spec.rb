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

  def reopen!(cutoff_at: new_cutoff, reason: "Give managers more time to approve the 35 pending shifts", actor: org_admin, **options)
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
end
