# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe Timekeeping::Cutover::BoundaryActivationPreflight do
  include ActiveSupport::Testing::TimeHelpers

  let(:payroll_sha) { "1" * 40 }
  let(:external_sha) { "2" * 40 }
  let(:effective_on) { Date.new(2027, 1, 1) }
  let(:boundary_time) { PayrollBusinessClock.zone.local(2027, 1, 1, 9, 0, 0) }
  let(:safe_env) { { "CONNECTED_PAYROLL_MODE" => "paused" } }

  let(:organization) { create(:organization, slug: "p403-org-#{SecureRandom.hex(4)}") }
  let(:live_company) do
    create(
      :company,
      organization: organization,
      name: "P403 Live Co #{SecureRandom.hex(3)}",
      payroll_environment: "live",
      demo: false,
      active: true
    )
  end
  let(:demo_company) do
    token = SecureRandom.hex(4)
    create(
      :company,
      organization: organization,
      name: "P403 Demo Co #{token}",
      payroll_environment: "live",
      demo: true,
      active: true,
      subdomain_slug: "p403-demo-#{token}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p403-demo-#{token}" }
    )
  end

  let(:live_admin) do
    create(:user, role: :org_admin, organization: organization, company: live_company,
      email: "p403-live-admin-#{SecureRandom.hex(4)}@example.test")
  end
  let(:live_employee) do
    create(:employee, company: live_company, first_name: "Maria", last_name: "Santos",
      email: "maria.santos.secret@example.test", hire_date: Date.new(2025, 1, 1), status: "active")
  end
  let(:live_worker) do
    create(:user, role: :portal_employee, organization: organization, company: live_company,
      email: "maria.portal.secret@example.test")
  end

  let(:demo_admin) do
    create(:user, role: :org_admin, organization: organization, company: demo_company,
      email: "p403-demo-admin-#{SecureRandom.hex(4)}@example.test")
  end
  let(:demo_employee) do
    create(:employee, company: demo_company, first_name: "Juan", last_name: "Cruz",
      email: "juan.cruz.secret@example.test", hire_date: Date.new(2025, 1, 1), status: "active")
  end
  let(:demo_worker_email) { "juan.portal.secret@demo-clock.example" }
  let(:demo_worker) do
    create(:user, role: :portal_employee, organization: organization, company: demo_company,
      email: demo_worker_email)
  end

  around do |example|
    saved_demo_outbound = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = demo_worker_email
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved_demo_outbound
  end

  def build_p318_shadow_report(target_company, unexplained_diff: 0, comparisons: nil, start_date: "2026-12-16", end_date: "2026-12-31", passed: nil)
    rows = comparisons || [
      { "worker" => "w1", "code" => "hours", "classification" => "exact_match" }
    ]
    body = {
      "version" => 1,
      "company_id" => target_company.id,
      "pay_period_id" => 101,
      "start_date" => start_date,
      "end_date" => end_date,
      "batch_sha256" => "a" * 64,
      "counts" => {
        "exact_match" => rows.count { |r| r["classification"] == "exact_match" },
        "explained_diff" => rows.count { |r| r["classification"] == "explained_diff" },
        "unexplained_diff" => unexplained_diff
      },
      "workers" => { "w1" => unexplained_diff.positive? ? "unexplained_diff" : "exact_match" },
      "delivery" => { "paper_checks" => 1, "direct_deposits" => 0, "issued_net" => "850.00" },
      "comparisons" => rows
    }
    body["passed"] = passed unless passed.nil?
    sha = TimeTracking::CanonicalPayload.checksum(body)
    report = TimeTracking::CanonicalPayload.canonicalize(body.merge("report_sha256" => sha))
    [ report, sha ]
  end

  def configure_company!(target_company, target_admin:, target_employee:, target_worker:, turn_on_switch: true, payroll_pin: true)
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!

    TenantScope.with_company(target_company.id) do
      target_company.client_operating_profiles.create!(
        effective_on: Date.new(2026, 1, 1),
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true,
        options: target_company.demo? ? { subdomain_enabled: true } : {}
      )
      activate_employee_app!(target_company, actor: target_admin)

      phone_switch = if turn_on_switch
        if target_company.demo?
          ModuleSwitch.turn_on_for_demo!(target_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: target_admin, expected_id: nil)
          CompanyModuleSwitch.open.find_by!(company_id: target_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        else
          CompanyModuleSwitch.create!(
            company: target_company,
            key: Timekeeping::PhoneClock::SWITCH_KEY,
            turned_on_by: target_admin,
            turned_on_at: boundary_time - 1.day
          )
        end
      end

      EmployeeAccountLink.create!(
        company: target_company,
        employee: target_employee,
        user: target_worker,
        status: "active",
        activated_at: boundary_time - 1.day
      )

      site = TimekeepingSite.create!(
        company: target_company,
        name: "Main Warehouse",
        code: "MAIN",
        timezone: PayrollBusinessClock::TIME_ZONE,
        status: "active",
        created_by_user: target_admin
      )

      clock_subject = TimekeepingClockSubject.create!(
        company: target_company,
        subject_kind: "employee",
        employee: target_employee
      )

      device = if phone_switch
        TimekeepingKioskDevice.create!(
          company: target_company,
          site: site,
          module_switch: phone_switch,
          name: "Front Desk Tablet",
          status: "paired",
          device_token_digest: Digest::SHA256.hexdigest("p403-device-token-#{SecureRandom.hex(8)}"),
          paired_at: boundary_time - 1.day,
          expires_at: boundary_time + 90.days,
          created_by_user: target_admin
        )
      end

      if payroll_pin
        TimekeepingKioskWorkerCredential.create!(
          company: target_company,
          clock_subject: clock_subject,
          employee: target_employee,
          status: "active",
          worker_code: "1001",
          pin_verifier: "v1$#{Digest::SHA256.hexdigest("pin-verifier-#{SecureRandom.hex(8)}")}",
          configured_at: boundary_time - 1.day,
          configured_by_user: target_admin
        )
      end

      assignment = TimekeepingWorkerAssignment.create!(
        company: target_company,
        clock_subject: clock_subject,
        employee: target_employee,
        status: "active",
        version: 1,
        assigned_at: boundary_time - 1.day,
        assigned_by_user: target_admin
      )
      TimekeepingWorkerAssignmentSite.create!(
        company: target_company,
        worker_assignment: assignment,
        site: site
      )

      { phone_switch: phone_switch, site: site, clock_subject: clock_subject, device: device }
    end
  end

  def build_preflight(target_company = demo_company, shadow_report: nil, shadow_report_sha256: nil, **overrides)
    if shadow_report.nil? && !overrides.key?(:omit_shadow_report)
      shadow_report, computed_sha = build_p318_shadow_report(target_company)
      shadow_report_sha256 ||= computed_sha
    end
    overrides.delete(:omit_shadow_report)

    described_class.new(
      company: target_company,
      native_effective_on: effective_on,
      payroll_release_sha: payroll_sha,
      external_release_sha: external_sha,
      shadow_report_sha256: shadow_report_sha256 || ("3" * 64),
      shadow_report: shadow_report,
      env: safe_env,
      now: boundary_time,
      **overrides
    )
  end

  # Stubs p3.16's exact contract: TimekeepingPeriodOwnershipFence model,
  # Timekeeping::PeriodOwnershipFence service, and ::Transitions.
  def stub_p316_fence!(target_company, state: "native_active", activation_generation: 3, fence_effective_on: effective_on, fence_id: 77)
    fence_struct = Data.define(:id, :company_id, :state, :activation_generation, :native_effective_on) do
      def enforcing?
        %w[activating_native native_active rolling_back_to_legacy].include?(state)
      end
    end
    record = fence_struct.new(
      id: fence_id,
      company_id: target_company.id,
      state: state,
      activation_generation: activation_generation,
      native_effective_on: fence_effective_on
    )

    model_class = Class.new do
      class << self
        attr_accessor :record

        def where(company_id:)
          record && record.company_id == company_id ? [ record ] : []
        end
      end
    end
    model_class.record = record
    stub_const("TimekeepingPeriodOwnershipFence", model_class)

    error_class = Class.new(StandardError) do
      attr_reader :code, :status

      def initialize(code, message, status: :conflict)
        @code = code
        @status = status
        super(message)
      end
    end

    owned_error_class = Class.new(StandardError) do
      attr_reader :code, :status

      def initialize(message)
        @code = "period_owned_by_native_timekeeping"
        @status = :conflict
        super(message)
      end
    end

    transition_result = Data.define(:fence, :replayed)
    transitions_class = Class.new do
      def initialize(company:, authorize:, now: Time.current)
        @company = company
        @authorize = authorize
        @now = now
        @seen = {}
      end

      def begin_rollback(request_id:, expected_generation:, reason:)
        fence = ::TimekeepingPeriodOwnershipFence.where(company_id: @company.id).first
        if expected_generation != fence.activation_generation
          raise ::Timekeeping::PeriodOwnershipFence::Error.new("stale_fence_generation", "Fence generation changed", status: :conflict)
        end

        if (prev = @seen[request_id])
          if prev != :begin_rollback
            raise ::Timekeeping::PeriodOwnershipFence::Error.new("request_id_reused", "Request ID reused for another step", status: :conflict)
          end
          return @result_class.new(fence: fence, replayed: true)
        end

        @seen[request_id] = :begin_rollback
        @result_class.new(fence: fence, replayed: false)
      end

      def complete_rollback(request_id:, expected_generation:, reason:)
        if @seen.key?(request_id) && @seen[request_id] != :complete_rollback
          raise ::Timekeeping::PeriodOwnershipFence::Error.new("request_id_reused", "Request ID reused for another step", status: :conflict)
        end

        fence = ::TimekeepingPeriodOwnershipFence.where(company_id: @company.id).first
        @result_class.new(fence: fence, replayed: false)
      end
    end
    transitions_class.define_method(:initialize) do |company:, authorize:, now: Time.current|
      @company = company
      @authorize = authorize
      @now = now
      @seen = {}
      @result_class = transition_result
    end

    fence_module = Module.new do
      module_function

      def fence_for(company, lock: nil)
        cid = company.respond_to?(:id) ? company.id : company
        ::TimekeepingPeriodOwnershipFence.where(company_id: cid).first
      end

      # The native writers' guards (phone clock, kiosk, staff entries, hours
      # projection) call these, with the same rules as p3.16's real module.
      def native_block(company:, work_dates:, kind: :open)
        fence = fence_for(company)
        return unless fence

        open = Array(work_dates).all? do |date|
          native = date >= fence.native_effective_on
          case fence.state
          when "native_active" then native
          when "rolling_back_to_legacy" then native && kind == :close
          else false
          end
        end
        return if open

        ::Timekeeping::PeriodOwnershipFence::Block.new(code: "period_ownership_fence_blocked", message: "Closed by the ownership fence.",
          details: { state: fence.state, activation_generation: fence.activation_generation })
      end

      # External writers take these locks before reading the fence, as with p3.16's real module.
      def lock_company_for_external_write!(company_id)
        organization_id = Company.where(id: company_id).pick(:organization_id)
        OrganizationLock.acquire!(organization_id, mode: "FOR SHARE")
        Company.lock("FOR SHARE").find(company_id)
      end

      def native_period_block(pay_period:, kind: :close)
        native_block(company: pay_period.company_id, work_dates: [ pay_period.start_date, pay_period.end_date ], kind: kind)
      end

      def require_external_writable!(pay_period:)
        fence = fence_for(pay_period.company_id)
        return unless fence&.enforcing?
        return if pay_period.end_date < fence.native_effective_on

        raise ::Timekeeping::PeriodOwnershipFence::PeriodOwnedByNative.new("Native Payroll timekeeping owns this period.")
      end
    end
    fence_module.const_set(:Block, Data.define(:code, :message, :details))
    fence_module.const_set(:Error, error_class)
    fence_module.const_set(:PeriodOwnedByNative, owned_error_class)
    fence_module.const_set(:Transitions, transitions_class)
    stub_const("Timekeeping::PeriodOwnershipFence", fence_module)
    record
  end

  describe "Finding 4: release pinning and p3.18 shadow report verification" do
    it "fails closed when shadow_report is missing, tampered, wrong company, non-zero unexplained_diff, or period >= boundary" do
      expect { build_preflight(demo_company, shadow_report: nil, omit_shadow_report: true) }
        .to raise_error(described_class::InvalidInputError, /shadow comparator report/)

      report, sha = build_p318_shadow_report(demo_company)
      tampered = report.deep_dup
      tampered["counts"]["exact_match"] = 999
      expect { build_preflight(demo_company, shadow_report: tampered, shadow_report_sha256: sha) }
        .to raise_error(described_class::InvalidInputError, /Recomputed canonical SHA-256/)

      wrong_co_report, wrong_co_sha = build_p318_shadow_report(live_company)
      expect { build_preflight(demo_company, shadow_report: wrong_co_report, shadow_report_sha256: wrong_co_sha) }
        .to raise_error(described_class::InvalidInputError, /company_id/)

      nonzero_report, nonzero_sha = build_p318_shadow_report(
        demo_company,
        unexplained_diff: 1,
        comparisons: [ { "worker" => "w1", "code" => "hours", "classification" => "unexplained_diff" } ]
      )
      expect { build_preflight(demo_company, shadow_report: nonzero_report, shadow_report_sha256: nonzero_sha) }
        .to raise_error(described_class::InvalidInputError, /unexplained_diff == 0/)

      unpassed_report, unpassed_sha = build_p318_shadow_report(demo_company, passed: false)
      expect { build_preflight(demo_company, shadow_report: unpassed_report, shadow_report_sha256: unpassed_sha) }
        .to raise_error(described_class::InvalidInputError, /passed must be true/)

      post_boundary_report, post_boundary_sha = build_p318_shadow_report(demo_company, end_date: "2027-01-01")
      expect { build_preflight(demo_company, shadow_report: post_boundary_report, shadow_report_sha256: post_boundary_sha) }
        .to raise_error(described_class::InvalidInputError, /ending before native_effective_on/)

      # Comparisons containing nil must be refused even with a valid digest
      nil_row_body = {
        "version" => 1, "company_id" => demo_company.id, "pay_period_id" => 101,
        "start_date" => "2026-12-16", "end_date" => "2026-12-31", "batch_sha256" => "a" * 64,
        "counts" => { "exact_match" => 0, "explained_diff" => 0, "unexplained_diff" => 0 },
        "workers" => {}, "delivery" => { "paper_checks" => 0, "direct_deposits" => 0, "issued_net" => "0.00" },
        "comparisons" => [ nil ]
      }
      nil_row_sha = TimeTracking::CanonicalPayload.checksum(nil_row_body)
      nil_row_report = nil_row_body.merge("report_sha256" => nil_row_sha)
      expect { build_preflight(demo_company, shadow_report: nil_row_report, shadow_report_sha256: nil_row_sha) }
        .to raise_error(described_class::InvalidInputError, /valid classification/)

      # Mismatched counts vs comparison tallies must be refused even with a valid digest
      mismatched_body = nil_row_body.merge(
        "counts" => { "exact_match" => 5, "explained_diff" => 0, "unexplained_diff" => 0 },
        "comparisons" => [ { "worker" => "w1", "code" => "hours", "classification" => "exact_match" } ]
      )
      mismatched_sha = TimeTracking::CanonicalPayload.checksum(mismatched_body)
      mismatched_report = mismatched_body.merge("report_sha256" => mismatched_sha)
      expect { build_preflight(demo_company, shadow_report: mismatched_report, shadow_report_sha256: mismatched_sha) }
        .to raise_error(described_class::InvalidInputError, /do not match comparison row tallies/)
    end
  end

  describe "Finding 1: strict p3.16 TimekeepingPeriodOwnershipFence state and activation_generation checks" do
    let!(:fixtures) do
      configure_company!(demo_company, target_admin: demo_admin, target_employee: demo_employee, target_worker: demo_worker)
    end

    it "fails closed when p3.16 fence is absent, in legacy_only/activating_native/rolling_back_to_legacy, unknown state, or missing activation_generation" do
      # p3.16 now defines the model; hide it to keep a Payroll without p3.16 covered.
      hide_const("TimekeepingPeriodOwnershipFence")
      expect(defined?(TimekeepingPeriodOwnershipFence)).to be_nil
      expect(build_preflight(demo_company).evaluate.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false, "code" => "period_ownership_fence_missing", "fence_installed" => false
      )

      stub_p316_fence!(demo_company, state: "legacy_only", activation_generation: 1)
      expect(build_preflight(demo_company).evaluate.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false, "code" => "period_ownership_fence_not_active", "fence_state" => "legacy_only"
      )

      stub_p316_fence!(demo_company, state: "activating_native", activation_generation: 2)
      expect(build_preflight(demo_company).evaluate.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false, "code" => "period_ownership_fence_activation_incomplete", "fence_state" => "activating_native"
      )

      stub_p316_fence!(demo_company, state: "rolling_back_to_legacy", activation_generation: 2)
      expect(build_preflight(demo_company).evaluate.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false, "code" => "period_ownership_fence_rolling_back", "fence_state" => "rolling_back_to_legacy"
      )

      stub_p316_fence!(demo_company, state: "native_active", activation_generation: nil)
      expect(build_preflight(demo_company).evaluate.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false, "code" => "period_ownership_fence_generation_missing", "activation_generation" => nil
      )

      stub_p316_fence!(demo_company, state: "native_active", activation_generation: 0)
      expect(build_preflight(demo_company).evaluate.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false, "code" => "period_ownership_fence_generation_invalid", "activation_generation" => 0
      )

      stub_p316_fence!(demo_company, state: "native_active", activation_generation: 4, fence_effective_on: effective_on)
      result = build_preflight(demo_company).evaluate
      expect(result.ready?).to be(true)
      expect(result.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => true, "code" => "ok", "fence_state" => "native_active", "activation_generation" => 4
      )
    end
  end

  describe "Finding 5: complete unique payment ownership (printed-but-undelivered & multi-path same-owner)" do
    let!(:fixtures) do
      configure_company!(demo_company, target_admin: demo_admin, target_employee: demo_employee, target_worker: demo_worker)
    end

    before { stub_p316_fence!(demo_company, state: "native_active", activation_generation: 2) }

    it "includes printed-but-undelivered employee and non-employee checks and excludes delivered/paid checks" do
      TenantScope.with_company(demo_company.id) do
        legacy_period = create(:pay_period, company: demo_company, start_date: Date.new(2026, 12, 16),
          end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 8), status: "committed")

        # Printed but NOT delivered -> MUST be tracked as pending obligation!
        printed_undelivered_item = create(:payroll_item, company: demo_company, pay_period: legacy_period,
          employee: demo_employee, pay_rate: 25, hours_worked: 40, gross_pay: 1000, net_pay: 850,
          payment_delivery_method: "paper_check", check_number: "9001", check_printed_at: boundary_time - 2.hours)

        # Printed but NOT paid non-employee check -> MUST be tracked as pending obligation!
        printed_unpaid_nec = create(:non_employee_check, company: demo_company, pay_period: legacy_period,
          payable_to: "Guam Secret Vendor LLC", amount: BigDecimal("300.00"), check_type: "vendor",
          payment_method: "check", check_number: "9501", printed_at: boundary_time - 2.hours, paid_at: nil)

        result = build_preflight(demo_company).evaluate
        owners_by_id = result.payment_owners.index_by { |e| e["obligation_id"] }

        expect(result.ready?).to be(true)
        expect(owners_by_id).to have_key("payroll_item_check:#{printed_undelivered_item.id}")
        expect(owners_by_id["payroll_item_check:#{printed_undelivered_item.id}"]["paying_path_count"]).to eq(1)
        expect(owners_by_id).to have_key("non_employee_check:#{printed_unpaid_nec.id}")
        expect(owners_by_id["non_employee_check:#{printed_unpaid_nec.id}"]["paying_path_count"]).to eq(1)

        json = JSON.generate(result.to_h)
        expect(json).not_to include("Juan", "Cruz", "Guam Secret Vendor LLC", demo_company.name)
      end
    end

    it "does NOT deduplicate two distinct target pay periods under the same owner label (paying_path_count == 2 fails closed)" do
      TenantScope.with_company(demo_company.id) do
        legacy_period = create(:pay_period, company: demo_company, start_date: Date.new(2026, 12, 16),
          end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 8), status: "approved")
        native_target_a = create(:pay_period, company: demo_company, start_date: Date.new(2027, 1, 1),
          end_date: Date.new(2027, 1, 15), pay_date: Date.new(2027, 1, 25), status: "draft")
        native_target_b = create(:pay_period, company: demo_company, start_date: Date.new(2027, 1, 16),
          end_date: Date.new(2027, 1, 31), pay_date: Date.new(2027, 2, 10), status: "draft")

        seal = PayrollSourceSeal.create!(
          company: demo_company, pay_period: legacy_period, stage: "staff_approval",
          payable_revision_digest: "a" * 64, source_digest: "b" * 64,
          spanning_started_on: Date.new(2026, 12, 13), spanning_ended_on: Date.new(2026, 12, 31),
          material_ended_on: Date.new(2026, 12, 31), sealed_by: demo_admin, sealed_at: boundary_time - 2.hours
        )
        disposition = PayrollLateCorrectionDisposition.create!(
          company: demo_company, pay_period: legacy_period, payroll_source_seal: seal,
          base_source_digest: "b" * 64, observed_source_digest: "c" * 64,
          paying_path: "next_regular_payroll", deliver_by: Date.new(2027, 1, 25),
          target_pay_period: native_target_a,
          reason: "Approved late adjustment linked to two native pay periods",
          approved_by: demo_admin, approved_at: boundary_time - 1.hour
        )
        PayrollLateCorrectionDelivery.create!(
          company: demo_company,
          pay_period: legacy_period,
          payroll_late_correction_disposition: disposition,
          target_pay_period: native_target_b,
          linked_by: demo_admin,
          linked_at: boundary_time - 30.minutes
        )

        result = build_preflight(demo_company).evaluate
        expect(result.ready?).to be(false)
        expect(result.readiness_checks["unique_payment_owners"]).to include(
          "passed" => false,
          "code" => "doubly_owned_obligations_present",
          "doubly_owned_obligation_ids" => [ "late_correction_disposition:#{disposition.id}" ]
        )
      end
    end
  end

  describe "Finding 2, 3, and 6: real service execution, fence gating, and production isolation" do
    around do |example|
      saved_connected_mode = ENV["CONNECTED_PAYROLL_MODE"]
      ENV["CONNECTED_PAYROLL_MODE"] = "paused"
      travel_to(boundary_time) { example.run }
    ensure
      saved_connected_mode.nil? ? ENV.delete("CONNECTED_PAYROLL_MODE") : ENV["CONNECTED_PAYROLL_MODE"] = saved_connected_mode
    end

    it "Finding 6: refuses rehearsal in production, when outbound email/Resend/connected payroll is enabled, or with non-test queue adapter" do
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("production"))
      expect { build_preflight(demo_company).rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /production/)
      allow(Rails).to receive(:env).and_call_original

      expect { build_preflight(demo_company, env: safe_env.merge("PORTAL_EMAIL_NOTIFICATIONS_ENABLED" => "true")).rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /PORTAL_EMAIL_NOTIFICATIONS_ENABLED/)

      expect { build_preflight(demo_company, env: safe_env.merge("RESEND_API_KEY" => "re_live_123")).rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /RESEND_API_KEY/)

      expect { build_preflight(demo_company, env: { "CONNECTED_PAYROLL_MODE" => "enabled" }).rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /CONNECTED_PAYROLL_MODE/)

      duck_typed_adapter = Struct.new(:enqueued_jobs).new([])
      allow(ActiveJob::Base).to receive(:queue_adapter).and_return(duck_typed_adapter)
      expect { build_preflight(demo_company).rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /TestAdapter/)

      performing_adapter = ActiveJob::QueueAdapters::TestAdapter.new
      performing_adapter.perform_enqueued_jobs = true
      allow(ActiveJob::Base).to receive(:queue_adapter).and_return(performing_adapter)
      expect { build_preflight(demo_company).rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /perform_enqueued_jobs/)

      performing_at_adapter = ActiveJob::QueueAdapters::TestAdapter.new
      performing_at_adapter.perform_enqueued_at_jobs = true
      allow(ActiveJob::Base).to receive(:queue_adapter).and_return(performing_at_adapter)
      expect { build_preflight(demo_company).rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /perform_enqueued_at_jobs/)
    end

    it "Finding 2: exercises genuine Timekeeping::PhoneClock and Timekeeping::Kiosk on an eligible demo company and rolls back cleanly" do
      configure_company!(demo_company, target_admin: demo_admin, target_employee: demo_employee, target_worker: demo_worker)
      stub_p316_fence!(demo_company, state: "native_active", activation_generation: 2)

      result = build_preflight(demo_company).rehearse_boundary!
      packet = result.evidence_packet
      scenarios = packet["rehearsal_proof"]["scenarios"]

      expect(scenarios["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => true,
        "status" => "passed",
        "work_date" => "2027-01-01"
      )
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]["phone"]).to include(
        "passed" => true,
        "status_code" => 201,
        "capture_channel" => "phone",
        "duplicate_replayed" => true,
        "conflicting_payload_status" => 409
      )
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]["kiosk"]).to include(
        "passed" => true,
        "status_code" => 201,
        "capture_channel" => "kiosk",
        "duplicate_replayed" => true,
        "conflicting_payload_status" => 409
      )
      expect(scenarios["retired_external_path_refusal"]).to include(
        "passed" => true,
        "status" => "passed",
        "new_period_write_refused" => true,
        "new_period_write_status" => 409,
        "spanning_write_refused" => true,
        "legacy_period_allowed" => true
      )
      expect(scenarios["duplicate_and_stale_request_fencing"]).to include(
        "passed" => true,
        "status" => "passed",
        "activation_generation" => 2,
        "duplicate_replay_replayed" => true,
        "conflicting_payload_status" => 409,
        "stale_generation_status" => 409,
        "stale_generation_code" => "stale_fence_generation"
      )
      # Demo company cannot have an AIRE source, so legacy receiver honestly reports blocked_no_active_aire_source.
      expect(scenarios["delayed_external_event_recovery"]["legacy_period_delayed_event"]).to include(
        "passed" => false,
        "status" => "blocked_no_active_aire_source",
        "receiver_exercised" => false
      )
      expect(scenarios["zero_persisted_side_effects"]).to include(
        "passed" => true,
        "table_diff_count" => 0,
        "outbound_mail_delta" => 0,
        "enqueued_job_delta" => 0,
        "transaction_depth_restored" => true
      )
      expect(packet["rehearsal_proof"]["clock_mode"]).to eq("live_wall_clock")
      expect(packet["rehearsal_proof"]).not_to have_key("simulated_clock_at_utc")
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)

      TenantScope.with_company(demo_company.id) do
        expect(TimekeepingShift.where(company_id: demo_company.id).count).to eq(0)
        expect(TimekeepingPunch.where(company_id: demo_company.id).count).to eq(0)
        expect(TimekeepingClockAction.where(company_id: demo_company.id).count).to eq(0)
        expect(TimekeepingKioskSession.where(company_id: demo_company.id).count).to eq(0)
      end
    end

    it "Finding 2 & 3: on a live company with real AIRE source on main (without p3.16), exercises real AirePayrollEvents::Receiver, refuses a Phone clock that was never turned on, and marks p3.16 fence scenarios blocked_pending_p3_16_fence" do
      # Phone clock is generally available, so a live company is eligible for it but stays off until an admin turns it on.
      configure_company!(live_company, target_admin: live_admin, target_employee: live_employee, target_worker: live_worker,
        turn_on_switch: false)
      TenantScope.with_company(live_company.id) do
        create(:time_tracking_source, company: live_company, source_type: "aire_services",
          shared_secret: "p403-live-secret", cutoff_enforcement_starts_on: Date.new(2026, 12, 1), active: true)
      end

      result = build_preflight(live_company).rehearse_boundary!
      packet = result.evidence_packet
      scenarios = packet["rehearsal_proof"]["scenarios"]

      expect(result.accepted?).to be(false)
      expect(packet["live_activation_ready"]).to be(false)
      expect(packet["rehearsal_proof"]["fence_mode"]).to eq("blocked_pending_p3_16_fence")

      # A live company can't be exercised through Phone clock/Kiosk until its switch is really on.
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => false,
        "status" => "failed",
        "code" => "phone_clock_switch_off"
      )

      # Missing p3.16 fence reports blocked_pending_p3_16_fence rather than faking passes.
      expect(scenarios["retired_external_path_refusal"]).to include(
        "passed" => false,
        "status" => "blocked_pending_p3_16_fence"
      )
      expect(scenarios["duplicate_and_stale_request_fencing"]).to include(
        "passed" => false,
        "status" => "blocked_pending_p3_16_fence"
      )
      expect(scenarios["delayed_external_event_recovery"]["native_period_delayed_event"]).to include(
        "passed" => false,
        "status" => "blocked_pending_p3_16_fence"
      )

      # Real AirePayrollEvents::Receiver ran end-to-end inside the savepoint!
      expect(scenarios["delayed_external_event_recovery"]["legacy_period_delayed_event"]).to include(
        "passed" => true,
        "status" => "passed",
        "receiver_exercised" => true,
        "first_delivery_created" => true,
        "duplicate_delivery_replayed_idempotently" => true,
        "conflicting_replay_status" => 409
      )
      expect(scenarios["zero_persisted_side_effects"]).to include(
        "passed" => true,
        "table_diff_count" => 0,
        "outbound_mail_delta" => 0,
        "enqueued_job_delta" => 0
      )

      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)

      serialized = JSON.generate(packet)
      expect(serialized).not_to include("Maria", "Santos", "maria.santos.secret", "p403-live-secret", live_company.name)
    end

    it "treats a live company's pre-GA Phone clock row as off, cleanly, instead of exercising the real services" do
      configure_company!(live_company, target_admin: live_admin, target_employee: live_employee, target_worker: live_worker)
      expect(ModuleSwitch.on?(live_company, Timekeeping::PhoneClock::SWITCH_KEY)).to be(false)

      result = build_preflight(live_company).rehearse_boundary!
      boundary = result.evidence_packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]
      expect(boundary).to include("passed" => false, "status" => "failed", "code" => "phone_clock_switch_off")
    end
  end

  describe "Simulated boundary clock for isolated pre-cutover rehearsal" do
    let(:december_clock) { PayrollBusinessClock.zone.local(2026, 12, 27, 11, 0, 0) }
    let(:simulated_boundary_iso) { "2027-01-01T00:05:00+10:00" }
    let(:simulated_boundary_utc) { "2026-12-31T14:05:00Z" }

    around do |example|
      saved_connected_mode = ENV["CONNECTED_PAYROLL_MODE"]
      ENV["CONNECTED_PAYROLL_MODE"] = "paused"
      travel_to(december_clock) { example.run }
    ensure
      saved_connected_mode.nil? ? ENV.delete("CONNECTED_PAYROLL_MODE") : ENV["CONNECTED_PAYROLL_MODE"] = saved_connected_mode
    end

    def configure_live_company_for_full_rehearsal!(payroll_pin: true)
      fixtures = configure_company!(
        live_company,
        payroll_pin: payroll_pin,
        target_admin: live_admin,
        target_employee: live_employee,
        target_worker: live_worker,
        turn_on_switch: false
      )
      TenantScope.with_company(live_company.id) do
        source = create(
          :time_tracking_source,
          company: live_company,
          source_type: "aire_services",
          shared_secret: "p403-sim-clock-secret",
          cutoff_enforcement_starts_on: Date.new(2026, 12, 1),
          active: true
        )
        go_live_checks = ModuleSwitch::PHONE_CLOCK_GO_LIVE_CHECK_KEYS.map do |check_key|
          { "key" => check_key, "result" => "ok" }
        end
        phone_switch = CompanyModuleSwitch.create!(
          company: live_company,
          key: Timekeeping::PhoneClock::SWITCH_KEY,
          turned_on_by: live_admin,
          turned_on_at: december_clock - 1.day,
          checks: go_live_checks
        )
        device = TimekeepingKioskDevice.create!(
          company: live_company,
          site: fixtures[:site],
          module_switch: phone_switch,
          name: "AIRE Front Desk Tablet",
          status: "paired",
          device_token_digest: Digest::SHA256.hexdigest("p403-live-device-token-#{SecureRandom.hex(8)}"),
          paired_at: december_clock - 1.day,
          expires_at: PayrollBusinessClock.zone.local(2027, 3, 1, 9, 0, 0),
          created_by_user: live_admin
        )
        fixtures.merge(phone_switch: phone_switch, device: device, source: source)
      end
    end

    it "still fails with boundary_date_not_yet_reached in December when rehearsal_clock_at is omitted" do
      configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      result = build_preflight(live_company, now: december_clock).rehearse_boundary!
      packet = result.evidence_packet

      expect(result.rehearsal_passed?).to be(false)
      expect(result.accepted?).to be(false)
      expect(packet["live_activation_ready"]).to be(false)
      expect(packet["recorded_at_utc"]).to eq(december_clock.utc.iso8601)
      expect(packet["rehearsal_proof"]["clock_mode"]).to eq("live_wall_clock")
      expect(packet["rehearsal_proof"]).not_to have_key("simulated_clock_at_utc")
      expect(packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => false,
        "status" => "failed",
        "code" => "boundary_date_not_yet_reached"
      )
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)
    end

    it "passes all scenarios in December with rehearsal_clock_at, restores Time.current, leaves zero side effects, and seals an honest evidence packet" do
      configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      preflight = build_preflight(
        live_company,
        now: december_clock,
        rehearsal_clock_at: simulated_boundary_iso
      )

      # evaluate must remain strictly real-clock read-only and never alter Time.current
      eval_result = preflight.evaluate
      expect(eval_result.ready?).to be(true)
      expect(eval_result.recorded_at_utc).to eq(december_clock.utc.iso8601)
      expect(Time.current).to eq(december_clock)

      result = preflight.rehearse_boundary!
      packet = result.evidence_packet
      scenarios = packet["rehearsal_proof"]["scenarios"]

      # Clock is unconditionally restored to December wall clock after rehearsal
      expect(Time.current).to eq(december_clock)
      expect(Date.today).to eq(december_clock.to_date)

      expect(result.rehearsal_passed?).to be(true)
      expect(result.accepted?).to be(true)
      expect(packet["live_activation_ready"]).to be(true)
      expect(packet["recorded_at_utc"]).to eq("2026-12-27T01:00:00Z")
      expect(packet["rehearsal_proof"]["clock_mode"]).to eq("simulated_boundary_clock")
      expect(packet["rehearsal_proof"]["simulated_clock_at_utc"]).to eq(simulated_boundary_utc)

      expect(scenarios["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => true,
        "status" => "passed",
        "code" => "ok",
        "work_date" => "2027-01-01"
      )
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]["phone"]).to include(
        "passed" => true,
        "status_code" => 201,
        "work_date" => "2027-01-01",
        "duplicate_replayed" => true,
        "conflicting_payload_status" => 409
      )
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]["kiosk"]).to include(
        "passed" => true,
        "status_code" => 201,
        "work_date" => "2027-01-01",
        "duplicate_replayed" => true,
        "conflicting_payload_status" => 409
      )
      expect(scenarios["retired_external_path_refusal"]).to include("passed" => true, "status" => "passed")
      expect(scenarios["delayed_external_event_recovery"]).to include("passed" => true, "status" => "passed")
      expect(scenarios["duplicate_and_stale_request_fencing"]).to include("passed" => true, "status" => "passed")
      expect(scenarios["pending_obligations_invariant"]).to include("passed" => true, "status" => "passed")
      expect(scenarios["zero_persisted_side_effects"]).to include(
        "passed" => true,
        "table_diff_count" => 0,
        "outbound_mail_delta" => 0,
        "enqueued_job_delta" => 0,
        "transaction_depth_restored" => true
      )

      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)

      TenantScope.with_company(live_company.id) do
        expect(TimekeepingShift.where(company_id: live_company.id).count).to eq(0)
        expect(TimekeepingPunch.where(company_id: live_company.id).count).to eq(0)
        expect(TimekeepingClockAction.where(company_id: live_company.id).count).to eq(0)
        expect(TimekeepingKioskSession.where(company_id: live_company.id).count).to eq(0)
        expect(AirePayrollEvent.joins(:time_tracking_source).where(time_tracking_sources: { company_id: live_company.id }).count).to eq(0)
      end
    end

    it "restores clean state and leaves zero persisted rows when an exception is raised inside the savepoint" do
      configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      allow_any_instance_of(Timekeeping::PhoneClock).to receive(:clock_in!)
        .and_raise(RuntimeError, "simulated failure inside savepoint")

      preflight = build_preflight(
        live_company,
        now: december_clock,
        rehearsal_clock_at: simulated_boundary_iso
      )

      expect { preflight.rehearse_boundary! }.to raise_error(RuntimeError, /simulated failure inside savepoint/)
      expect(Time.current).to eq(december_clock)
      expect(Date.today).to eq(december_clock.to_date)

      TenantScope.with_company(live_company.id) do
        expect(TimekeepingShift.where(company_id: live_company.id).count).to eq(0)
        expect(TimekeepingPunch.where(company_id: live_company.id).count).to eq(0)
      end
    end

    it "normalizes sub-second rehearsal_clock_at to exact whole-second UTC so evaluation and simulated_clock_at_utc match identically" do
      fixtures = configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      # Device expires at 2026-12-31T14:05:00.500Z: strictly AFTER normalized whole-second
      # 2026-12-31T14:05:00Z (though earlier than raw .750). Both evaluation and sealed
      # simulated_clock_at_utc must agree on exact whole-second 2026-12-31T14:05:00Z.
      TenantScope.with_company(live_company.id) do
        fixtures[:device].update_columns(expires_at: Time.utc(2026, 12, 31, 14, 5, 0, 500_000))
      end

      preflight = build_preflight(
        live_company,
        now: december_clock,
        rehearsal_clock_at: "2027-01-01T00:05:00.750+10:00"
      )
      expect(preflight.rehearsal_clock_at).to eq(Time.utc(2026, 12, 31, 14, 5, 0))
      expect(preflight.rehearsal_clock_at.subsec).to eq(0)

      result = preflight.rehearse_boundary!
      expect(result.accepted?).to be(true)
      expect(result.evidence_packet["rehearsal_proof"]["simulated_clock_at_utc"]).to eq("2026-12-31T14:05:00Z")
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(result.evidence_packet)).to be(true)
    end

    it "fails honestly with no_usable_paired_kiosk_devices when a kiosk device expires on 2026-12-30 before the simulated 2027-01-01 boundary" do
      fixtures = configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      TenantScope.with_company(live_company.id) do
        fixtures[:device].update_columns(expires_at: PayrollBusinessClock.zone.local(2026, 12, 30, 12, 0, 0))
      end

      result = build_preflight(
        live_company,
        now: december_clock,
        rehearsal_clock_at: simulated_boundary_iso
      ).rehearse_boundary!

      # Real-clock evaluate on Dec 27 still sees the device as currently active...
      expect(result.preflight.ready?).to be(true)
      # ...but simulated 2027-01-01 rehearsal catches the expiry honestly!
      expect(result.rehearsal_passed?).to be(false)
      expect(result.accepted?).to be(false)
      expect(result.evidence_packet["live_activation_ready"]).to be(false)
      expect(result.evidence_packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => false,
        "status" => "failed",
        "code" => "no_usable_paired_kiosk_devices"
      )
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(result.evidence_packet)).to be(true)
      expect(Time.current).to eq(december_clock)
    end

    it "evaluates kiosk worker credential lock state against the simulated rehearsal clock inside the savepoint" do
      configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      TenantScope.with_company(live_company.id) do
        TimekeepingKioskWorkerCredential.where(company_id: live_company.id).update_all(
          locked_until: PayrollBusinessClock.zone.local(2027, 1, 2, 9, 0, 0)
        )
      end

      result = build_preflight(
        live_company,
        now: december_clock,
        rehearsal_clock_at: simulated_boundary_iso
      ).rehearse_boundary!

      expect(result.rehearsal_passed?).to be(false)
      expect(result.evidence_packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => false,
        "status" => "failed",
        "code" => "no_active_kiosk_workers_for_device_site"
      )
      expect(Time.current).to eq(december_clock)
    end

    # AIRE's workers sign in on day one with the PIN they already have, and get
    # a Payroll PIN the first time they use it. Nobody has one before then.
    describe "workers who still have only their old time clock PIN" do
      let(:lookup_key) { SecureRandom.hex(64) }

      around do |example|
        saved = ENV[Timekeeping::KioskLegacyPins::ENV_NAME]
        ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = lookup_key
        example.run
      ensure
        saved.nil? ? ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME) : ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = saved
      end

      before do
        source = configure_live_company_for_full_rehearsal!(payroll_pin: false).fetch(:source)
        stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)
        TenantScope.with_company(live_company.id) do
          TimeTrackingEmployeeMapping.create!(company: live_company, time_tracking_source: source, employee: live_employee, source_user_id: "old-1")
        end
      end

      def waiting_pin!(expires_at: PayrollBusinessClock.zone.local(2027, 2, 1))
        TenantScope.with_company(live_company.id) do
          TimekeepingKioskLegacyPin.create!(company_id: live_company.id, employee: live_employee, source: "aire_services",
            source_user_id: "old-1", pin_digest: BCrypt::Password.create("2468", cost: BCrypt::Engine::MIN_COST),
            lookup_hash: OpenSSL::HMAC.hexdigest("SHA256", lookup_key, "2468"), expires_at: expires_at, imported_by_user: live_admin)
        end
      end

      def clock_check
        build_preflight(live_company, now: december_clock).evaluate.to_h.fetch("readiness_checks").values
          .find { |row| row.is_a?(Hash) && row.key?("waiting_legacy_pin_worker_count") }
      end

      it "counts them as ready, apart from workers with a Payroll PIN, and the rehearsal still clocks in on the tablet" do
        expect(clock_check).to include("passed" => false, "active_kiosk_worker_count" => 0, "waiting_legacy_pin_worker_count" => 0,
          "blockers" => include("no_active_kiosk_workers"))

        waiting_pin!
        expect(clock_check).to include("passed" => true, "active_kiosk_worker_count" => 0, "waiting_legacy_pin_worker_count" => 1)

        result = build_preflight(live_company, now: december_clock, rehearsal_clock_at: simulated_boundary_iso).rehearse_boundary!
        scenario = result.evidence_packet.dig("rehearsal_proof", "scenarios", "phone_and_kiosk_boundary_acceptance")
        expect(scenario.fetch("kiosk")).to include("passed" => true, "status_code" => 201)
        expect(result.accepted?).to be(true)
        expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(result.evidence_packet)).to be(true)
        # The rehearsal leaves the waiting PIN as it was and saves no credential.
        TenantScope.with_company(live_company.id) do
          expect(TimekeepingKioskLegacyPin.where(company_id: live_company.id).count).to eq(1)
          expect(TimekeepingKioskWorkerCredential.where(company_id: live_company.id)).to be_empty
        end
      end

      it "never rehearses as a worker whose Payroll sign-in is locked" do
        waiting_pin!
        TenantScope.with_company(live_company.id) do
          subject = TimekeepingClockSubject.find_by!(company_id: live_company.id, subject_kind: "employee", employee_id: live_employee.id)
          TimekeepingKioskWorkerCredential.create!(company: live_company, employee: live_employee, clock_subject: subject, worker_code: "LOCKED1",
            pin_verifier: Timekeeping::KioskPinVerifier.hash_pin("24682468"), status: "active", configured_by_user: live_admin,
            configured_at: december_clock, locked_until: PayrollBusinessClock.zone.local(2027, 1, 2, 9))
        end

        result = build_preflight(live_company, now: december_clock, rehearsal_clock_at: simulated_boundary_iso).rehearse_boundary!
        expect(result.evidence_packet.dig("rehearsal_proof", "scenarios", "phone_and_kiosk_boundary_acceptance"))
          .to include("passed" => false, "code" => "no_active_kiosk_workers_for_device_site")
      end

      {
        "the lookup key isn't set" => ->(_row) { ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME) },
        "the PIN runs out before the first Payroll day" => ->(row) { row.update_columns(expires_at: PayrollBusinessClock.zone.local(2026, 12, 31, 23)) },
        "the worker is no longer active" => ->(row) { row.employee.update_columns(status: "inactive") },
        "the worker leaves before the first Payroll day" => ->(row) { row.employee.update_columns(termination_date: Date.new(2026, 12, 30)) },
        "a Payroll worker already has the same PIN" => lambda { |row|
          AuditLog.create!(company_id: row.company_id, action: Timekeeping::KioskLegacyPins::CONFLICT_ACTION, actor_type: "system_job",
            actor_name: "Time clock", metadata: { "legacy_pin_id" => row.id })
        },
        "the tablet asks for a worker code, which an old PIN doesn't have" => lambda { |row|
          TimekeepingKioskSetting.find_or_initialize_by(company_id: row.company_id).update!(identification_mode: "worker_code_and_pin")
        },
        "the old login was matched to someone else" => ->(row) { TimeTrackingEmployeeMapping.where(company_id: row.company_id).delete_all }
      }.each do |reason, change|
        it "still refuses when #{reason}" do
          row = waiting_pin!
          TenantScope.with_company(live_company.id) { instance_exec(row, &change) }

          expect(clock_check).to include("passed" => false, "waiting_legacy_pin_worker_count" => 0,
            "blockers" => include("no_active_kiosk_workers"))
        end
      end
    end

    it "fails honestly with employee_portal_disabled when the boundary-date operating profile disables the employee portal while real-time evaluate stays ready" do
      configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      TenantScope.with_company(live_company.id) do
        december_profile = live_company.client_operating_profiles.find_by!(version: 1)
        december_profile.update!(ends_on: Date.new(2026, 12, 31))
        live_company.client_operating_profiles.create!(
          effective_on: Date.new(2027, 1, 1),
          version: 2,
          offering: "payroll_service",
          hours_source: "manual",
          employee_portal_enabled: false
        )
      end

      preflight = build_preflight(
        live_company,
        now: december_clock,
        rehearsal_clock_at: simulated_boundary_iso
      )

      # Real-time evaluate on Dec 27 still sees the enabled December profile
      expect(preflight.evaluate.ready?).to be(true)

      # PhoneClock authorization also evaluates the simulated boundary date honestly
      TenantScope.with_company(live_company.id) do
        link = EmployeeAccountLink.find_by!(company_id: live_company.id, employee_id: live_employee.id)
        expect(
          Timekeeping::PhoneClock.can_clock?(
            link: link,
            user: live_worker,
            company: live_company,
            employee: live_employee,
            check_switch: false,
            retire_windows: false,
            now: december_clock
          )
        ).to be(true)
        expect(
          Timekeeping::PhoneClock.can_clock?(
            link: link,
            user: live_worker,
            company: live_company,
            employee: live_employee,
            check_switch: false,
            retire_windows: false,
            now: preflight.rehearsal_clock_at
          )
        ).to be(false)
      end

      # Rehearsal at 2027-01-01 catches the disabled January operating profile honestly
      result = preflight.rehearse_boundary!
      expect(result.preflight.ready?).to be(true)
      expect(result.rehearsal_passed?).to be(false)
      expect(result.accepted?).to be(false)
      expect(result.evidence_packet["live_activation_ready"]).to be(false)
      expect(result.evidence_packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => false,
        "status" => "failed",
        "code" => "employee_portal_disabled"
      )
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(result.evidence_packet)).to be(true)
    end

    it "skips a lowest-ID worker terminated between native_effective_on and rehearsal_clock_at in favor of another eligible worker at the same site" do
      fixtures = configure_live_company_for_full_rehearsal!
      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3)

      second_employee = nil
      TenantScope.with_company(live_company.id) do
        # Lowest-ID worker terminates on 2027-01-02 (after native_effective_on 2027-01-01,
        # but before simulated rehearsal_clock_at 2027-01-03).
        live_employee.update!(termination_date: Date.new(2027, 1, 2))

        second_employee = create(
          :employee,
          company: live_company,
          first_name: "Elena",
          last_name: "Reyes",
          email: "elena.reyes.secret@example.test",
          hire_date: Date.new(2025, 1, 1),
          status: "active"
        )
        second_worker = create(
          :user,
          role: :portal_employee,
          organization: organization,
          company: live_company,
          email: "elena.portal.secret@example.test"
        )
        EmployeeAccountLink.create!(
          company: live_company,
          employee: second_employee,
          user: second_worker,
          status: "active",
          activated_at: december_clock - 1.day
        )
        second_subject = TimekeepingClockSubject.create!(
          company: live_company,
          subject_kind: "employee",
          employee: second_employee
        )
        TimekeepingKioskWorkerCredential.create!(
          company: live_company,
          clock_subject: second_subject,
          employee: second_employee,
          status: "active",
          worker_code: "1002",
          pin_verifier: "v1$#{Digest::SHA256.hexdigest("pin-verifier-#{SecureRandom.hex(8)}")}",
          configured_at: december_clock - 1.day,
          configured_by_user: live_admin
        )
        second_assignment = TimekeepingWorkerAssignment.create!(
          company: live_company,
          clock_subject: second_subject,
          employee: second_employee,
          status: "active",
          version: 1,
          assigned_at: december_clock - 1.day,
          assigned_by_user: live_admin
        )
        TimekeepingWorkerAssignmentSite.create!(
          company: live_company,
          worker_assignment: second_assignment,
          site: fixtures[:site]
        )
      end

      result = build_preflight(
        live_company,
        now: december_clock,
        rehearsal_clock_at: "2027-01-03T09:00:00+10:00"
      ).rehearse_boundary!

      expect(result.accepted?).to be(true)
      boundary = result.evidence_packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]
      expect(boundary).to include("passed" => true, "status" => "passed", "work_date" => "2027-01-03")
      expect(boundary["phone"]["employee_id"]).to eq(second_employee.id)
      expect(boundary["kiosk"]["employee_id"]).to eq(second_employee.id)
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(result.evidence_packet)).to be(true)
    end

    it "raises InvalidInputError on malformed, naive, non-ISO, out-of-range, or pre-boundary rehearsal_clock_at values" do
      [
        "not-a-timestamp",
        "",
        "   ",
        "2027-01-01",
        "2027-01-01T00:05:00",
        "2027-02-30T00:00:00Z",
        "2027-01-01T00:05:00+10:90",
        "2027-01-01T00:05:00+24:00",
        "2027-01-01T00:05:00-24:00",
        "2027-01-01T25:00:00Z",
        "2027-01-01T24:00:00Z",
        "2027-01-01T12:60:00Z",
        "2027-01-01T12:00:60Z",
        12345,
        Date.new(2027, 1, 1)
      ].each do |bad_value|
        expect { build_preflight(demo_company, now: december_clock, rehearsal_clock_at: bad_value) }
          .to raise_error(described_class::InvalidInputError) do |error|
            expect(error.code).to eq("rehearsal_clock_at_invalid")
          end
      end

      # 2026-12-31T23:59:59+10:00 and 2026-12-31T13:59:59Z are both 2026-12-31 in Pacific/Guam (< 2027-01-01)
      [ "2026-12-31T23:59:59+10:00", "2026-12-31T13:59:59Z" ].each do |early_value|
        expect { build_preflight(demo_company, now: december_clock, rehearsal_clock_at: early_value) }
          .to raise_error(described_class::InvalidInputError) do |error|
            expect(error.code).to eq("rehearsal_clock_at_before_effective_date")
          end
      end

      # 2026-12-31T14:00:00Z is exactly 2027-01-01T00:00:00+10:00 in Pacific/Guam -> valid!
      valid_midnight = build_preflight(demo_company, now: december_clock, rehearsal_clock_at: "2026-12-31T14:00:00Z")
      expect(valid_midnight.rehearsal_clock_at.utc.iso8601).to eq("2026-12-31T14:00:00Z")
    end

    it "still refuses rehearse_boundary! with rehearsal_clock_at in non-isolated production without altering Time.current" do
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("production"))

      preflight = build_preflight(
        demo_company,
        now: december_clock,
        rehearsal_clock_at: simulated_boundary_iso
      )

      expect { preflight.rehearse_boundary! }
        .to raise_error(described_class::UnsafeEnvironmentError, /production/)
      expect(Time.current).to eq(december_clock)
    ensure
      allow(Rails).to receive(:env).and_call_original
    end
  end

  describe "Thread safety and zero core-clock monkey-patching" do
    around do |example|
      saved_connected_mode = ENV["CONNECTED_PAYROLL_MODE"]
      ENV["CONNECTED_PAYROLL_MODE"] = "paused"
      example.run
    ensure
      saved_connected_mode.nil? ? ENV.delete("CONNECTED_PAYROLL_MODE") : ENV["CONNECTED_PAYROLL_MODE"] = saved_connected_mode
    end

    it "keeps concurrent threads on real wall-clock time and leaves Time/Date/DateTime singleton_methods unchanged on success and exception" do
      real_now = Time.current
      real_guam_date = PayrollBusinessClock.date_for(real_now)
      future_effective_on = [ real_guam_date + 15.days, Date.new(2027, 2, 1) ].max
      future_clock = PayrollBusinessClock.zone.local(future_effective_on.year, future_effective_on.month, future_effective_on.day, 0, 5, 0)

      fixtures = configure_company!(
        live_company,
        target_admin: live_admin,
        target_employee: live_employee,
        target_worker: live_worker,
        turn_on_switch: false
      )
      TenantScope.with_company(live_company.id) do
        create(
          :time_tracking_source,
          company: live_company,
          source_type: "aire_services",
          shared_secret: "p403-thread-safety-secret",
          cutoff_enforcement_starts_on: real_guam_date.beginning_of_month,
          active: true
        )
        go_live_checks = ModuleSwitch::PHONE_CLOCK_GO_LIVE_CHECK_KEYS.map do |check_key|
          { "key" => check_key, "result" => "ok" }
        end
        phone_switch = CompanyModuleSwitch.create!(
          company: live_company,
          key: Timekeeping::PhoneClock::SWITCH_KEY,
          turned_on_by: live_admin,
          turned_on_at: real_now - 1.day,
          checks: go_live_checks
        )
        TimekeepingKioskDevice.create!(
          company: live_company,
          site: fixtures[:site],
          module_switch: phone_switch,
          name: "Thread Safety Tablet",
          status: "paired",
          device_token_digest: Digest::SHA256.hexdigest("p403-thread-dev-#{SecureRandom.hex(8)}"),
          paired_at: real_now - 1.day,
          expires_at: future_clock + 30.days,
          created_by_user: live_admin
        )
      end

      stub_p316_fence!(live_company, state: "native_active", activation_generation: 3, fence_effective_on: future_effective_on)
      shadow_report, shadow_sha = build_p318_shadow_report(
        live_company,
        start_date: (future_effective_on - 15.days).iso8601,
        end_date: (future_effective_on - 1.day).iso8601
      )

      before_time_methods = Time.singleton_methods(false).sort
      before_date_methods = Date.singleton_methods(false).sort
      before_datetime_methods = DateTime.singleton_methods(false).sort

      entered_rehearsal = Queue.new
      sampled_by_thread = Queue.new
      concurrent_samples = nil
      sampled_once = false

      allow_any_instance_of(Timekeeping::PhoneClock).to receive(:clock_in!).and_wrap_original do |orig, **kwargs|
        unless sampled_once
          sampled_once = true
          entered_rehearsal.push(true)
          sampled_by_thread.pop
        end
        orig.call(**kwargs)
      end

      sampler = Thread.new do
        entered_rehearsal.pop
        concurrent_samples = {
          time_now: Time.now,
          time_new: Time.new,
          time_current: Time.current,
          date_today: Date.today,
          datetime_now: DateTime.now
        }
        sampled_by_thread.push(true)
      end

      preflight = build_preflight(
        live_company,
        native_effective_on: future_effective_on,
        shadow_report: shadow_report,
        shadow_report_sha256: shadow_sha,
        now: real_now,
        rehearsal_clock_at: future_clock.iso8601
      )
      result = preflight.rehearse_boundary!
      sampler.join

      expect(result.accepted?).to be(true)
      expect(result.evidence_packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]["work_date"]).to eq(future_effective_on.iso8601)

      # Concurrent thread ALWAYS observed real wall-clock time (never the simulated +15-day future date)
      expect(PayrollBusinessClock.date_for(concurrent_samples[:time_now])).to eq(real_guam_date)
      expect(PayrollBusinessClock.date_for(concurrent_samples[:time_new])).to eq(real_guam_date)
      expect(PayrollBusinessClock.date_for(concurrent_samples[:time_current])).to eq(real_guam_date)
      expect(concurrent_samples[:date_today]).to eq(Date.today)
      expect(concurrent_samples[:datetime_now].to_date).to eq(Date.today)
      expect(PayrollBusinessClock.date_for(concurrent_samples[:time_current])).not_to eq(future_effective_on)

      expect(Time.singleton_methods(false).sort).to eq(before_time_methods)
      expect(Date.singleton_methods(false).sort).to eq(before_date_methods)
      expect(DateTime.singleton_methods(false).sort).to eq(before_datetime_methods)

      # Exception path also leaves Time/Date/DateTime singleton_methods unchanged
      allow_any_instance_of(Timekeeping::PhoneClock).to receive(:clock_in!)
        .and_raise(RuntimeError, "simulated error")

      expect { preflight.rehearse_boundary! }.to raise_error(RuntimeError, /simulated error/)
      expect(Time.singleton_methods(false).sort).to eq(before_time_methods)
      expect(Date.singleton_methods(false).sort).to eq(before_date_methods)
      expect(DateTime.singleton_methods(false).sort).to eq(before_datetime_methods)
    end
  end

  describe "rake tasks with required SHADOW_REPORT_PATH" do
    before(:all) do
      require "rake"
      Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping_cutover:preflight_activation")
    end

    let!(:fixtures) do
      configure_company!(demo_company, target_admin: demo_admin, target_employee: demo_employee, target_worker: demo_worker)
    end

    def invoke_task(name, env_vars)
      task = Rake::Task[name]
      task.reenable
      saved = env_vars.keys.to_h { |k| [ k, ENV[k] ] }
      stdout = StringIO.new
      stderr = StringIO.new
      exit_status = 0

      env_vars.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
      original_stdout = $stdout
      original_stderr = $stderr
      $stdout = stdout
      $stderr = stderr
      begin
        task.invoke
      rescue SystemExit => e
        exit_status = e.status
      ensure
        $stdout = original_stdout
        $stderr = original_stderr
        saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
      end

      [ exit_status, stdout.string, stderr.string ]
    end

    it "fails closed without SHADOW_REPORT_PATH and runs cleanly with a verified p3.18 report file" do
      report, sha = build_p318_shadow_report(demo_company)
      missing_status, _out, missing_err = invoke_task("timekeeping_cutover:preflight_activation", {
        "COMPANY_ID" => demo_company.id.to_s,
        "NATIVE_EFFECTIVE_ON" => effective_on.iso8601,
        "PAYROLL_SHA" => payroll_sha,
        "EXTERNAL_SHA" => external_sha,
        "SHADOW_SHA256" => sha,
        "SHADOW_REPORT_PATH" => nil
      })
      expect(missing_status).not_to eq(0)
      expect(missing_err).to include("SHADOW_REPORT_PATH")

      Tempfile.create([ "p318_report", ".json" ]) do |file|
        file.write(JSON.generate(report))
        file.flush

        stub_p316_fence!(demo_company, state: "native_active", activation_generation: 2)
        env_vars = {
          "COMPANY_ID" => demo_company.id.to_s,
          "NATIVE_EFFECTIVE_ON" => effective_on.iso8601,
          "PAYROLL_SHA" => payroll_sha,
          "EXTERNAL_SHA" => external_sha,
          "SHADOW_SHA256" => sha,
          "SHADOW_REPORT_PATH" => file.path,
          "CONNECTED_PAYROLL_MODE" => "paused"
        }

        status, stdout, stderr = invoke_task("timekeeping_cutover:preflight_activation", env_vars)
        expect(status).to eq(0)
        expect(stderr).to include("[timekeeping_cutover] database_target=")
        expect(JSON.parse(stdout)["ready"]).to be(true)
        expect(stdout).not_to include("Juan", "Cruz", demo_company.name)

        # REHEARSAL_CLOCK_AT is explicitly refused on preflight_activation
        refused_status, refused_stdout, refused_stderr = invoke_task(
          "timekeeping_cutover:preflight_activation",
          env_vars.merge("REHEARSAL_CLOCK_AT" => "2027-01-01T00:05:00+10:00")
        )
        expect(refused_status).not_to eq(0)
        expect(refused_stdout).to eq("")
        expect(refused_stderr).to include("REHEARSAL_CLOCK_AT")
        expect(refused_stderr).to include("preflight_activation")
      end
    end

    it "accepts REHEARSAL_CLOCK_AT on timekeeping_cutover:rehearse_boundary and rejects invalid timestamps cleanly" do
      december_clock = PayrollBusinessClock.zone.local(2026, 12, 27, 11, 0, 0)
      report, sha = build_p318_shadow_report(demo_company)

      Tempfile.create([ "p318_report", ".json" ]) do |file|
        file.write(JSON.generate(report))
        file.flush

        stub_p316_fence!(demo_company, state: "native_active", activation_generation: 2)
        env_vars = {
          "COMPANY_ID" => demo_company.id.to_s,
          "NATIVE_EFFECTIVE_ON" => effective_on.iso8601,
          "PAYROLL_SHA" => payroll_sha,
          "EXTERNAL_SHA" => external_sha,
          "SHADOW_SHA256" => sha,
          "SHADOW_REPORT_PATH" => file.path,
          "CONNECTED_PAYROLL_MODE" => "paused",
          "REHEARSAL_CLOCK_AT" => "2027-01-01T00:05:00+10:00"
        }

        travel_to(december_clock) do
          # Demo company has no AIRE source so live_activation_ready is false (non-zero exit),
          # while phone_and_kiosk_boundary_acceptance passes under simulated clock and packet verifies!
          _status, stdout, stderr = invoke_task("timekeeping_cutover:rehearse_boundary", env_vars)
          expect(stderr).to include("[timekeeping_cutover] rehearsal_clock_mode=simulated_boundary_clock")
          expect(stderr).to include("simulated_clock_at_utc=2026-12-31T14:05:00Z")

          packet = JSON.parse(stdout)
          expect(packet["recorded_at_utc"]).to eq("2026-12-27T01:00:00Z")
          expect(packet["rehearsal_proof"]["clock_mode"]).to eq("simulated_boundary_clock")
          expect(packet["rehearsal_proof"]["simulated_clock_at_utc"]).to eq("2026-12-31T14:05:00Z")
          expect(packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]).to include(
            "passed" => true,
            "status" => "passed",
            "work_date" => "2027-01-01"
          )
          expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)
          expect(Time.current).to eq(december_clock)

          # Invalid REHEARSAL_CLOCK_AT aborts cleanly with clear error code
          bad_status, bad_stdout, bad_stderr = invoke_task(
            "timekeeping_cutover:rehearse_boundary",
            env_vars.merge("REHEARSAL_CLOCK_AT" => "2026-12-31T23:59:59+10:00")
          )
          expect(bad_status).not_to eq(0)
          expect(bad_stdout).to eq("")
          expect(bad_stderr).to include("rehearsal_clock_at_before_effective_date")
        end
      end
    end
  end
end
