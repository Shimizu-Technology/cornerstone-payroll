# frozen_string_literal: true

require "rails_helper"

# p4.01 (#892): two-direction recovery rehearsal. Runs rolled back and
# read-only, and must never leave both clocks open.
RSpec.describe Timekeeping::Cutover::RecoveryVerifier do
  let(:effective_on) { Date.new(2027, 1, 1) }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:model_class) { described_class::FenceModel }

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def rehearse(**options)
    in_company { described_class.new(company: company, native_effective_on: effective_on, **options).call }
  end

  def check(report, code)
    report.fetch("checks").find { |entry| entry["code"] == code } || raise("no check #{code}")
  end

  def fresh_model(**options)
    model_class.new(native_effective_on: effective_on, **options)
  end

  describe "the rehearsal report" do
    it "passes every check on an empty company and persists nothing" do
      # p3.16 now defines the model; hide it to keep a Payroll without p3.16 covered.
      hide_const("TimekeepingPeriodOwnershipFence")
      report = rehearse

      expect(report["passed"]).to be(true)
      expect(report.fetch("checks").reject { |entry| entry["passed"] }).to be_empty
      expect(report).to include("rehearsal_only" => true, "rehearsal_mode" => "in_memory_contract", "persisted_changes" => [],
        "fence_seam" => "fence_not_yet_deployed", "contract_passed" => true,
        "live_fence" => { "status" => "fence_not_yet_deployed", "verified" => false })
      expect(report["checks"].pluck("evidence").uniq).to contain_exactly("in_memory_contract", "persistence")
      expect(report["checks"].pluck("code")).not_to include("fence_state_machine_parity", "live_fence_recoverable")
      expect(report["digest"]).to eq(TimeTracking::CanonicalPayload.checksum(report.except("digest")))
    end

    it "is deterministic" do
      expect(rehearse).to eq(rehearse)
    end

    it "requires an explicit rehearsal" do
      expect { described_class.new(company: company, native_effective_on: effective_on, rehearsal_only: false) }
        .to raise_error(ArgumentError, /rehearsal_only: true/)
      expect { described_class.new(company: company, native_effective_on: "soon") }.to raise_error(ArgumentError, /YYYY-MM-DD/)
    end

    it "carries no personal data" do
      worker = TenantScope.as_system(reason: "Spec fixture") { create(:employee, company: company) }
      in_company do
        period = create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31),
          pay_date: Date.new(2027, 1, 5), status: "committed", committed_at: Time.current)
        create(:payroll_item, pay_period: period, employee: worker, company: company, check_number: "9201")
      end

      json = JSON.generate(rehearse)

      [ worker.first_name, worker.last_name, worker.email, "9201" ].compact.each { |value| expect(json).not_to include(value.to_s) }
    end
  end

  describe "interrupted activation with zero observed native punches" do
    it "stays fenced, then rolls back to legacy" do
      report = rehearse
      steps = report["steps"].select { |s| s["scenario"] == "interrupted_activation" }

      expect(check(report, "interrupted_activation_zero_punches_stays_fenced")).to include("passed" => true)
      expect(check(report, "interrupted_activation_rolls_back_cleanly")).to include("passed" => true)
      expect(steps.map { |s| s["step"] }).to eq(%w[begin_activation complete_activation_without_external_fence begin_rollback complete_rollback])
      expect(steps.first(2)).to all(include("state" => "activating_native", "external_clock_open" => false, "native_clock_open" => false))
      expect(steps[1]).to include("outcome" => "refused", "code" => "external_fence_unverified")
      expect(steps.last).to include("state" => "legacy_only", "external_clock_open" => true, "native_clock_open" => false,
        "owner_regime" => "legacy_last_payroll")
    end
  end

  describe "an earlier activation retry" do
    it "is refused as stale and cannot reopen both clocks" do
      report = rehearse
      retries = report["steps"].select { |s| s["step"].start_with?("retry_") }

      expect(check(report, "stale_activation_retry_rejected_fail_closed")).to include("passed" => true)
      expect(check(report, "never_two_clocks_open")["detail"]).to eq("max_active_clocks=1")
      expect(retries.size).to eq(3)
      expect(retries).to all(include("outcome" => "refused", "code" => "stale_fence_generation"))
      expect(retries.map { |s| s["state"] }).to eq(%w[rolling_back_to_legacy legacy_only legacy_only])
      expect(retries.map { |s| [ s["external_clock_open"], s["native_clock_open"] ].count(true) }.max).to be <= 1
      expect(check(report, "current_generation_activation_still_allowed")).to include("passed" => true)
    end

    it "does not change the model when a stale step is refused" do
      model = fresh_model
      model.begin_activation(expected_generation: 0)
      model.begin_rollback(expected_generation: 1)
      model.complete_rollback(expected_generation: 2)
      snapshot = [ model.state, model.generation, model.active_clocks_count ]

      [ -> { model.complete_activation(expected_generation: 1, external_fence_verified: true) },
        -> { model.begin_activation(expected_generation: 0) },
        -> { model.begin_rollback(expected_generation: 1) },
        -> { model.complete_rollback(expected_generation: 1) } ].each do |attempt|
        expect(attempt.call).to have_attributes(applied: false, code: "stale_fence_generation")
      end
      expect([ model.state, model.generation, model.active_clocks_count ]).to eq(snapshot)
    end
  end

  describe "rollback" do
    it "restores legacy ownership once native writes are accounted for" do
      report = rehearse
      steps = report["steps"].select { |s| s["scenario"] == "native_active_rollback" }

      expect(check(report, "rollback_refused_while_native_writes_unhandled")).to include("passed" => true)
      expect(check(report, "clean_rollback_restores_legacy_ownership")).to include("passed" => true)
      expect(steps.map { |s| [ s["step"], s["outcome"], s["state"] ] }).to eq([
        %w[begin_activation applied activating_native],
        %w[complete_activation applied native_active],
        %w[begin_rollback applied rolling_back_to_legacy],
        %w[complete_rollback_with_unhandled_native_writes refused rolling_back_to_legacy],
        %w[complete_rollback applied legacy_only]
      ])
      expect(steps[1]).to include("native_clock_open" => true, "external_clock_open" => false, "owner_regime" => "native_payroll")
    end

    it "changes ownership only when a handoff completes" do
      report = rehearse

      expect(check(report, "ownership_changes_only_when_a_handoff_completes")).to include("passed" => true)
      expect(report["steps"].map { |s| s["owner_regime"] }.uniq).to contain_exactly("legacy_last_payroll", "native_payroll")
    end

    it "refuses to complete a rollback with unhandled native writes" do
      model = fresh_model
      model.begin_activation(expected_generation: 0)
      model.complete_activation(expected_generation: 1, external_fence_verified: true)
      model.record_native_punches(2)
      model.begin_rollback(expected_generation: 1)

      expect(model.complete_rollback(expected_generation: 2)).to have_attributes(applied: false, code: "native_in_flight_unaccounted")
      expect(model).to have_attributes(state: "rolling_back_to_legacy", unhandled_native_writes: 2)
      expect(model.active_clocks_count).to eq(0)
    end
  end

  describe "open payable item ownership" do
    it "keeps every open item single-owned and last-legacy actions permitted at every state" do
      worker = TenantScope.as_system(reason: "Spec fixture") { create(:employee, company: company) }
      in_company do
        period = create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31),
          pay_date: Date.new(2027, 1, 5), status: "committed", committed_at: Time.current)
        create(:payroll_item, pay_period: period, employee: worker, company: company, check_number: "9301",
          check_prepared_at: Time.current)
      end

      report = rehearse

      expect(report["items_rehearsed"]).to be > 14
      %w[last_legacy_actions_remain_permitted open_items_keep_single_owner prepared_and_replacement_instruments_keep_owner]
        .each { |code| expect(check(report, code)).to include("passed" => true) }
      model_class::STATES.each do |state|
        model = fresh_model(state: state)
        expect(model.legacy_action_permitted?(effective_on - 15)).to be(true)
        expect(model.owner_regime(effective_on - 15)).to eq("legacy_last_payroll")
        expect(model.owner_regime(effective_on)).to be_in(Timekeeping::Cutover::HandoffInventory::OWNERS)
      end
    end

    def fixture_worker
      TenantScope.as_system(reason: "Spec fixture") { create(:employee, company: company) }
    end

    it "fails when an open item is claimed by two paying paths" do
      worker = fixture_worker
      in_company do
        period = create(:pay_period, company: company, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15),
          pay_date: Date.new(2027, 1, 25))
        create(:payroll_item, pay_period: period, employee: worker, company: company)
        source = create(:time_tracking_source, company: company, source_type: "aire_services")
        create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source,
          company_id: company.id, status: "applied", applied_at: Time.current, source_processing_status: "payment_issued")
      end

      report = rehearse

      expect(report["passed"]).to be(false)
      expect(check(report, "open_items_keep_single_owner")).to include("passed" => false)
      expect(check(report, "open_items_keep_single_owner")["detail"]).to match(/conflicting=1.*uncommitted_payroll_run#/)
      expect(report["steps"].pluck("item_ownership_ok").uniq).to eq([ false ])
    end

    it "fails when an open item has no owner or no executable paying path" do
      worker = fixture_worker
      in_company do
        boundary = create(:pay_period, company: company, start_date: Date.new(2026, 12, 24), end_date: Date.new(2027, 1, 7),
          pay_date: Date.new(2027, 1, 12))
        create(:payroll_item, pay_period: boundary, employee: worker, company: company)
      end

      report = rehearse

      expect(report["passed"]).to be(false)
      expect(check(report, "open_items_keep_single_owner")["detail"]).to include("ownerless=1")
    end

    it "fails when a driver closes last-legacy actions during a handoff step" do
      strict = lambda do |effective|
        model_class.new(native_effective_on: effective).tap do |model|
          model.define_singleton_method(:legacy_action_permitted?) { |_start| state == "legacy_only" }
        end
      end

      report = rehearse(driver_factory: strict)

      expect(check(report, "last_legacy_actions_remain_permitted")["passed"]).to be(false)
      expect(report["steps"].reject { |s| s["legacy_actions_permitted"] }).not_to be_empty
    end

    context "with a late correction paid by a different period" do
      let(:origin_start) { Date.new(2026, 12, 1) }
      let(:target_start) { Date.new(2026, 12, 16) }

      before do
        approver = create(:user, organization: organization, company: company)
        in_company do
          origin = create(:pay_period, company: company, start_date: origin_start, end_date: Date.new(2026, 12, 15),
            pay_date: Date.new(2026, 12, 20), status: "committed", committed_at: Time.current)
          target = create(:pay_period, company: company, start_date: target_start, end_date: Date.new(2026, 12, 31),
            pay_date: Date.new(2027, 1, 5))
          seal = PayrollSourceSeal.create!(company: company, pay_period: origin, stage: "staff_approval", sealed_at: Time.current,
            payable_revision_digest: "a" * 64, source_digest: "b" * 64, spanning_started_on: origin.start_date,
            spanning_ended_on: origin.end_date, material_ended_on: origin.end_date)
          PayrollLateCorrectionDisposition.create!(company: company, pay_period: origin, payroll_source_seal: seal,
            base_source_digest: SecureRandom.hex(32), observed_source_digest: SecureRandom.hex(32), paying_path: "next_regular_payroll",
            deliver_by: Date.new(2026, 12, 28), reason: "Spec late correction reason", approved_by: approver,
            approved_at: Time.current, target_pay_period: target)
        end
      end

      def denying(blocked_start)
        lambda do |effective|
          model_class.new(native_effective_on: effective).tap do |model|
            model.define_singleton_method(:legacy_action_permitted?) { |start| start != blocked_start }
          end
        end
      end

      it "checks last-legacy actions on the paying target, not the originating period" do
        report = rehearse(driver_factory: denying(target_start))

        expect(report["passed"]).to be(false)
        expect(check(report, "last_legacy_actions_remain_permitted")["passed"]).to be(false)
      end

      it "does not fail for actions closed only on the period the correction came from" do
        report = rehearse(driver_factory: denying(origin_start))

        expect(check(report, "last_legacy_actions_remain_permitted")["passed"]).to be(true)
      end
    end

    it "closes new-period actions while a handoff step is in flight but never last-legacy ones" do
      model = fresh_model
      model.begin_activation(expected_generation: 0)

      expect(model.legacy_action_permitted?(effective_on)).to be(false)
      expect(model.legacy_action_permitted?(effective_on - 1)).to be(true)
    end
  end

  describe "read-only rehearsal" do
    it "makes the database refuse a write attempted during the rehearsal" do
      saboteur = lambda do |effective|
        model_class.new(native_effective_on: effective).tap do |model|
          model.define_singleton_method(:begin_activation) do |**args|
            Company.where(id: Thread.current[:spec_company_id]).update_all(updated_at: Time.current)
            super(**args)
          end
        end
      end
      Thread.current[:spec_company_id] = company.id

      expect { rehearse(driver_factory: saboteur) }.to raise_error(ActiveRecord::StatementInvalid, /read-only/)
    ensure
      Thread.current[:spec_company_id] = nil
    end

    it "lists the tables whose rows changed when the fingerprint differs" do
      before = described_class::Fingerprint.capture(company)
      in_company { create(:pay_period, company: company) }

      expect(described_class::Fingerprint.diff(before, described_class::Fingerprint.capture(company))).to eq(%w[pay_periods])
    end

    it "leaves the transaction writable afterwards" do
      rehearse

      expect(ActiveRecord::Base.connection.select_value("SHOW transaction_read_only")).to eq("off")
      expect { in_company { create(:pay_period, company: company) } }.not_to raise_error
    end
  end

  describe "a custom driver" do
    it "holds a driver backed by something else to the same checks" do
      sloppy = lambda do |effective|
        model_class.new(native_effective_on: effective).tap do |model|
          model.define_singleton_method(:external_clock_open?) { |_start = nil| true }
          model.define_singleton_method(:native_clock_open?) { |_start = nil| true }
        end
      end

      report = rehearse(driver_factory: sloppy)

      expect(report["rehearsal_mode"]).to eq("live_fence_driver")
      expect(report["passed"]).to be(false)
      expect(check(report, "never_two_clocks_open")["passed"]).to be(false)
    end
  end

  describe "with the real p3.16 fence model" do
    include PeriodOwnershipFenceHelpers

    it "matches the rehearsal state machine and verifies a recorded fence with nothing in flight" do
      report = rehearse
      expect(report["fence_seam"]).to eq("deployed")
      expect(check(report, "fence_state_machine_parity")).to include("passed" => true, "evidence" => "live_fence")
      expect(report["live_fence"]).to eq("status" => "deployed_no_recorded_fence", "verified" => false)

      actor = create(:user, role: :org_admin, organization: organization, company: company)
      force_fence!(company, actor, state: "native_active", effective_on: effective_on)
      report = rehearse
      expect(check(report, "live_fence_recoverable")).to include("passed" => true)
      expect(report["live_fence"]).to include("status" => "deployed_recorded", "verified" => true, "recorded_state" => "native_active")
      expect(report["passed"]).to be(true)
    end
  end

  describe "when the period ownership fence is deployed" do
    let(:fence_class) do
      Class.new do
        const_set(:STATES, %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze)
        const_set(:ENFORCING_STATES, %w[activating_native native_active rolling_back_to_legacy].freeze)

        class << self
          attr_accessor :row

          def table_exists? = true
          def find_by(*) = row
          def where(*) = TimekeepingShift.none
        end
      end
    end
    let(:row_class) { Struct.new(:state, :activation_generation, :native_effective_on, :time_tracking_source_id) }

    before { stub_const("TimekeepingPeriodOwnershipFence", fence_class) }

    it "keeps live fence evidence apart and verifies every recorded state when nothing is in flight" do
      model_class::STATES.each do |state|
        fence_class.row = row_class.new(state, 3, effective_on, nil)

        report = rehearse

        expect(report).to include("fence_seam" => "deployed", "rehearsal_mode" => "in_memory_contract", "contract_passed" => true)
        expect(check(report, "fence_state_machine_parity")).to include("passed" => true, "evidence" => "live_fence")
        expect(check(report, "live_fence_recoverable")).to include("passed" => true, "evidence" => "live_fence")
        expect(check(report, "live_fence_recoverable")["detail"]).to eq("recorded_state=#{state} unhandled_native_writes=0")
        expect(report["live_fence"]).to include("status" => "deployed_recorded", "verified" => true, "recorded_state" => state)
        expect(report["passed"]).to be(true)
      end
    end

    it "never calls the live fence recoverable when no fence is recorded" do
      fence_class.row = nil

      report = rehearse

      expect(check(report, "live_fence_recoverable")).to include("passed" => false, "detail" => "no recorded fence for this company")
      expect(report["live_fence"]).to eq("status" => "deployed_no_recorded_fence", "verified" => false)
      expect(report["contract_passed"]).to be(true)
      expect(report["passed"]).to be(false)
    end

    it "is not verified, and counts native writes from the earlier date, when the recorded date differs" do
      earlier = Date.new(2026, 12, 16)
      fence_class.row = row_class.new("legacy_only", 1, earlier, nil)
      allow(Timekeeping::Cutover::HandoffInventory).to receive(:native_in_flight).and_return("open_shifts" => 0, "unclosed_native_periods" => 0, "uncovered_native_shifts" => 0, "unhandled" => 0)

      report = rehearse

      expect(Timekeeping::Cutover::HandoffInventory).to have_received(:native_in_flight)
        .with(company: company, native_effective_on: earlier)

      expect(check(report, "live_fence_effective_date_matches")).to include("passed" => false, "evidence" => "live_fence")
      expect(report["live_fence"]).to include("verified" => false, "recorded_date_matches" => false)
      expect(report["passed"]).to be(false)
    end

    it "counts from the requested date when the recorded date is later, and is still not verified" do
      later = Date.new(2027, 1, 16)
      fence_class.row = row_class.new("legacy_only", 1, later, nil)
      allow(Timekeeping::Cutover::HandoffInventory).to receive(:native_in_flight).and_return("open_shifts" => 0, "unclosed_native_periods" => 0, "uncovered_native_shifts" => 0, "unhandled" => 0)

      report = rehearse

      expect(Timekeeping::Cutover::HandoffInventory).not_to have_received(:native_in_flight)
        .with(company: company, native_effective_on: later)

      expect(report["live_fence"]["verified"]).to be(false)
      expect(check(report, "live_fence_effective_date_matches")["passed"]).to be(false)
    end

    it "never calls the live fence recoverable while native writes are in flight" do
      fence_class.row = row_class.new("native_active", 2, effective_on, nil)
      allow(Timekeeping::Cutover::HandoffInventory).to receive(:native_in_flight)
        .and_return("open_shifts" => 1, "unclosed_native_periods" => 1, "uncovered_native_shifts" => 0, "unhandled" => 2)

      report = rehearse

      expect(check(report, "live_fence_recoverable")).to include("passed" => false,
        "detail" => "recorded_state=native_active unhandled_native_writes=2")
      expect(report["live_fence"]).to include("verified" => false, "unhandled_native_writes" => 2)
      expect(report["passed"]).to be(false)
    end

    it "fails when the deployed fence has drifted from the rehearsed state machine" do
      fence_class.send(:remove_const, :STATES)
      fence_class.const_set(:STATES, %w[legacy_only native_active].freeze)

      report = rehearse

      expect(check(report, "fence_state_machine_parity")["passed"]).to be(false)
      expect(report["live_fence"]["verified"]).to be(false)
      expect(report["passed"]).to be(false)
    end

    it "fails when the recorded fence is in an unknown state" do
      fence_class.row = row_class.new("sideways", 1, effective_on, nil)

      expect(check(rehearse, "live_fence_recoverable")["passed"]).to be(false)
    end
  end
end
