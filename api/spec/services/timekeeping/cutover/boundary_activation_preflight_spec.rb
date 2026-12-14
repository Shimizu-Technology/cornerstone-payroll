# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::Cutover::BoundaryActivationPreflight do
  let(:payroll_sha) { "1" * 40 }
  let(:external_sha) { "2" * 40 }
  let(:shadow_sha256) { "3" * 64 }
  let(:effective_on) { Date.new(2027, 1, 1) }
  let(:now) { Time.utc(2026, 12, 20, 2, 0, 0) }

  let(:organization) { create(:organization, slug: "p403-org-#{SecureRandom.hex(4)}") }
  let(:company) do
    create(
      :company,
      organization: organization,
      name: "P403 Live Readiness Co #{SecureRandom.hex(3)}",
      payroll_environment: "live",
      demo: false,
      active: true
    )
  end
  let(:admin) do
    create(
      :user,
      role: :org_admin,
      organization: organization,
      company: company,
      email: "p403-admin-#{SecureRandom.hex(4)}@example.test"
    )
  end
  let(:employee) do
    create(
      :employee,
      company: company,
      first_name: "Maria",
      last_name: "Santos",
      email: "maria.santos.secret@example.test",
      hire_date: Date.new(2025, 1, 1),
      status: "active"
    )
  end
  let(:worker_user) do
    create(
      :user,
      role: :portal_employee,
      organization: organization,
      company: company,
      email: "maria.portal.secret@example.test"
    )
  end

  def configure_ready_company!(target_company, target_admin:, target_employee:, target_worker:)
    TenantScope.with_company(target_company.id) do
      target_company.client_operating_profiles.create!(
        effective_on: Date.new(2026, 1, 1),
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true
      )
      activate_employee_app!(target_company, actor: target_admin)

      phone_switch = CompanyModuleSwitch.create!(
        company: target_company,
        key: Timekeeping::PhoneClock::SWITCH_KEY,
        turned_on_by: target_admin,
        turned_on_at: now - 1.day
      )

      EmployeeAccountLink.create!(
        company: target_company,
        employee: target_employee,
        user: target_worker,
        status: "active",
        activated_at: now - 1.day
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

      device = TimekeepingKioskDevice.create!(
        company: target_company,
        site: site,
        module_switch: phone_switch,
        name: "Front Desk Tablet",
        status: "paired",
        device_token_digest: Digest::SHA256.hexdigest("p403-device-token-#{SecureRandom.hex(8)}"),
        paired_at: now - 1.day,
        expires_at: now + 90.days,
        created_by_user: target_admin
      )

      TimekeepingKioskWorkerCredential.create!(
        company: target_company,
        clock_subject: clock_subject,
        employee: target_employee,
        status: "active",
        worker_code: "1001",
        pin_verifier: "v1$#{Digest::SHA256.hexdigest("pin-verifier-#{SecureRandom.hex(8)}")}",
        configured_at: now - 1.day,
        configured_by_user: target_admin
      )

      assignment = TimekeepingWorkerAssignment.create!(
        company: target_company,
        clock_subject: clock_subject,
        employee: target_employee,
        status: "active",
        version: 1,
        assigned_at: now - 1.day,
        assigned_by_user: target_admin
      )
      TimekeepingWorkerAssignmentSite.create!(
        company: target_company,
        worker_assignment: assignment,
        site: site
      )

      {
        phone_switch: phone_switch,
        site: site,
        clock_subject: clock_subject,
        device: device
      }
    end
  end

  def build_preflight(target_company = company, **overrides)
    described_class.new(
      company: target_company,
      native_effective_on: effective_on,
      payroll_release_sha: payroll_sha,
      external_release_sha: external_sha,
      shadow_report_sha256: shadow_sha256,
      now: now,
      **overrides
    )
  end

  def stub_live_fence!(fence_effective_on: effective_on, generation: 3, fence_id: 77)
    fence_struct = Data.define(:id, :company_id, :native_effective_on, :generation) do
      def external_write_allowed?(start_date:, end_date:)
        end_date < native_effective_on
      end
    end

    fence_record = fence_struct.new(
      id: fence_id,
      company_id: company.id,
      native_effective_on: fence_effective_on,
      generation: generation
    )

    fence_class = Class.new do
      class << self
        attr_accessor :record

        def active_for(target_company)
          record if record && record.company_id == target_company.id
        end
      end
    end
    fence_class.record = fence_record
    stub_const("TimekeepingPeriodOwnershipFence", fence_class)
    fence_record
  end

  describe "release and date pinning validation" do
    it "refuses blank or malformed release SHAs, dates, shadow SHA-256, and non-zero unexplained_diff" do
      expect { build_preflight(payroll_release_sha: "") }
        .to raise_error(described_class::InvalidInputError, /payroll_release_sha/)
      expect { build_preflight(payroll_release_sha: "abc123") }
        .to raise_error(described_class::InvalidInputError, /payroll_release_sha/)
      expect { build_preflight(external_release_sha: "Z" * 40) }
        .to raise_error(described_class::InvalidInputError, /external_release_sha/)
      expect { build_preflight(native_effective_on: "01/01/2027") }
        .to raise_error(described_class::InvalidInputError, /native_effective_on/)
      expect { build_preflight(native_effective_on: "2027-02-30") }
        .to raise_error(described_class::InvalidInputError, /native_effective_on/)
      expect { build_preflight(shadow_report_sha256: "short") }
        .to raise_error(described_class::InvalidInputError, /shadow_report_sha256/)
      expect { build_preflight(shadow_unexplained_diff: BigDecimal("0.01")) }
        .to raise_error(described_class::InvalidInputError, /unexplained_diff == 0/)
      expect { build_preflight(shadow_unexplained_diff: 0.0) }
        .to raise_error(described_class::InvalidInputError, /shadow_unexplained_diff/)
      expect do
        build_preflight(shadow_report: { "unexplained_diff" => "1", "report_sha256" => shadow_sha256 })
      end.to raise_error(described_class::InvalidInputError, /unexplained_diff/)
      expect do
        build_preflight(shadow_report: { "unexplained_diff" => "0", "report_sha256" => "f" * 64 })
      end.to raise_error(described_class::InvalidInputError, /does not match/)
    end
  end

  describe "#evaluate and p3.16 TimekeepingPeriodOwnershipFence seam" do
    let!(:fixtures) do
      configure_ready_company!(company, target_admin: admin, target_employee: employee, target_worker: worker_user)
    end

    it "fails closed on period_ownership_fence_ready when p3.16 fence is absent, while evaluating all other checks" do
      expect(defined?(TimekeepingPeriodOwnershipFence)).to be_nil

      result = build_preflight.evaluate

      expect(result.ready?).to be(false)
      expect(result.readiness_checks["release_and_date_pinning"]["passed"]).to be(true)
      expect(result.readiness_checks["no_boundary_spanning_pay_periods"]["passed"]).to be(true)
      expect(result.readiness_checks["no_open_native_shifts"]["passed"]).to be(true)
      expect(result.readiness_checks["phone_clock_and_kiosk_readiness"]["passed"]).to be(true)
      expect(result.readiness_checks["unique_payment_owners"]["passed"]).to be(true)
      expect(result.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false,
        "code" => "period_ownership_fence_missing",
        "fence_installed" => false
      )
    end

    it "passes all readiness gates when p3.16 TimekeepingPeriodOwnershipFence is present and aligned" do
      stub_live_fence!(fence_effective_on: effective_on, generation: 4, fence_id: 91)

      result = build_preflight.evaluate

      expect(result.ready?).to be(true)
      expect(result.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => true,
        "code" => "ok",
        "fence_installed" => true,
        "fence_id" => 91,
        "fence_generation" => 4,
        "fence_native_effective_on" => "2027-01-01"
      )
    end

    it "fails closed when p3.16 fence effective date mismatches native_effective_on" do
      stub_live_fence!(fence_effective_on: Date.new(2027, 1, 16), generation: 4)

      result = build_preflight.evaluate

      expect(result.ready?).to be(false)
      expect(result.readiness_checks["period_ownership_fence_ready"]).to include(
        "passed" => false,
        "code" => "period_ownership_fence_date_mismatch",
        "fence_native_effective_on" => "2027-01-16"
      )
    end

    it "flags boundary-spanning pay periods and open native shifts" do
      stub_live_fence!

      TenantScope.with_company(company.id) do
        spanning = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 12, 20),
          end_date: Date.new(2027, 1, 2),
          pay_date: Date.new(2027, 1, 10),
          status: "draft"
        )
        open_shift = TimekeepingShift.create!(
          company: company,
          clock_subject: fixtures[:clock_subject],
          module_switch: fixtures[:phone_switch],
          status: "working",
          entry_source: "phone",
          timezone: PayrollBusinessClock::TIME_ZONE,
          clocked_in_at: now - 1.hour,
          clock_in_work_date: Date.new(2026, 12, 20),
          workweek_started_on: Date.new(2026, 12, 20)
        )

        result = build_preflight.evaluate

        expect(result.ready?).to be(false)
        expect(result.readiness_checks["no_boundary_spanning_pay_periods"]).to include(
          "passed" => false,
          "code" => "boundary_spanning_pay_periods_present",
          "spanning_pay_period_ids" => [ spanning.id ]
        )
        expect(result.readiness_checks["no_open_native_shifts"]).to include(
          "passed" => false,
          "code" => "open_native_shifts_blocking_switch",
          "open_shift_ids" => [ open_shift.id ]
        )
        expect(result.readiness_checks["unique_payment_owners"]).to include(
          "passed" => false,
          "code" => "doubly_owned_obligations_present",
          "doubly_owned_obligation_ids" => [ "pay_period:#{spanning.id}" ]
        )
      end
    end
  end

  describe "unique payment owners verification" do
    let!(:fixtures) do
      configure_ready_company!(company, target_admin: admin, target_employee: employee, target_worker: worker_user)
    end

    before { stub_live_fence! }

    it "verifies single payment owners across open pay periods, unissued checks, and late-correction dispositions" do
      TenantScope.with_company(company.id) do
        legacy_period = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 12, 16),
          end_date: Date.new(2026, 12, 31),
          pay_date: Date.new(2027, 1, 8),
          status: "approved"
        )
        native_period = create(
          :pay_period,
          company: company,
          start_date: Date.new(2027, 1, 1),
          end_date: Date.new(2027, 1, 15),
          pay_date: Date.new(2027, 1, 25),
          status: "draft"
        )
        legacy_item = create(
          :payroll_item,
          company: company,
          pay_period: legacy_period,
          employee: employee,
          pay_rate: 25,
          hours_worked: 40,
          gross_pay: 1000,
          net_pay: 850,
          payment_delivery_method: "paper_check",
          check_printed_at: nil
        )
        linked_check = create(
          :non_employee_check,
          company: company,
          pay_period: legacy_period,
          payable_to: "Guam Secret Vendor LLC",
          amount: BigDecimal("325.00"),
          check_type: "vendor",
          payment_method: "check",
          printed_at: nil,
          paid_at: nil
        )
        seal = PayrollSourceSeal.create!(
          company: company,
          pay_period: legacy_period,
          stage: "staff_approval",
          payable_revision_digest: "a" * 64,
          source_digest: "b" * 64,
          spanning_started_on: Date.new(2026, 12, 13),
          spanning_ended_on: Date.new(2026, 12, 31),
          material_ended_on: Date.new(2026, 12, 31),
          sealed_by: admin,
          sealed_at: now - 1.hour
        )
        disposition = PayrollLateCorrectionDisposition.create!(
          company: company,
          pay_period: legacy_period,
          payroll_source_seal: seal,
          base_source_digest: "b" * 64,
          observed_source_digest: "c" * 64,
          paying_path: "next_regular_payroll",
          deliver_by: Date.new(2027, 1, 25),
          target_pay_period: native_period,
          reason: "Approved late adjustment routed to native regular payroll",
          approved_by: admin,
          approved_at: now - 30.minutes
        )

        result = build_preflight.evaluate
        owners_by_id = result.payment_owners.index_by { |entry| entry["obligation_id"] }

        expect(result.ready?).to be(true)
        expect(result.readiness_checks["unique_payment_owners"]["passed"]).to be(true)
        expect(owners_by_id["pay_period:#{legacy_period.id}"]["owner"]).to eq("legacy_last_payroll")
        expect(owners_by_id["pay_period:#{native_period.id}"]["owner"]).to eq("native_payroll")
        expect(owners_by_id["payroll_item_check:#{legacy_item.id}"]["owner"]).to eq("legacy_last_payroll")
        expect(owners_by_id["non_employee_check:#{linked_check.id}"]["owner"]).to eq("legacy_last_payroll")
        expect(owners_by_id["late_correction_disposition:#{disposition.id}"]["owner"]).to eq("native_payroll")

        json = JSON.generate(result.to_h)
        expect(json).not_to include("Maria", "Santos", "maria.santos.secret", "Guam Secret Vendor LLC", company.name)
      end
    end

    it "fails closed when a pending late-correction disposition or standalone check is unowned" do
      TenantScope.with_company(company.id) do
        legacy_period = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 12, 16),
          end_date: Date.new(2026, 12, 31),
          pay_date: Date.new(2027, 1, 8),
          status: "approved"
        )
        seal = PayrollSourceSeal.create!(
          company: company,
          pay_period: legacy_period,
          stage: "staff_approval",
          payable_revision_digest: "a" * 64,
          source_digest: "b" * 64,
          spanning_started_on: Date.new(2026, 12, 13),
          spanning_ended_on: Date.new(2026, 12, 31),
          material_ended_on: Date.new(2026, 12, 31),
          sealed_by: admin,
          sealed_at: now - 1.hour
        )
        unassigned_disposition = PayrollLateCorrectionDisposition.create!(
          company: company,
          pay_period: legacy_period,
          payroll_source_seal: seal,
          base_source_digest: "b" * 64,
          observed_source_digest: "d" * 64,
          paying_path: "corrective_paycheck",
          deliver_by: Date.new(2027, 1, 15),
          target_pay_period: nil,
          reason: "Pending corrective paycheck not yet linked to a target pay period",
          approved_by: admin,
          approved_at: now - 30.minutes
        )
        standalone_check = create(
          :non_employee_check,
          company: company,
          pay_period: nil,
          payable_to: "Standalone Payee",
          amount: BigDecimal("100.00"),
          check_type: "vendor",
          payment_method: "check",
          printed_at: nil,
          paid_at: nil
        )

        failed = build_preflight.evaluate
        expect(failed.ready?).to be(false)
        expect(failed.readiness_checks["unique_payment_owners"]).to include(
          "passed" => false,
          "code" => "unowned_obligations_present",
          "unowned_count" => 2
        )
        expect(failed.readiness_checks["unique_payment_owners"]["unowned_obligation_ids"]).to contain_exactly(
          "late_correction_disposition:#{unassigned_disposition.id}",
          "non_employee_check:#{standalone_check.id}"
        )

        # Explicit unique owner assignments clear the unowned blocker.
        cleared = build_preflight(
          payment_owner_assignments: {
            "late_correction_disposition:#{unassigned_disposition.id}" => "legacy_last_payroll",
            "non_employee_check:#{standalone_check.id}" => "legacy_last_payroll"
          }
        ).evaluate
        expect(cleared.ready?).to be(true)
        expect(cleared.readiness_checks["unique_payment_owners"]["unowned_count"]).to eq(0)
      end
    end

    it "fails closed when a pre-boundary period has conflicting native time evidence or post-boundary period has external AIRE calendar evidence (doubly owned)" do
      TenantScope.with_company(company.id) do
        conflicted_legacy = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 12, 16),
          end_date: Date.new(2026, 12, 31),
          pay_date: Date.new(2027, 1, 8),
          status: "draft"
        )
        conflicted_legacy.update!(primary_hours_source: "native_time")

        aire_source = create(
          :time_tracking_source,
          company: company,
          source_type: "aire_services",
          shared_secret: "p403-conflict-secret",
          cutoff_enforcement_starts_on: Date.new(2026, 12, 1),
          active: true
        )
        conflicted_native = create(
          :pay_period,
          company: company,
          start_date: Date.new(2027, 1, 1),
          end_date: Date.new(2027, 1, 15),
          pay_date: Date.new(2027, 1, 25),
          status: "draft"
        )
        create(
          :aire_payroll_calendar_period,
          company: company,
          time_tracking_source: aire_source,
          pay_period: conflicted_native
        )

        result = build_preflight.evaluate
        expect(result.ready?).to be(false)
        expect(result.readiness_checks["unique_payment_owners"]).to include(
          "passed" => false,
          "code" => "doubly_owned_obligations_present",
          "doubly_owned_count" => 2
        )
        expect(result.readiness_checks["unique_payment_owners"]["doubly_owned_obligation_ids"]).to contain_exactly(
          "pay_period:#{conflicted_legacy.id}",
          "pay_period:#{conflicted_native.id}"
        )
      end
    end
  end

  describe "#rehearse_boundary!" do
    let!(:fixtures) do
      configure_ready_company!(company, target_admin: admin, target_employee: employee, target_worker: worker_user)
    end

    let!(:aire_source) do
      TenantScope.with_company(company.id) do
        create(
          :time_tracking_source,
          company: company,
          source_type: "aire_services",
          shared_secret: "p403-test-secret",
          cutoff_enforcement_starts_on: Date.new(2026, 12, 1),
          active: true
        )
      end
    end

    it "runs full savepoint rehearsal on current main (without p3.16), rolls back with zero persistence, and fails closed on live_activation_ready" do
      expect(defined?(TimekeepingPeriodOwnershipFence)).to be_nil

      result = build_preflight.rehearse_boundary!
      packet = result.evidence_packet

      expect(result.rehearsal_passed?).to be(true)
      expect(result.ready?).to be(false)
      expect(result.accepted?).to be(false)
      expect(packet["live_activation_ready"]).to be(false)
      expect(packet["rehearsal_proof"]["fence_mode"]).to eq("simulated_fail_closed_seam")
      expect(packet["rehearsal_proof"]["savepoint_rolled_back"]).to be(true)

      scenarios = packet["rehearsal_proof"]["scenarios"]
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]["passed"]).to be(true)
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]["phone"]).to include(
        "passed" => true,
        "status_code" => 201,
        "capture_channel" => "phone",
        "work_date" => "2027-01-01",
        "duplicate_replay_matched" => true,
        "conflicting_payload_refused" => true
      )
      expect(scenarios["phone_and_kiosk_boundary_acceptance"]["kiosk"]).to include(
        "passed" => true,
        "status_code" => 201,
        "capture_channel" => "kiosk",
        "work_date" => "2027-01-01"
      )
      expect(scenarios["retired_external_path_refusal"]).to include(
        "passed" => true,
        "expected_refusal_code" => "period_owned_by_native_timekeeping",
        "boundary_punch_refused" => true,
        "boundary_punch_status" => 409,
        "new_period_write_refused" => true,
        "new_period_write_status" => 409,
        "spanning_write_refused" => true,
        "spanning_write_status" => 409,
        "zero_external_writes" => true
      )
      expect(scenarios["delayed_external_event_recovery"]["passed"]).to be(true)
      expect(scenarios["delayed_external_event_recovery"]["native_period_delayed_event"]).to include(
        "rejected_fail_closed" => true,
        "status_code" => 409,
        "refusal_code" => "period_owned_by_native_timekeeping",
        "zero_payroll_mutation" => true
      )
      expect(scenarios["delayed_external_event_recovery"]["legacy_period_delayed_event"]).to include(
        "passed" => true,
        "external_source_mode" => "live_aire_source",
        "first_delivery_created" => true,
        "duplicate_delivery_replayed_idempotently" => true,
        "conflicting_replay_status" => 409
      )
      expect(scenarios["duplicate_and_stale_request_fencing"]).to include(
        "passed" => true,
        "initial_status" => 201,
        "duplicate_replay_status" => 200,
        "duplicate_replayed" => true,
        "conflicting_payload_status" => 409,
        "conflicting_payload_code" => "idempotency_key_conflict",
        "stale_generation_status" => 409,
        "stale_generation_code" => "stale_fence_generation"
      )
      expect(scenarios["pending_obligations_invariant"]["passed"]).to be(true)
      expect(scenarios["zero_persisted_side_effects"]).to include(
        "passed" => true,
        "table_diff_count" => 0,
        "outbound_mail_delta" => 0,
        "enqueued_job_delta" => 0
      )

      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)

      # Verify zero persisted records leaked out of the rolled-back savepoint.
      TenantScope.with_company(company.id) do
        expect(TimekeepingShift.where(company_id: company.id).count).to eq(0)
        expect(TimekeepingPunch.where(company_id: company.id).count).to eq(0)
        expect(TimekeepingClockAction.where(company_id: company.id).count).to eq(0)
        expect(TimekeepingKioskSession.where(company_id: company.id).count).to eq(0)
        expect(AirePayrollEvent.joins(:time_tracking_source).where(time_tracking_sources: { company_id: company.id }).count).to eq(0)
        expect(PayPeriod.where(company_id: company.id).count).to eq(0)
      end

      # Verify zero PII anywhere in the sealed evidence JSON.
      serialized = JSON.generate(packet)
      expect(serialized).not_to include("Maria", "Santos", "maria.santos.secret", "maria.portal.secret", company.name, "p403-test-secret")
    end

    it "accepts and seals live_activation_ready: true when p3.16 TimekeepingPeriodOwnershipFence is active and aligned" do
      stub_live_fence!(fence_effective_on: effective_on, generation: 5, fence_id: 108)

      result = build_preflight.rehearse_boundary!
      packet = result.evidence_packet

      expect(result.ready?).to be(true)
      expect(result.rehearsal_passed?).to be(true)
      expect(result.accepted?).to be(true)
      expect(packet["live_activation_ready"]).to be(true)
      expect(packet["rehearsal_proof"]["fence_mode"]).to eq("live_p3_16_fence")
      expect(packet["rehearsal_proof"]["scenarios"]["duplicate_and_stale_request_fencing"]["current_generation"]).to eq(5)
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)
    end

    it "fails closed when phone clock or kiosk readiness is missing during rehearsal" do
      TenantScope.with_company(company.id) do
        fixtures[:phone_switch].update!(turned_off_at: now - 1.minute, turned_off_by: admin, off_reason: "Paused for test")
      end

      result = build_preflight.rehearse_boundary!
      packet = result.evidence_packet

      expect(result.ready?).to be(false)
      expect(result.rehearsal_passed?).to be(false)
      expect(result.accepted?).to be(false)
      expect(packet["live_activation_ready"]).to be(false)
      expect(packet["rehearsal_proof"]["scenarios"]["phone_and_kiosk_boundary_acceptance"]).to include(
        "passed" => false,
        "code" => "phone_clock_switch_off"
      )
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)
    end
  end

  describe "rake tasks" do
    before(:all) do
      require "rake"
      Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping_cutover:preflight_activation")
    end

    let!(:fixtures) do
      configure_ready_company!(company, target_admin: admin, target_employee: employee, target_worker: worker_user)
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

    it "prints database target to stderr, outputs zero-PII JSON to stdout, and exits non-zero when p3.16 fence is absent" do
      env_vars = {
        "COMPANY_ID" => company.id.to_s,
        "NATIVE_EFFECTIVE_ON" => effective_on.iso8601,
        "PAYROLL_SHA" => payroll_sha,
        "EXTERNAL_SHA" => external_sha,
        "SHADOW_SHA256" => shadow_sha256
      }

      status, stdout, stderr = invoke_task("timekeeping_cutover:preflight_activation", env_vars)
      expect(status).not_to eq(0)
      expect(stderr).to include("[timekeeping_cutover] database_target=")
      parsed = JSON.parse(stdout)
      expect(parsed["ready"]).to be(false)
      expect(parsed.dig("readiness_checks", "period_ownership_fence_ready", "code")).to eq("period_ownership_fence_missing")
      expect(stdout).not_to include("Maria", "Santos", company.name)

      rehearsal_status, rehearsal_stdout, rehearsal_stderr = invoke_task("timekeeping_cutover:rehearse_boundary", env_vars)
      expect(rehearsal_status).not_to eq(0)
      expect(rehearsal_stderr).to include("[timekeeping_cutover] database_target=")
      packet = JSON.parse(rehearsal_stdout)
      expect(packet["live_activation_ready"]).to be(false)
      expect(packet.dig("rehearsal_proof", "passed")).to be(true)
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)
    end

    it "exits zero for both preflight_activation and rehearse_boundary when p3.16 fence is present and aligned" do
      stub_live_fence!(fence_effective_on: effective_on, generation: 2)
      env_vars = {
        "COMPANY_ID" => company.id.to_s,
        "NATIVE_EFFECTIVE_ON" => effective_on.iso8601,
        "PAYROLL_SHA" => payroll_sha,
        "EXTERNAL_SHA" => external_sha,
        "SHADOW_SHA256" => shadow_sha256
      }

      preflight_status, preflight_stdout, preflight_stderr = invoke_task("timekeeping_cutover:preflight_activation", env_vars)
      expect(preflight_status).to eq(0)
      expect(preflight_stderr).to include("[timekeeping_cutover] database_target=")
      expect(JSON.parse(preflight_stdout)["ready"]).to be(true)

      rehearsal_status, rehearsal_stdout, rehearsal_stderr = invoke_task("timekeeping_cutover:rehearse_boundary", env_vars)
      expect(rehearsal_status).to eq(0)
      expect(rehearsal_stderr).to include("[timekeeping_cutover] database_target=")
      packet = JSON.parse(rehearsal_stdout)
      expect(packet["live_activation_ready"]).to be(true)
      expect(Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)).to be(true)
    end
  end
end
