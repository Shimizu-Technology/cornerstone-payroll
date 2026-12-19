# frozen_string_literal: true

require "rails_helper"

# p3.16 (#889): the two-sided dated period ownership fence. A company with no
# fence is untouched; a company with one has a date from which native Payroll
# owns pay periods, and neither writer may act on those dates until the
# handshake is verified in the right direction.
RSpec.describe Timekeeping::PeriodOwnershipFence do
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) { fence_demo_company(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:effective_on) { Date.new(2026, 12, 16) }
  let(:now) { guam.local(2026, 12, 10, 9, 0) }
  let(:error_class) { described_class::Error }

  around do |example|
    travel_to(now) { example.run }
  end

  before { enable_fence_switches!(company, admin) }

  def with_tenant(&block)
    TenantScope.with_company(company.id, &block)
  end

  def transitions
    fence_transitions(company, admin)
  end

  def fence
    with_tenant { described_class.fence_for(company) }
  end

  def begin_activation!(expected_generation: 0, **overrides)
    with_tenant do
      transitions.begin_activation(
        **{ request_id: SecureRandom.uuid, native_effective_on: effective_on.iso8601, expected_generation: expected_generation,
          reason: "Native timekeeping starts with the December 16 period" }.merge(overrides)
      )
    end
  end

  def complete_activation!(verification: nil, expected_generation: fence.activation_generation, **overrides)
    with_tenant do
      transitions.complete_activation(
        **{ request_id: SecureRandom.uuid, expected_generation: expected_generation, external_fence_verification: verification,
          reason: "External source fenced" }.merge(overrides)
      )
    end
  end

  def begin_rollback!(expected_generation: fence.activation_generation, **overrides)
    with_tenant do
      transitions.begin_rollback(**{ request_id: SecureRandom.uuid, expected_generation: expected_generation, reason: "Roll back" }.merge(overrides))
    end
  end

  def complete_rollback!(expected_generation: fence.activation_generation, **overrides)
    with_tenant do
      transitions.complete_rollback(**{ request_id: SecureRandom.uuid, expected_generation: expected_generation, reason: "Rolled back" }.merge(overrides))
    end
  end

  def events
    with_tenant { TimekeepingPeriodOwnershipFenceEvent.where(company_id: company.id).order(:id).to_a }
  end

  def audit_actions
    with_tenant { AuditLog.where(company_id: company.id).where("action LIKE 'timekeeping_period_ownership_fence#%'").order(:id).pluck(:action) }
  end

  # Turns Phone clock (and with it cutoff controls) off, as while the client's
  # kiosk wording still waits for approval.
  def switches_off!
    with_tenant do
      key = Timekeeping::Cutoff::PARENT_KEY
      ModuleSwitch.turn_off!(company, key, actor: admin, expected_id: ModuleSwitch.open_activation_id(company, key), reason: "Paused for wording")
    end
  end

  def open_native_shift!
    native_shift!(status: "working", work_date: Date.new(2026, 12, 10))
  end

  def native_shift!(status:, work_date:)
    employee = create(:employee, company: company)
    clocked_in_at = guam.local(work_date.year, work_date.month, work_date.day, 8, 0)
    completed = status == "completed"
    with_tenant do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation, status: status, entry_source: "phone",
        clocked_in_at: clocked_in_at, clock_in_work_date: work_date, workweek_started_on: work_date - work_date.wday,
        timezone: "Pacific/Guam",
        **(completed ? { clocked_out_at: clocked_in_at + 8.hours, clock_out_work_date: work_date, worked_seconds: 28_800,
                         paid_break_seconds: 0, unpaid_break_seconds: 0 } : {})
      )
    end
  end

  # A completed shift worked from in_date to out_date (overnight when they
  # differ), optionally with a correction moving its dates.
  def overnight_shift!(in_date:, out_date:, corrected: nil, entry_source: "phone")
    employee = create(:employee, company: company)
    clocked_in_at = guam.local(in_date.year, in_date.month, in_date.day, 20, 0)
    clocked_out_at = guam.local(out_date.year, out_date.month, out_date.day, in_date == out_date ? 23 : 4, 0)
    with_tenant do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      shift = TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: entry_source,
        clocked_in_at: clocked_in_at, clock_in_work_date: in_date, workweek_started_on: in_date - in_date.wday,
        timezone: "Pacific/Guam", clocked_out_at: clocked_out_at, clock_out_work_date: out_date,
        worked_seconds: (clocked_out_at - clocked_in_at).to_i, paid_break_seconds: 0, unpaid_break_seconds: 0
      )
      if corrected
        group = TimekeepingReviewGroup.create!(company: company, name: "Night Crew #{SecureRandom.hex(2)}", code: "N#{SecureRandom.hex(2).upcase}",
          status: "active", created_by_user: admin)
        corrected_in = guam.local(corrected[:in].year, corrected[:in].month, corrected[:in].day, 20, 0)
        corrected_out = guam.local(corrected[:out].year, corrected[:out].month, corrected[:out].day, 4, 0)
        TimekeepingShiftCorrection.create!(
          company: company, clock_subject: subject, employee: employee, shift: shift, module_switch: activation,
          review_group: group, actor_user: admin, revision_number: 1, corrected_clocked_in_at: corrected_in, corrected_clocked_out_at: corrected_out,
          corrected_clock_in_work_date: corrected[:in], corrected_clock_out_work_date: corrected[:out],
          corrected_workweek_started_on: corrected[:in] - corrected[:in].wday, timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0,
          corrected_worked_seconds: (corrected_out - corrected_in).to_i, reason: "Worker stayed past midnight",
          action_key: "overnight-#{SecureRandom.hex(4)}", request_fingerprint: "c" * 64, recorded_at: Time.current
        )
      end
      shift
    end
  end

  describe "rollback inventory across overnight shifts" do
    let(:committed_legacy) do
      create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: effective_on - 1, pay_date: Date.new(2026, 12, 20))
    end

    def inventory
      with_tenant { described_class::NativeInventory.snapshot(company_id: company.id, native_effective_on: effective_on) }
    end

    before { with_tenant { committed_legacy.update_columns(status: "committed") } }

    it "counts an uncommitted native period an overnight shift ends in, though it started in a committed period" do
      native_period = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
      overnight_shift!(in_date: effective_on - 1, out_date: effective_on)

      expect(inventory).to include("unclosed_native_period_ids" => [ native_period.id ], "uncovered_native_shifts" => 0)
    end

    it "counts an overnight shift whose second day no pay period covers" do
      overnight_shift!(in_date: effective_on - 1, out_date: effective_on)

      expect(inventory).to include("unclosed_native_periods" => 0, "uncovered_native_shifts" => 1, "unhandled" => 1)
    end

    it "counts the corrected dates too, for a raw shift wholly in the committed period" do
      native_period = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
      overnight_shift!(in_date: effective_on - 1, out_date: effective_on - 1, corrected: { in: effective_on - 1, out: effective_on })
      expect(inventory).to include("unclosed_native_period_ids" => [ native_period.id ])

      with_tenant { native_period.update_columns(correction_status: "voided") }
      expect(inventory).to include("unclosed_native_periods" => 0, "uncovered_native_shifts" => 1)
    end

    it "never counts an uncommitted boundary-spanning draft as covering native time, while a committed period still does" do
      # The legacy period, reopened as a draft that runs past the date.
      with_tenant { committed_legacy.update_columns(status: "draft", end_date: effective_on + 3) }
      overnight_shift!(in_date: effective_on + 1, out_date: effective_on + 1)
      expect(inventory).to include("unclosed_native_periods" => 0, "uncovered_native_shifts" => 1, "unhandled" => 1)

      with_tenant { committed_legacy.update_columns(status: "committed") }
      expect(inventory).to include("uncovered_native_shifts" => 0, "unhandled" => 0)
    end

    it "leaves out a manual entry the worker withdrew (AP-6), as it never pays" do
      native_period = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
      shift = overnight_shift!(in_date: effective_on + 1, out_date: effective_on + 1, entry_source: "manual_recovery")
      expect(inventory).to include("unclosed_native_period_ids" => [ native_period.id ])

      handoff = -> { with_tenant { Timekeeping::Cutover::HandoffInventory.native_in_flight(company: company, native_effective_on: effective_on) } }
      expect(handoff.call).to include("unclosed_native_periods" => 1)

      with_tenant { shift.update!(status: "withdrawn", withdrawn_at: shift.clocked_out_at + 1.hour) }
      expect(inventory).to include("unclosed_native_periods" => 0, "uncovered_native_shifts" => 0, "unhandled" => 0)
      expect(handoff.call).to include("unclosed_native_periods" => 0, "uncovered_native_shifts" => 0)
    end

    it "leaves a shift wholly inside the committed legacy period alone" do
      overnight_shift!(in_date: effective_on - 2, out_date: effective_on - 1)

      expect(inventory).to include("unhandled" => 0)
    end
  end

  describe "ownership evaluator" do
    let(:legacy_period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20)) }
    let(:native_period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5)) }
    let(:straddling_period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 24), pay_date: Date.new(2026, 12, 30)) }

    it "is unconfigured for every period and date while no fence exists" do
      with_tenant do
        [ legacy_period, native_period, straddling_period ].each do |period|
          expect(described_class.ownership_for(company: company, period: period)).to eq(:unconfigured)
        end
        expect(described_class.ownership_for(company: company.id, work_date: effective_on)).to eq(:unconfigured)
        expect(described_class.native_block(company: company, work_dates: [ effective_on ])).to be_nil
        expect(described_class.external_block(pay_period: native_period)).to be_nil
      end
    end

    it "decides by dates: legacy before the boundary, native from it, and fails closed on a period that spans it" do
      force_fence!(company, admin, state: "legacy_only", generation: 0)
      with_tenant do
        expect(described_class.ownership_for(company: company, period: legacy_period)).to eq(:legacy)
        expect(described_class.ownership_for(company: company, period: native_period)).to eq(:native)
        expect(described_class.ownership_for(company: company, period: straddling_period)).to eq(:boundary_overlap)
        expect(described_class.ownership_for(company: company, work_date: effective_on - 1)).to eq(:legacy)
        expect(described_class.ownership_for(company: company, work_date: effective_on)).to eq(:native)
        expect { described_class.ownership_for(company: company) }.to raise_error(ArgumentError)
      end
    end

    it "lets the external writer act on a legacy_only company, and closes native periods in every other state" do
      force_fence!(company, admin, state: "legacy_only", generation: 0)
      with_tenant do
        expect(described_class.external_block(pay_period: native_period)).to be_nil
        expect(described_class.external_block(pay_period: straddling_period)).to be_nil
      end
      %w[activating_native native_active rolling_back_to_legacy].each do |state|
        other = fence_demo_company(name: "Fence #{state}", organization: organization)
        force_fence!(other, admin, state: state)
        TenantScope.with_company(other.id) do
          native = create(:pay_period, company: other, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
          straddling = create(:pay_period, company: other, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 24), pay_date: Date.new(2026, 12, 30))
          legacy = create(:pay_period, company: other, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
          expect(described_class.external_block(pay_period: native)).to include(message: a_string_including("owns this pay period"))
          expect(described_class.external_block(pay_period: straddling)).to include(message: a_string_including("spans the date"))
          expect(described_class.external_block(pay_period: legacy)).to be_nil
          expect { described_class.require_external_writable!(pay_period: native) }
            .to raise_error(described_class::PeriodOwnedByNative) { |e| expect(e).to have_attributes(code: "period_owned_by_native_timekeeping", status: :conflict) }
        end
      end
    end
  end

  describe "begin_activation" do
    it "records an activating fence one generation up, with an event and an audit log, and writes no pay period" do
      result = begin_activation!

      expect(result.fence).to have_attributes(state: "activating_native", activation_generation: 1, native_effective_on: effective_on,
        company_id: company.id, updated_by_user_id: admin.id)
      expect(result.fence.fence_nonce).to match(/\A\h{32}\z/)
      expect(result.fence.native_fenced_at).to be_present
      expect(events.map { |e| [ e.event_type, e.outcome, e.from_state, e.to_state, e.activation_generation ] })
        .to eq([ [ "activation_begun", "applied", "legacy_only", "activating_native", 1 ] ])
      audit = AuditLog.where(company_id: company.id, action: "timekeeping_period_ownership_fence#activation_begun").sole
      expect(audit.metadata).to include("outcome" => "applied", "activation_generation" => 1, "native_effective_on" => "2026-12-16")
    end

    it "replays the same request without a second generation, and refuses to reuse it for another step" do
      request_id = SecureRandom.uuid
      first = begin_activation!(request_id: request_id)
      again = begin_activation!(request_id: request_id)
      expect(again.replayed).to be(true)
      expect(again.event.id).to eq(first.event.id)
      expect(fence.activation_generation).to eq(1)
      expect(events.size).to eq(1)

      expect { complete_activation!(request_id: request_id) }.to raise_error(error_class) { |e| expect(e.code).to eq("request_reused") }
    end

    it "refuses a stale generation with 409 and records the refusal" do
      begin_activation!
      expect { begin_activation!(expected_generation: 0) }.to raise_error(error_class) do |error|
        expect(error).to have_attributes(code: "stale_fence_generation", status: :conflict)
        expect(error.details).to include(current_generation: 1, requested_generation: 0)
      end
      expect(events.last).to have_attributes(event_type: "stale_generation_rejected", outcome: "refused",
        refusal_code: "stale_fence_generation")
      expect(fence).to have_attributes(state: "activating_native", activation_generation: 1)
    end

    it "refuses a second begin while a handoff is already under way, whatever date or source it names" do
      begin_activation!
      expect { begin_activation!(expected_generation: 1) }.to raise_error(error_class) { |e| expect(e.code).to eq("transition_not_allowed") }
      expect { begin_activation!(expected_generation: 1, native_effective_on: "not-a-date") }
        .to raise_error(error_class) { |e| expect(e).to have_attributes(code: "transition_not_allowed", status: :conflict) }
      expect { begin_activation!(expected_generation: 1, native_effective_on: "2026-12-01", time_tracking_source_id: 0) }
        .to raise_error(error_class) { |e| expect(e.code).to eq("transition_not_allowed") }
    end

    it "refuses a past date, a malformed date and a date inside an existing pay period" do
      expect { begin_activation!(native_effective_on: "2026-12-09") }.to raise_error(error_class) { |e| expect(e.code).to eq("invalid_effective_date") }
      expect { begin_activation!(native_effective_on: "12/16/2026") }.to raise_error(error_class) { |e| expect(e.code).to eq("invalid_effective_date") }
      spanning = create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 24), pay_date: Date.new(2026, 12, 30))
      expect { begin_activation! }.to raise_error(error_class) do |error|
        expect(error.code).to eq("boundary_overlaps_pay_period")
        expect(error.details).to include(pay_period_ids: [ spanning.id ])
      end
      expect(fence).to be_nil
    end

    it "needs a request id, a reason and the generation the caller last saw" do
      expect { begin_activation!(request_id: "nope") }.to raise_error(error_class) { |e| expect(e.code).to eq("invalid_request_id") }
      expect { begin_activation!(reason: " ") }.to raise_error(error_class) { |e| expect(e.code).to eq("invalid_reason") }
      expect { begin_activation!(expected_generation: "x") }.to raise_error(error_class) { |e| expect(e.code).to eq("invalid_generation") }
    end

    it "is dark: a company without the switches cannot start a handoff" do
      other = fence_demo_company(name: "Dark Fence Demo", organization: organization)
      expect do
        TenantScope.with_company(other.id) do
          fence_transitions(other, admin).begin_activation(request_id: SecureRandom.uuid, native_effective_on: effective_on.iso8601,
            expected_generation: 0, reason: "No")
        end
      end.to raise_error(ModuleSwitch::Off)
    end
  end

  describe "complete_activation without an external source" do
    it "opens native writes once no native shift is open" do
      begin_activation!
      result = complete_activation!

      expect(result.fence).to have_attributes(state: "native_active", activation_generation: 1)
      expect(result.fence.activated_at).to be_present
      expect(result.fence.native_in_flight_accounted_at).to be_present
      expect(result.fence.external_fence_checksum).to match(/\A\h{64}\z/)
      expect(events.map(&:event_type)).to eq(%w[activation_begun activation_completed])
    end

    it "refuses while a native shift is open, keeps the state interrupted and records the refusal" do
      begin_activation!
      open_native_shift!
      expect { complete_activation! }.to raise_error(error_class) do |error|
        expect(error).to have_attributes(code: "native_in_flight_unaccounted", status: :conflict)
        expect(error.details.dig(:native_in_flight, "open_shifts")).to eq(1)
      end
      expect(fence.state).to eq("activating_native")
      expect(events.last).to have_attributes(event_type: "activation_refused", outcome: "refused", refusal_code: "native_in_flight_unaccounted")
      # The refused request id is a recorded refusal, not a free retry.
      request_id = events.last.request_id
      expect { complete_activation!(request_id: request_id) }.to raise_error(error_class) { |e| expect(e.code).to eq("native_in_flight_unaccounted") }
      expect(events.size).to eq(2)
    end

    it "refuses an active source that appeared after the handoff began, and records the refusal" do
      begin_activation!
      fence_source!(company)
      expect { complete_activation! }.to raise_error(error_class) { |e| expect(e).to have_attributes(code: "external_source_changed", status: :conflict) }
      expect(fence.state).to eq("activating_native")
      expect(events.last).to have_attributes(event_type: "activation_refused", outcome: "refused", refusal_code: "external_source_changed",
        from_state: "activating_native", to_state: "activating_native")
      expect(audit_actions.last).to eq("timekeeping_period_ownership_fence#activation_refused")
    end

    it "records a completion refused because the fence isn't activating" do
      begin_activation!
      complete_activation!
      expect { complete_activation! }.to raise_error(error_class) { |e| expect(e.code).to eq("activation_not_in_progress") }
      expect(fence.state).to eq("native_active")
      expect(events.last).to have_attributes(event_type: "activation_refused", refusal_code: "activation_not_in_progress",
        from_state: "native_active", to_state: "native_active")
      expect(audit_actions.last).to eq("timekeeping_period_ownership_fence#activation_refused")
    end

    it "refuses completion while a pay period created during activation spans the date, until it no longer does" do
      begin_activation!
      spanning = create(:pay_period, company: company, start_date: Date.new(2026, 12, 13), end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24))
      expect { complete_activation! }.to raise_error(error_class) do |error|
        expect(error).to have_attributes(code: "boundary_overlaps_pay_period", status: :conflict)
        expect(error.details[:pay_period_ids]).to eq([ spanning.id ])
      end
      expect(fence.state).to eq("activating_native")
      expect(events.last).to have_attributes(event_type: "activation_refused", refusal_code: "boundary_overlaps_pay_period")

      with_tenant { spanning.update_columns(correction_status: "voided") }
      expect(complete_activation!.fence.state).to eq("native_active")
    end
  end

  describe "complete_activation with an external source" do
    let!(:source) { fence_source!(company) }

    before { begin_activation! }

    it "binds the source and publishes what the source must fence" do
      expect(fence).to have_attributes(time_tracking_source_id: source.id, external_source_key: "aire_services")
      request = with_tenant { described_class::Presenter.fence_payload(fence).fetch(:external_fence_request) }
      expect(request).to include(contract_version: 1, direction: "activate_native", source_key: "aire_services",
        source_connection_uuid: source.connection_uuid, native_effective_on: "2026-12-16", activation_generation: 1,
        fence_nonce: fence.fence_nonce, external_proof_required: true)
      expect(request.fetch(:required_in_flight_categories)).to eq(described_class::ExternalProof::IN_FLIGHT_CATEGORIES)
    end

    it "activates with a signed proof that the source fenced and accounted for every in-flight write, even with zero punches" do
      proof = external_fence_verification(fence, source)
      result = complete_activation!(verification: proof)

      expect(result.fence).to have_attributes(state: "native_active", external_fence_checksum: proof.fetch("checksum"))
      expect(result.fence.external_fenced_at).to be_within(1.second).of(Time.iso8601(proof.fetch("fenced_at")))
      expect(result.fence.external_in_flight_accounted_at).to be_within(1.second).of(Time.iso8601(proof.fetch("accounted_at")))
      expect(result.event).to have_attributes(proof_checksum: proof.fetch("checksum"), outcome: "applied")
      expect(result.event.external_proof).not_to have_key("signature")
      expect(result.event.native_inventory).to include("open_shifts" => 0, "unhandled" => 0)
    end

    it "accepts proof for in-flight writes the source observed and accounted for (including pinned precreated drafts)" do
      proof = external_fence_verification(fence, source, in_flight: {
        "pending_finalizers" => accounted(1), "in_flight_batches" => accounted(2), "precreated_drafts" => accounted(3)
      })
      expect(complete_activation!(verification: proof).fence.state).to eq("native_active")
    end

    it "keeps both writers closed when the proof never arrives: an interrupted activation with no punches stays activating" do
      expect { complete_activation!(verification: nil) }.to raise_error(error_class) { |e| expect(e.code).to eq("external_proof_missing") }
      expect(fence.state).to eq("activating_native")
      with_tenant do
        expect(described_class.native_block(company: company, work_dates: [ effective_on ])).to have_attributes(code: "period_ownership_fence_blocked")
        legacy_period = create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
        native_period = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
        expect(described_class.external_block(pay_period: native_period)).to be_present
        expect(described_class.external_block(pay_period: legacy_period)).to be_nil
      end
    end

    it "refuses a stale proof from an earlier generation with 409 stale_fence_generation" do
      stale = external_fence_verification(fence, source)
      begin_rollback!
      complete_rollback!
      begin_activation!(expected_generation: 2)
      expect(fence.activation_generation).to eq(3)

      expect { complete_activation!(verification: stale) }.to raise_error(error_class) do |error|
        expect(error).to have_attributes(code: "stale_fence_generation", status: :conflict)
        expect(error.details).to include(current_generation: 3, proof_generation: 1)
      end
      expect(fence.state).to eq("activating_native")
      expect(events.last).to have_attributes(event_type: "activation_refused", refusal_code: "stale_fence_generation")
    end

    it "refuses a caller on a stale generation before looking at the proof" do
      proof = external_fence_verification(fence, source)
      expect { complete_activation!(verification: proof, expected_generation: 0) }.to raise_error(error_class) { |e| expect(e.code).to eq("stale_fence_generation") }
      expect(fence.state).to eq("activating_native")
    end

    {
      "writes not fenced" => [ { "external_writes_fenced" => false }, "external_writes_not_fenced" ],
      "fenced from the wrong date" => [ { "fenced_from_work_date" => "2026-12-17" }, "external_writes_not_fenced" ],
      "another effective date" => [ { "native_effective_on" => "2026-12-31" }, "external_proof_mismatch" ],
      "another nonce" => [ { "fence_nonce" => "f" * 32 }, "external_proof_mismatch" ],
      "another source" => [ { "source_connection_uuid" => "00000000-0000-0000-0000-000000000000" }, "external_proof_mismatch" ],
      "a newer generation than Payroll started" => [ { "activation_generation" => 9 }, "external_proof_mismatch" ],
      "the wrong direction" => [ { "direction" => "release_external" }, "external_proof_invalid" ],
      "an unsupported version" => [ { "contract_version" => 2 }, "external_proof_invalid" ],
      "a future fenced_at" => [ { "fenced_at" => "2026-12-10T12:00:00+10:00" }, "external_proof_invalid" ]
    }.each do |label, (overrides, code)|
      it "refuses a proof with #{label} (#{code}) and leaves the handoff interrupted" do
        proof = external_fence_verification(fence, source, overrides: overrides)
        expect { complete_activation!(verification: proof) }.to raise_error(error_class) { |e| expect(e.code).to eq(code) }
        expect(fence.state).to eq("activating_native")
        expect(events.last).to have_attributes(event_type: "activation_refused", outcome: "refused", refusal_code: code)
      end
    end

    it "refuses a proof with an unaccounted in-flight write in any category" do
      described_class::ExternalProof::IN_FLIGHT_CATEGORIES.each do |category|
        proof = external_fence_verification(fence, source, in_flight: { category => { "observed" => 2, "accounted" => 1 } })
        expect { complete_activation!(verification: proof) }.to raise_error(error_class) do |error|
          expect(error.code).to eq("external_in_flight_unaccounted")
          expect(error.details[:unaccounted_categories]).to eq([ category ])
        end
      end
      missing = external_fence_verification(fence, source)
      missing["in_flight"].delete("precreated_drafts")
      missing["checksum"] = described_class::ExternalProof.checksum(missing)
      missing["signature"] = described_class::ExternalProof.sign(source, missing["checksum"])
      expect { complete_activation!(verification: missing) }.to raise_error(error_class) { |e| expect(e.code).to eq("external_in_flight_unaccounted") }
      expect(fence.state).to eq("activating_native")
    end

    it "refuses a tampered, unsigned or wrongly signed proof" do
      tampered = external_fence_verification(fence, source)
      tampered["in_flight"]["open_shifts"] = accounted(0).merge("note" => "edited")
      expect { complete_activation!(verification: tampered) }.to raise_error(error_class) { |e| expect(e.code).to eq("external_proof_checksum_invalid") }

      unsigned = external_fence_verification(fence, source, sign: false)
      expect { complete_activation!(verification: unsigned) }.to raise_error(error_class) { |e| expect(e.code).to eq("external_proof_signature_invalid") }

      forged = external_fence_verification(fence, source)
      forged["signature"] = OpenSSL::HMAC.hexdigest("SHA256", "another-secret", forged["checksum"])
      expect { complete_activation!(verification: forged) }.to raise_error(error_class) { |e| expect(e.code).to eq("external_proof_signature_invalid") }
      expect(fence.state).to eq("activating_native")
    end

    it "cannot authenticate a proof from a source that has no shared secret" do
      proof = external_fence_verification(fence, source)
      source.update_columns(shared_secret: nil)
      expect { complete_activation!(verification: proof) }.to raise_error(error_class) { |e| expect(e.code).to eq("external_proof_unverifiable") }
    end

    it "still refuses to activate while native shifts are open, however good the proof" do
      open_native_shift!
      proof = external_fence_verification(fence, source)
      expect { complete_activation!(verification: proof) }.to raise_error(error_class) { |e| expect(e.code).to eq("native_in_flight_unaccounted") }
      expect(fence.state).to eq("activating_native")
    end
  end

  describe "rollback" do
    let!(:source) { fence_source!(company) }

    def activate!
      begin_activation!
      complete_activation!(verification: external_fence_verification(fence, source))
    end

    it "cannot start unless a handoff is active or interrupted" do
      expect { begin_rollback!(expected_generation: 0) }.to raise_error(error_class) { |e| expect(e.code).to eq("fence_not_found") }
      begin_activation!
      complete_activation!(verification: external_fence_verification(fence, source))
      begin_rollback!
      complete_rollback!
      expect { begin_rollback! }.to raise_error(error_class) { |e| expect(e.code).to eq("transition_not_allowed") }
    end

    it "rolls an active handoff back in two verified steps and hands the external writer a signed release" do
      activate!
      started = begin_rollback!
      expect(started.fence).to have_attributes(state: "rolling_back_to_legacy", activation_generation: 2)
      expect(started.fence.native_fenced_at).to be_present
      with_tenant do
        # Native opens are closed and the external writer stays closed until the release.
        expect(described_class.native_block(company: company, work_dates: [ effective_on ])).to be_present
        native_period = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
        expect(described_class.external_block(pay_period: native_period)).to be_present
      end

      finished = complete_rollback!
      expect(finished.fence).to have_attributes(state: "legacy_only", activation_generation: 2)
      expect(finished.fence).to have_attributes(external_fenced_at: nil, external_fence_checksum: nil, activated_at: nil)
      expect(finished.fence.rolled_back_at).to be_present
      release = finished.release
      expect(release).to include("contract_version" => 1, "direction" => "release_external", "source_key" => "aire_services",
        "source_connection_uuid" => source.connection_uuid, "native_effective_on" => "2026-12-16", "activation_generation" => 2,
        "native_writer_fenced" => true, "native_in_flight" => { "open_shifts" => 0, "unclosed_native_periods" => 0, "uncovered_native_shifts" => 0 })
      expect(release["checksum"]).to eq(described_class::ExternalProof.checksum(release))
      expect(release["signature"]).to eq(OpenSSL::HMAC.hexdigest("SHA256", source.shared_secret, release["checksum"]))
      expect(events.map(&:event_type)).to eq(%w[activation_begun activation_completed rollback_begun rollback_completed])
    end

    it "refuses to hand the external writer back while a native shift is still open" do
      activate!
      begin_rollback!
      open_native_shift!
      expect { complete_rollback! }.to raise_error(error_class) do |error|
        expect(error).to have_attributes(code: "native_in_flight_unaccounted", status: :conflict)
        expect(error.details.dig(:native_in_flight, "open_shifts")).to eq(1)
      end
      expect(fence.state).to eq("rolling_back_to_legacy")
      expect(events.last).to have_attributes(event_type: "rollback_refused", outcome: "refused")
    end

    it "refuses to hand the external writer back while an uncommitted native period holds native time" do
      activate!
      begin_rollback!
      native_period = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
      native_shift!(status: "completed", work_date: effective_on)
      expect { complete_rollback! }.to raise_error(error_class) do |error|
        expect(error.code).to eq("native_in_flight_unaccounted")
        expect(error.details.dig(:native_in_flight, "unclosed_native_period_ids")).to eq([ native_period.id ])
      end
      with_tenant { native_period.update_columns(status: "committed") }
      expect(complete_rollback!.fence.state).to eq("legacy_only")
    end

    it "refuses to hand the external writer back while an uncommitted correction run holds native time" do
      activate!
      begin_rollback!
      correction = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
      with_tenant { correction.update_columns(correction_status: "correction") }
      native_shift!(status: "completed", work_date: effective_on)
      expect { complete_rollback! }.to raise_error(error_class) do |error|
        expect(error.details.dig(:native_in_flight, "unclosed_native_period_ids")).to eq([ correction.id ])
      end
    end

    it "refuses to hand the external writer back over completed native shifts that no pay period has picked up yet" do
      activate!
      begin_rollback!
      native_shift!(status: "completed", work_date: effective_on + 1)
      expect(with_tenant { PayPeriod.where(company_id: company.id).count }).to eq(0)
      expect { complete_rollback! }.to raise_error(error_class) do |error|
        expect(error).to have_attributes(code: "native_in_flight_unaccounted", status: :conflict)
        expect(error.details.dig(:native_in_flight, "uncovered_native_shifts")).to eq(1)
      end
      expect(fence.state).to eq("rolling_back_to_legacy")
      expect(events.last.native_inventory).to include("uncovered_native_shifts" => 1, "unhandled" => 1)

      # A committed pay period covering the shift accounts for it.
      committed = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
      with_tenant { committed.update_columns(status: "committed") }
      expect(complete_rollback!.fence.state).to eq("legacy_only")
    end

    it "does not mint a release for a newer generation when an old complete_rollback request id is replayed" do
      activate!
      begin_rollback!
      request_id = SecureRandom.uuid
      first = complete_rollback!(request_id: request_id)
      expect(first.release).to include("activation_generation" => 2)

      # Replay while the fence is still legacy_only at generation 2 re-derives the same release.
      same = complete_rollback!(request_id: request_id)
      expect(same.replayed).to be(true)
      expect(same.release).to include("direction" => "release_external", "activation_generation" => 2)

      begin_activation!(expected_generation: 2)
      expect(fence).to have_attributes(state: "activating_native", activation_generation: 3)
      [ "activating_native", "native_active", "rolling_back_to_legacy" ].each do |state|
        case state
        when "native_active" then complete_activation!(verification: external_fence_verification(fence, source))
        when "rolling_back_to_legacy" then begin_rollback!
        end
        replay = complete_rollback!(request_id: request_id, expected_generation: fence.activation_generation)
        expect(replay).to have_attributes(replayed: true, release: nil)
        expect(replay.event.activation_generation).to eq(2)
        expect(fence.state).to eq(state)
      end
    end

    it "records a rollback completion refused because no rollback is in progress" do
      activate!
      expect { complete_rollback! }.to raise_error(error_class) { |e| expect(e.code).to eq("rollback_not_in_progress") }
      expect(fence.state).to eq("native_active")
      expect(events.last).to have_attributes(event_type: "rollback_refused", refusal_code: "rollback_not_in_progress",
        from_state: "native_active", to_state: "native_active")
      expect(audit_actions.last).to eq("timekeeping_period_ownership_fence#rollback_refused")
    end

    it "replays the exact release it issued, even when the request ran at a different instant than the event was written" do
      activate!
      begin_rollback!
      request_id = SecureRandom.uuid
      issued_at = Time.current - 90.seconds
      first = with_tenant do
        fence_transitions(company, admin, now: issued_at)
          .complete_rollback(request_id: request_id, expected_generation: fence.activation_generation, reason: "Rolled back")
      end
      expect(first.release["released_at"]).to eq(issued_at.iso8601)
      expect(first.event.created_at.iso8601).not_to eq(issued_at.iso8601)

      travel 1.day
      replay = complete_rollback!(request_id: request_id)
      expect(replay.replayed).to be(true)
      expect(replay.release).to eq(first.release)
      expect(JSON.generate(replay.release)).to eq(JSON.generate(first.release))
    end

    it "replays the release as issued after the source's signing secret is rotated, never re-signing it" do
      activate!
      begin_rollback!
      request_id = SecureRandom.uuid
      first = complete_rollback!(request_id: request_id)
      original_secret = source.reload.shared_secret

      rotated = rotate_fence_source_secret!(source)
      expect(rotated.shared_secret).not_to eq(original_secret)
      # Re-signing with the new secret would change the signature.
      expect(described_class::ExternalProof.sign(rotated, first.release["checksum"])).not_to eq(first.release["signature"])

      # The stored release went through a jsonb round trip, which reorders keys.
      stored = with_tenant { TimekeepingPeriodOwnershipFenceEvent.find(first.event.id).external_proof.fetch("external_release") }
      expect(stored).to eq(first.release)
      expect(stored.keys).not_to eq(first.release.keys)

      replay = complete_rollback!(request_id: request_id)
      expect(replay.replayed).to be(true)
      expect(replay.release).to eq(first.release)
      expect(replay.release.values_at("released_at", "checksum", "signature")).to eq(first.release.values_at("released_at", "checksum", "signature"))
      # Byte for byte, key order included.
      expect(JSON.generate(replay.release)).to eq(JSON.generate(first.release))
      expect(first.release.keys).to eq(first.release.keys.sort)
    end

    it "binds a stale refusal to the step that submitted it" do
      activate!
      request_id = SecureRandom.uuid
      expect { complete_activation!(request_id: request_id, expected_generation: 0) }
        .to raise_error(error_class) { |e| expect(e.code).to eq("stale_fence_generation") }
      expect(events.last).to have_attributes(event_type: "stale_generation_rejected", external_proof: { "submitted_step" => "complete_activation" })

      # The same id for another step is reuse, not the recorded refusal, and changes nothing.
      expect { begin_rollback!(request_id: request_id) }.to raise_error(error_class) { |e| expect(e.code).to eq("request_reused") }
      expect(fence.state).to eq("native_active")
      # A retry of the original step still gets its recorded refusal.
      expect { complete_activation!(request_id: request_id, expected_generation: 0) }.to raise_error(error_class) do |error|
        expect(error.code).to eq("stale_fence_generation")
        expect(error.details).to include(replayed: true)
      end
    end

    describe "aborting an interrupted activation with Phone clock off" do
      it "rolls back an activation that never completed without the switches, keeping the drain checks" do
        begin_activation!
        # Native time recorded before the switches went off still has to drain.
        native_shift!(status: "completed", work_date: effective_on + 1)
        switches_off!
        expect(described_class.enabled?(company)).to be(false)
        expect(with_tenant { described_class.abortable?(company) }).to be(true)
        expect { complete_activation! }.to raise_error(ModuleSwitch::Off)

        expect(begin_rollback!.fence).to have_attributes(state: "rolling_back_to_legacy", activation_generation: 2)
        expect { complete_rollback! }.to raise_error(error_class) { |e| expect(e.code).to eq("native_in_flight_unaccounted") }
        committed = create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
        with_tenant { committed.update_columns(status: "committed") }
        expect(complete_rollback!.fence).to have_attributes(state: "legacy_only", activation_generation: 2)
      end

      it "replays a lost complete_rollback response with its release, for that request only" do
        begin_activation!
        switches_off!
        begin_rollback!
        request_id = SecureRandom.uuid
        first = complete_rollback!(request_id: request_id)
        expect(first.fence).to have_attributes(state: "legacy_only", activation_generation: 2)
        expect(events.last.external_proof).to include("aborted_activation" => true, "released_at" => first.release["released_at"],
          "external_release" => first.release)

        expect(with_tenant { described_class.abort_replayable?(company, request_id: request_id.upcase) }).to be(true)
        replay = complete_rollback!(request_id: request_id)
        expect(replay.replayed).to be(true)
        expect(replay.release).to eq(first.release)
        expect(JSON.generate(replay.release)).to eq(JSON.generate(first.release))

        expect(with_tenant { described_class.abort_replayable?(company, request_id: SecureRandom.uuid) }).to be(false)
        expect { complete_rollback!(request_id: SecureRandom.uuid) }.to raise_error(ModuleSwitch::Off)
        expect(with_tenant { described_class.abort_replayable?(company, request_id: "not-a-uuid") }).to be(false)
      end

      it "doesn't replay a native_active rollback once the switches are off" do
        activate!
        begin_rollback!
        request_id = SecureRandom.uuid
        complete_rollback!(request_id: request_id)
        expect(events.last.external_proof).to include("aborted_activation" => false)

        switches_off!
        expect(with_tenant { described_class.abort_replayable?(company, request_id: request_id) }).to be(false)
        expect { complete_rollback!(request_id: request_id) }.to raise_error(ModuleSwitch::Off)
      end

      it "still needs the switches to roll back a handoff that reached native_active" do
        activate!
        switches_off!
        expect(with_tenant { described_class.abortable?(company) }).to be(false)
        expect { begin_rollback! }.to raise_error(ModuleSwitch::Off)
        expect(fence.state).to eq("native_active")
      end
    end

    it "can roll back an interrupted activation that saw no punches" do
      begin_activation!
      expect(begin_rollback!.fence).to have_attributes(state: "rolling_back_to_legacy", activation_generation: 2)
      expect(complete_rollback!.fence).to have_attributes(state: "legacy_only", activation_generation: 2)
    end

    it "refuses a stale caller on either rollback step" do
      activate!
      expect { begin_rollback!(expected_generation: 0) }.to raise_error(error_class) { |e| expect(e.code).to eq("stale_fence_generation") }
      begin_rollback!
      expect { complete_rollback!(expected_generation: 1) }.to raise_error(error_class) { |e| expect(e.code).to eq("stale_fence_generation") }
      expect(fence.state).to eq("rolling_back_to_legacy")
    end

    it "allows a new activation with a new date and a higher generation after a rollback" do
      activate!
      begin_rollback!
      complete_rollback!
      result = begin_activation!(expected_generation: 2, native_effective_on: "2027-01-01")
      expect(result.fence).to have_attributes(state: "activating_native", activation_generation: 3, native_effective_on: Date.new(2027, 1, 1))
      expect(result.fence.external_fence_checksum).to be_nil
    end

    it "keeps native_active proof columns required by the database" do
      activate!
      expect { TenantScope.with_company(company.id) { fence.update_columns(external_in_flight_accounted_at: nil) } }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_pof_native_active_proof_check/)
    end
  end

  describe "native writer blocks" do
    let(:dates) { { legacy: effective_on - 1, native: effective_on } }

    def block_for(date, kind: :open)
      with_tenant { described_class.native_block(company: company, work_dates: [ date ], kind: kind) }
    end

    it "closes every date to the native writer in legacy_only and activating_native: legacy dates stay with the external writer" do
      %w[legacy_only activating_native].each do |state|
        other = fence_demo_company(name: "Native blocks #{state}", organization: organization)
        force_fence!(other, admin, state: state, generation: state == "legacy_only" ? 0 : 1)
        TenantScope.with_company(other.id) do
          %i[open close].each do |kind|
            expect(described_class.native_block(company: other, work_dates: [ dates[:native] ], kind: kind))
              .to have_attributes(code: "period_ownership_fence_blocked", state: state)
            expect(described_class.native_block(company: other, work_dates: [ dates[:legacy] ], kind: kind))
              .to have_attributes(code: "period_ownership_fence_blocked", state: state)
          end
        end
      end
    end

    it "opens native dates only in native_active and closes legacy dates then" do
      force_fence!(company, admin, state: "native_active")
      expect(block_for(dates[:native])).to be_nil
      expect(block_for(dates[:native], kind: :close)).to be_nil
      expect(block_for(dates[:legacy])).to have_attributes(code: "period_ownership_fence_blocked")
      expect(block_for(dates[:legacy], kind: :close)).to be_present
    end

    it "closes new native writes while rolling back but lets open shifts on native dates drain, never legacy dates" do
      force_fence!(company, admin, state: "rolling_back_to_legacy", generation: 2)
      expect(block_for(dates[:native])).to be_present
      expect(block_for(dates[:native], kind: :close)).to be_nil
      expect(block_for(dates[:legacy])).to be_present
      expect(block_for(dates[:legacy], kind: :close)).to be_present
    end

    it "blocks a write that touches any closed date" do
      force_fence!(company, admin, state: "native_active")
      with_tenant do
        expect(described_class.native_block(company: company, work_dates: [ dates[:native], dates[:legacy] ])).to be_present
      end
    end
  end

  describe "native period blocks (cutoff and hours projection)" do
    let(:legacy_period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20)) }
    let(:native_period) { create(:pay_period, company: company, start_date: effective_on, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5)) }

    def block_for(period, kind: :close)
      with_tenant { described_class.native_period_block(pay_period: period, kind: kind) }
    end

    it "is inert without a fence" do
      expect(block_for(legacy_period)).to be_nil
      expect(block_for(native_period)).to be_nil
    end

    it "gives native no period until the handoff is verified, then only native periods" do
      force_fence!(company, admin, state: "activating_native")
      expect(block_for(legacy_period)).to be_present
      expect(block_for(native_period)).to be_present
      TenantScope.with_company(company.id) { fence.update_columns(state: "native_active", external_fenced_at: Time.current, external_fence_checksum: "b" * 64, external_in_flight_accounted_at: Time.current, native_in_flight_accounted_at: Time.current, activated_at: Time.current) }
      expect(block_for(native_period)).to be_nil
      expect(block_for(legacy_period)).to be_present
      straddling = create(:pay_period, company: company, start_date: Date.new(2026, 12, 10), end_date: Date.new(2026, 12, 24), pay_date: Date.new(2026, 12, 30))
      expect(block_for(straddling)).to be_present
    end

    it "closes legacy periods in legacy_only too" do
      force_fence!(company, admin, state: "legacy_only", generation: 0)
      expect(block_for(legacy_period)).to be_present
      expect(block_for(native_period)).to be_present
    end

    it "lets only native periods drain while rolling back" do
      force_fence!(company, admin, state: "rolling_back_to_legacy", generation: 2)
      expect(block_for(native_period, kind: :close)).to be_nil
      expect(block_for(native_period, kind: :open)).to be_present
      expect(block_for(legacy_period, kind: :close)).to be_present
    end
  end
end
