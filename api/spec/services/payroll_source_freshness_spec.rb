# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollSourceFreshness do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:accountant) { create(:user, company: company, organization: organization, role: "accountant", name: "Ash Accountant") }
  let(:employee) { native_employee!(company) }
  let(:activation) { native_activation!(company, admin) }
  let(:subject_row) { clock_subject!(company, employee) }

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
  end

  def period_with_native_time!
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    calculated_native_period!(company: company, employee: employee, actor: admin)
  end

  def approve!(period)
    TenantScope.with_company(company.id) { lifecycle(period, admin).approve! }
  end

  def commit!(period)
    TenantScope.with_company(company.id) { lifecycle(period, admin).commit! }
  end

  def status(period)
    TenantScope.with_company(company.id) { described_class.new(period.reload).status_payload }
  end

  def record_plan!(period, actor: admin, path: "next_regular_payroll", deliver_by: Date.new(2026, 12, 4), **overrides)
    TenantScope.with_company(company.id) do
      digest = described_class.new(period.reload).status_payload.fetch("expected_source_digest")
      described_class.new(period).record_disposition!(actor: actor, expected_source_digest: digest, paying_path: path,
        deliver_by: deliver_by.iso8601, reason: "Pay the late Thursday shift on the next regular payroll", **overrides)
    end
  end

  describe "without native time (every real client)" do
    it "records no seal and changes nothing in approve, commit or release" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin)

      expect(described_class.applies?(period)).to be(false)
      approve!(period)
      commit!(period)

      expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
      expect(status(period)).to eq("applies" => false, "state" => "not_applicable",
        "accepted_corrections_awaiting_delivery" => [], "awaiting_delivery_count" => 0, "hold_rule" => "off")
      item = period.payroll_items.first.reload
      expect { item.ensure_financial_source_payment_ready! }.not_to raise_error
    end
  end

  describe "staff-only approval" do
    it "binds the payable revision and native source evidence across the spanning workweek" do
      period = period_with_native_time!
      approve!(period)

      seal = PayrollSourceSeal.find_by!(pay_period_id: period.id, stage: "staff_approval")
      expect(seal).to have_attributes(
        sealed_at: period.reload.approved_at,
        sealed_by_id: admin.id,
        spanning_started_on: Date.new(2026, 11, 1),
        material_ended_on: PayrollSourceFreshnessFixture::PERIOD_END,
        spanning_ended_on: Date.new(2026, 11, 21)
      )
      expect(seal.payable_revision_digest).to match(PayrollSourceSeal::DIGEST_PATTERN)
      expect(seal.source_watermark_at).to be_present
      expect(seal.entries.map { |row| row["kind"] }).to eq([ "shift" ])
      expect(status(period)).to include("state" => "fresh", "commit_allowed" => true, "stage" => "staff_approval")
    end

    it "rejects commit when a material native edit lands before it reaches the worksheet" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |error|
        expect(error.code).to eq("payroll_source_changed")
        expect(error.message).to include("Time changed after Cornerstone approval")
        expect(error.details).to include(pay_period_id: period.id, stage: "staff_approval", change_count: 1)
      }
      expect(period.reload.status).to eq("approved")
      expect(status(period)).to include("state" => "stale", "commit_allowed" => false, "disposition_allowed" => true)
      expect(status(period)["changes"]).to contain_exactly(include(
        "kind" => "shift", "label" => "Clock times", "change" => "added", "employee_name" => employee.full_name,
        "work_date" => "2026-11-12"
      ))
    end

    it "rejects commit when an applied correction changes approved time" do
      shift = native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      apply_shift_correction!(company: company, shift: shift, activation: activation, actor: admin, worked_hours: 6)

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict, /Time changed/)
      expect(status(period)["changes"]).to contain_exactly(include("kind" => "correction", "change" => "added"))
    end

    it "rejects commit when time changes earlier in a spanning workweek, even before the pay period starts" do
      period = period_with_native_time!
      approve!(period)
      # Monday Nov 2 is in the workweek holding the period's first day (Wed Nov 4).
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 2))

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |error|
        expect(error.code).to eq("payroll_source_changed")
      }
    end

    it "ignores time after the period end because date-order overtime cannot change this run" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 19))

      expect { commit!(period) }.not_to raise_error
      expect(period.reload).to be_committed
    end

    it "treats the open-to-completed clock-out of a shift as a material change" do
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 16), status: "working")
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      shift = TenantScope.with_company(company.id) { TimekeepingShift.find_by!(clock_subject_id: subject_row.id, status: "working") }
      TenantScope.with_company(company.id) do
        shift.update!(status: "completed", clocked_out_at: shift.clocked_in_at + 9.hours,
          clock_out_work_date: shift.clock_in_work_date, worked_seconds: 9 * 3600)
      end

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict, /Time changed/)
    end

    it "recovers through recalculation and fresh approval" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict)

      TenantScope.with_company(company.id) { lifecycle(period.reload, admin).unapprove!(reason: "Native time changed after approval") }
      recalculate!(period, admin)
      approve!(period.reload)
      commit!(period.reload)

      expect(period.reload).to be_committed
      expect(PayrollSourceSeal.where(pay_period_id: period.id).order(:id).pluck(:stage))
        .to eq(%w[staff_approval staff_approval commit])
    end

    it "requires recalculation when the payable revision changed after approval" do
      period = period_with_native_time!
      approve!(period)
      period.payroll_items.first.update_columns(hours_source_key: "timecard_ocr")

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |error|
        expect(error.code).to eq("payroll_revision_changed")
      }
    end

    it "refuses an approval made before native time existed for the run" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 6))

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |error|
        expect(error.code).to eq("payroll_source_unsealed")
      }
    end
  end

  describe "client approval" do
    around do |example|
      saved = ENV[DemoOutbound::ENV_KEY]
      ENV[DemoOutbound::ENV_KEY] = "casey.client@native-freshness.example"
      example.run
    ensure
      ENV[DemoOutbound::ENV_KEY] = saved
    end

    before { company.update!(client_payroll_approval_required: true) }

    let(:client_user) do
      create(:user, company: company, organization: organization, role: "client", name: "Casey Client",
        email: "casey.client@native-freshness.example").tap do |user|
        CompanyAssignment.create!(user: user, company: company, granted_by: admin)
      end
    end

    def client_approve!(period)
      TenantScope.with_company(company.id) do
        package = period.reload.payroll_review_packages.current.first
        PayrollReview::RevisionService.new(pay_period: period, actor: client_user).approve!(
          approver: client_user, recorded_by: client_user, method: "client_portal",
          acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: package.id
        )
      end
    end

    it "binds the client approval to the reviewed revision and the same native evidence" do
      period = period_with_native_time!
      approve!(period)
      package = client_approve!(period)

      seal = PayrollSourceSeal.find_by!(pay_period_id: period.id, stage: "client_approval")
      staff = PayrollSourceSeal.find_by!(pay_period_id: period.id, stage: "staff_approval")
      expect(seal.payroll_review_package_id).to eq(package.id)
      expect(seal.sealed_by_id).to eq(client_user.id)
      expect(seal.source_digest).to eq(staff.source_digest)
      expect(seal.payable_revision_digest).to eq(staff.payable_revision_digest)
      expect { commit!(period) }.not_to raise_error
    end

    it "refuses client approval when time changed after Cornerstone approved" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

      expect { client_approve!(period) }.to raise_error(PayrollReview::RevisionService::TimeChangedError, /Time changed after Cornerstone approval/) { |error|
        expect(error.code).to eq("payroll_time_changed")
      }
      expect(PayrollSourceSeal.where(pay_period_id: period.id, stage: "client_approval")).to be_empty
    end

    it "waits for the client while Cornerstone's approval still matches the time" do
      period = period_with_native_time!
      approve!(period)

      expect(status(period)).to include("state" => "awaiting_client_approval", "stage" => "staff_approval",
        "commit_allowed" => false, "disposition_allowed" => false)
    end

    it "shows time changed after Cornerstone approval while client approval is pending, with a plan option" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

      payload = status(period)

      expect(payload).to include("state" => "stale", "code" => "payroll_source_changed", "stage" => "staff_approval",
        "stage_label" => "Cornerstone approval", "disposition_allowed" => true, "commit_allowed" => false)
      expect(payload["message"]).to include("Time changed after Cornerstone approval")
      expect(payload["changes"]).to contain_exactly(include("work_date" => "2026-11-13", "change" => "added"))
    end

    it "recovers through an approved plan on Cornerstone's approval, then client approval and commit" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

      plan = record_plan!(period)

      staff = PayrollSourceSeal.find_by!(pay_period_id: period.id, stage: "staff_approval")
      expect(plan.payroll_source_seal_id).to eq(staff.id)
      expect(status(period)).to include("state" => "awaiting_client_approval", "awaiting_delivery_count" => 1)
      expect(status(period)["message"]).to include("approved late-correction plan")

      client_approve!(period)
      expect(status(period)).to include("state" => "fresh", "stage" => "client_approval", "commit_allowed" => true)
      expect { commit!(period) }.not_to raise_error
      expect(status(period)["accepted_corrections_awaiting_delivery"].map { |row| row["disposition_id"] }).to eq([ plan.id ])
    end

    it "recovers through recalculation and Cornerstone approving again" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

      TenantScope.with_company(company.id) { lifecycle(period.reload, admin).unapprove!(reason: "Native time changed after approval") }
      recalculate!(period, admin)
      approve!(period.reload)

      expect(status(period)).to include("state" => "awaiting_client_approval", "awaiting_delivery_count" => 0)
      client_approve!(period)
      expect { commit!(period) }.not_to raise_error
    end

    it "rejects commit when time changes after the client approved" do
      period = period_with_native_time!
      approve!(period)
      client_approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |error|
        expect(error.message).to include("Time changed after client approval")
      }
    end
  end

  describe "evidence coverage" do
    it "leaves a weighted mixed-rate worker's trailing days out while they have no overtime by the period end" do
      employee
      TenantScope.with_company(company.id) do
        create(:employee_work_profile, employee: employee, company: company, confirmed_by: admin,
          mixed_rate_pay_basis: "weighted_average_778_115")
      end
      period = period_with_native_time!
      approve!(period)
      seal = PayrollSourceSeal.find_by!(pay_period_id: period.id)
      expect(seal.material_ended_on).to eq(PayrollSourceFreshnessFixture::PERIOD_END)

      # Thursday Nov 19 is after the period end but inside its last workweek.
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 19))

      expect { commit!(period) }.not_to raise_error
    end

    it "records the version 2 evidence for older seals, and still compares a version 2 seal with everyone's trailing days" do
      employee
      TenantScope.with_company(company.id) do
        create(:employee_work_profile, employee: employee, company: company, confirmed_by: admin,
          mixed_rate_pay_basis: "weighted_average_778_115")
      end
      other = native_employee!(company, first_name: "Noa", last_name: "Hourly")
      other_subject = clock_subject!(company, other)
      native_shift!(company: company, subject: other_subject, activation: activation, work_date: Date.new(2026, 11, 19))
      period = period_with_native_time!
      approve!(period)

      TenantScope.with_company(company.id) do
        service = described_class.new(period.reload)
        current = service.evidence
        expect(current.material_ended_on).to eq(PayrollSourceFreshnessFixture::PERIOD_END)
        expect(current.entries.map { |row| row["employee_id"] }.compact.uniq).to eq([ employee.id ])
        # Version 2 ran every worker's evidence to the span end for a weighted profile.
        version_2 = current.as_of(2)
        expect(version_2.material_ended_on).to eq(Date.new(2026, 11, 21))
        expect(version_2.entries.map { |row| row["employee_id"] }.compact.uniq).to contain_exactly(employee.id, other.id)
        expect(version_2.source_watermark_at).to be >= current.source_watermark_at

        seal = PayrollSourceSeal.find_by!(pay_period_id: period.id)
        expect(seal.evidence).to include("version" => described_class::EVIDENCE_VERSION,
          "version_3_source_digest" => current.as_of(3).source_digest, "version_2_source_digest" => version_2.source_digest)
        expect(described_class.source_digest_as_of(seal, 3)).to eq(current.as_of(3).source_digest)
        expect(described_class.source_digest_as_of(seal, 2)).to eq(version_2.source_digest)
        expect(described_class.source_digest_as_of(seal, 1)).to eq(current.as_of(1).source_digest)

        # A seal as the code before evidence version 3 wrote it.
        legacy = PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: "staff_approval",
          payable_revision_digest: version_2.payable_revision_digest, source_digest: version_2.source_digest,
          native_manifest_digest: version_2.native_manifest_digest, source_watermark_at: version_2.source_watermark_at,
          spanning_started_on: version_2.spanning_started_on, spanning_ended_on: version_2.spanning_ended_on,
          material_ended_on: version_2.material_ended_on, sealed_by: admin, sealed_at: Time.current,
          evidence: { "version" => 2, "entries" => version_2.entries })
        expect(service.send(:verify_against!, legacy, stage: "staff_approval", allow_disposition: false)).to eq(legacy)

        # The other worker's next-period time changes only what version 2 counted.
        native_shift!(company: company, subject: other_subject, activation: activation, work_date: Date.new(2026, 11, 20))
        expect(service.send(:verify_against!, seal, stage: "staff_approval", allow_disposition: false)).to eq(seal)
        expect { service.send(:verify_against!, legacy, stage: "staff_approval", allow_disposition: false) }
          .to raise_error(PayrollSourceFreshness::StaleError)
      end
    end

    it "counts a worker with no pay at approval who then records a shift on a regular run" do
      period = period_with_native_time!
      late = native_employee!(company, first_name: "Noa", last_name: "Late")
      late_subject = clock_subject!(company, late)
      approve!(period)

      native_shift!(company: company, subject: late_subject, activation: activation, work_date: Date.new(2026, 11, 10))

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict, /Time changed/)
      expect(status(period)["changes"]).to contain_exactly(include("employee_name" => late.full_name, "change" => "added"))
    end

    it "ignores a worker excluded from the run" do
      period = period_with_native_time!
      excluded = native_employee!(company, first_name: "Ex", last_name: "Cluded")
      excluded_subject = clock_subject!(company, excluded)
      TenantScope.with_company(company.id) { PayPeriodExcludedEmployee.create!(pay_period: period, employee: excluded, excluded_by_id: admin.id) }
      approve!(period)

      native_shift!(company: company, subject: excluded_subject, activation: activation, work_date: Date.new(2026, 11, 10))

      expect { commit!(period) }.not_to raise_error
    end

    it "includes an open shift whose clock interval reaches into the span from an earlier day" do
      subject_row
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      # Saturday Oct 31 is before the span, but the open shift runs into it.
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 10, 31), status: "working")

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict, /Time changed/)
    end

    it "treats a meal-waiver attestation as a material change" do
      shift = native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      TenantScope.with_company(company.id) do
        TimekeepingShiftException.create!(company: company, clock_subject: subject_row, employee: employee, shift: shift,
          module_switch: activation, actor_user: admin, exception_type: "meal_waiver", authority_kind: "employer_attestation",
          capture_channel: "employer_review", work_date: shift.clock_in_work_date, workweek_started_on: shift.workweek_started_on,
          timezone: "Pacific/Guam", employer_consented: true, reason: "Worker agreed to waive the meal break",
          evidence_summary: "Signed waiver on file", client_action_key: "freshness-meal-waiver", recorded_at: Time.current)
      end

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict, /Time changed/)
      expect(status(period)["changes"]).to contain_exactly(include("kind" => "exception", "label" => "Meal or split-shift attestation"))
    end

    it "treats a workweek overtime threshold change as a material change" do
      workweek = TenantScope.with_company(company.id) do
        CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current,
          notes: "Verified test workweek")
      end
      period = period_with_native_time!
      approve!(period)
      workweek.update_columns(weekly_overtime_threshold_hours: 36)

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict, /Time changed/)
      expect(status(period)["changes"]).to contain_exactly(include("kind" => "workweek", "employee_name" => nil, "change" => "changed"))
    end
  end

  describe "payment release" do
    it "rejects check release after commit when time changes, until an approved plan covers it" do
      period = period_with_native_time!
      approve!(period)
      commit!(period)
      item = period.payroll_items.first.reload
      expect(item.check_number).to be_present
      expect { item.ensure_financial_source_payment_ready! }.not_to raise_error

      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 10))

      expect { item.ensure_financial_source_payment_ready! }.to raise_error(ArgumentError, /Time changed after this payroll was committed/)
      expect { TenantScope.with_company(company.id) { item.mark_printed!(user: admin) } }
        .to raise_error(ArgumentError, /Time changed after this payroll was committed/)
      expect(item.check_events.where(event_type: "printed")).to be_empty
      expect(status(period)).to include("state" => "stale", "release_allowed" => false, "disposition_allowed" => true)

      record_plan!(period)

      payload = status(period)
      expect(payload).to include("state" => "covered", "release_allowed" => true)
      expect(payload["accepted_corrections_awaiting_delivery"]).to contain_exactly(include(
        "source" => "native_late_correction", "paying_path_label" => "Next regular payroll", "deliver_by" => "2026-12-04",
        "employee_names" => [ employee.full_name ]
      ))
      result = TenantScope.with_company(company.id) { item.reload.mark_printed!(user: admin) }
      expect(result[:event].event_type).to eq("printed")
    end

    it "blocks a direct-deposit confirmation record the same way" do
      employee.update!(payment_delivery_method: "direct_deposit")
      period = period_with_native_time!
      period.payroll_items.first.update_columns(payment_delivery_method: "direct_deposit")
      recalculate!(period, admin)
      approve!(period.reload)
      commit!(period.reload)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 10))
      item = period.payroll_items.first.reload

      expect {
        TenantScope.with_company(company.id) do
          item.create_direct_deposit_payment_confirmation!(user: admin, settled_on: Date.new(2026, 11, 18), bank_reference: "BANK-1")
        end
      }.to raise_error(ArgumentError, /Time changed after this payroll was committed/)
      expect(DirectDepositPaymentConfirmation.where(payroll_item_id: item.id)).to be_empty
    end
  end

  describe "approved timely single-payer late correction" do
    it "lets commit proceed when an admin records a timely plan for the exact change" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))

      disposition = record_plan!(period)

      expect(disposition).to have_attributes(paying_path: "next_regular_payroll", approved_by_id: admin.id,
        deliver_by: Date.new(2026, 12, 4))
      expect(disposition.changes_summary).to contain_exactly(include("kind" => "shift", "change" => "added"))
      expect(AuditLog.where(action: "payroll_source.late_correction_disposition", record_id: disposition.id)).to exist
      expect { commit!(period) }.not_to raise_error
      expect(status(period)["accepted_corrections_awaiting_delivery"].size).to eq(1)
    end

    it "assigns a later change to its own plan without paying the first change twice" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      first = record_plan!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict)
      expect(status(period)["changes"].map { |row| row["work_date"] }).to eq([ "2026-11-13" ])

      second = record_plan!(period, path: "corrective_paycheck")
      expect(second.base_source_digest).to eq(first.observed_source_digest)
      expect(second.changes_summary.map { |row| row["work_date"] }).to eq([ "2026-11-13" ])
      expect { commit!(period) }.not_to raise_error
    end

    it "refuses a plan that pays after the next regular payday" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))

      expect { record_plan!(period, deliver_by: Date.new(2026, 12, 31)) }
        .to raise_error(described_class::InvalidDisposition, /next regular payday \(Dec 4, 2026\)/)
    end

    it "refuses a plan from staff without admin approval authority" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))

      expect { record_plan!(period, actor: accountant) }.to raise_error(described_class::InvalidDisposition, /Admin access required/)
    end

    it "refuses a plan for evidence that changed while the operator was reviewing" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      digest = status(period).fetch("expected_source_digest")
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

      expect {
        TenantScope.with_company(company.id) do
          described_class.new(period).record_disposition!(actor: admin, expected_source_digest: digest,
            paying_path: "next_regular_payroll", deliver_by: "2026-12-04", reason: "Pay the late shift next payroll")
        end
      }.to raise_error(described_class::StaleError) { |error| expect(error.code).to eq("payroll_source_changed_again") }
    end

    it "refuses a plan before the payroll is approved" do
      period = period_with_native_time!

      expect { record_plan!(period) }.to raise_error(described_class::InvalidDisposition, /Approve this payroll first/)
    end

    it "refuses a plan during a Sign in as session" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant))

      expect { record_plan!(period) }.to raise_error(described_class::InvalidDisposition, /Exit Sign in as/)
    end
  end

  describe "plans against the chain tip" do
    # Excluding a worker without pay removes their time from the run, and
    # including them again restores the exact earlier evidence.
    let(:other) { native_employee!(company, first_name: "Noa", last_name: "Other") }
    let(:other_subject) { clock_subject!(company, other) }

    def exclude!(period, worker)
      TenantScope.with_company(company.id) { PayPeriodExcludedEmployee.create!(pay_period: period, employee: worker, excluded_by_id: admin.id) }
    end

    def include_again!(period, worker)
      TenantScope.with_company(company.id) { PayPeriodExcludedEmployee.find_by!(pay_period_id: period.id, employee_id: worker.id).destroy! }
    end

    it "needs a new plan when time returns to an intermediate value the plans already moved past" do
      native_shift!(company: company, subject: other_subject, activation: activation, work_date: Date.new(2026, 11, 6))
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      intermediate = record_plan!(period).observed_source_digest
      exclude!(period, other)
      record_plan!(period)
      include_again!(period, other)

      payload = status(period)
      expect(payload["expected_source_digest"]).to eq(intermediate)
      expect(payload).to include("state" => "stale", "disposition_allowed" => true)
      expect(payload["changes"]).to contain_exactly(include("employee_name" => other.full_name, "change" => "added"))

      record_plan!(period)
      expect(status(period)).to include("state" => "covered", "commit_allowed" => true)
    end

    it "is not fresh when time returns to the sealed value while a plan is outstanding" do
      native_shift!(company: company, subject: other_subject, activation: activation, work_date: Date.new(2026, 11, 6))
      period = period_with_native_time!
      approve!(period)
      sealed = PayrollSourceSeal.find_by!(pay_period_id: period.id).source_digest
      exclude!(period, other)
      record_plan!(period)
      include_again!(period, other)

      payload = status(period)
      expect(payload["expected_source_digest"]).to eq(sealed)
      expect(payload).to include("state" => "stale", "commit_allowed" => false)
      expect(payload["changes"]).to contain_exactly(include("employee_name" => other.full_name, "change" => "added"))
      expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict)
    end
  end

  describe "single payer" do
    it "answers a plan for an already planned change as a 409-style conflict" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      digest = status(period).fetch("expected_source_digest")
      record_plan!(period)

      expect {
        TenantScope.with_company(company.id) do
          described_class.new(period.reload).record_disposition!(actor: admin, expected_source_digest: digest,
            paying_path: "next_regular_payroll", deliver_by: "2026-12-04", reason: "A second payer for the same change")
        end
      }.to raise_error(described_class::StaleError) { |error| expect(error.code).to eq("payroll_source_changed_again") }
    end

    it "refuses a second plan from the same base in the database" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      plan = record_plan!(period)

      expect {
        TenantScope.with_company(company.id) do
          PayrollLateCorrectionDisposition.transaction(requires_new: true) do
            PayrollLateCorrectionDisposition.create!(plan.attributes.except("id", "created_at").merge("reason" => "A second payer"))
          end
        end
      }.to raise_error(ActiveRecord::RecordNotUnique, /idx_payroll_late_corrections_single_payer/)
    end

    it "maps a single-payer index conflict to payroll_source_changed_again" do
      period = period_with_native_time!
      approve!(period)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
      allow(PayrollLateCorrectionDisposition).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique, "idx_payroll_late_corrections_single_payer")

      expect { record_plan!(period) }.to raise_error(described_class::StaleError) { |error|
        expect(error.code).to eq("payroll_source_changed_again")
        expect(error.message).to include("Another late-correction plan was just recorded")
      }
    end
  end

  describe "corrective paychecks" do
    def issue_corrective!(period)
      TenantScope.with_company(company.id) do
        IssueCorrectivePaycheckService.issue!(original_pay_period: period.reload, employee: employee,
          corrected_inputs: { hours_worked: 48 }, pay_date: Date.new(2026, 11, 27), reason: "Paid the missed Saturday shift", actor: admin)
      end
    end

    it "seals the corrective commit so its check can be released, and holds it if time changes afterwards" do
      period = period_with_native_time!
      approve!(period)
      commit!(period)

      supplemental, item = issue_corrective!(period)

      seal = PayrollSourceSeal.find_by!(pay_period_id: supplemental.id)
      expect(seal).to have_attributes(stage: "commit", sealed_by_id: admin.id, sealed_at: supplemental.committed_at)
      expect(item.check_number).to be_present
      expect(status(supplemental)).to include("state" => "fresh", "release_allowed" => true)
      result = TenantScope.with_company(company.id) { item.reload.mark_printed!(user: admin) }
      expect(result[:event].event_type).to eq("printed")

      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 10))

      expect { TenantScope.with_company(company.id) { item.reload.mark_printed!(user: admin) } }
        .to raise_error(ArgumentError, /Time changed after this payroll was committed/)
      expect(item.check_events.where(event_type: "printed").count).to eq(1)
    end
  end

  describe "append-only evidence" do
    it "refuses to change or delete a seal or a plan" do
      period = period_with_native_time!
      approve!(period)
      seal = PayrollSourceSeal.find_by!(pay_period_id: period.id)

      expect { seal.update!(stage: "commit") }.to raise_error(ActiveRecord::ReadOnlyRecord)
      [ "UPDATE payroll_source_seals SET stage = 'commit' WHERE id = #{seal.id}",
        "DELETE FROM payroll_source_seals WHERE id = #{seal.id}" ].each do |sql|
        expect {
          ActiveRecord::Base.transaction(requires_new: true) { ActiveRecord::Base.connection.execute(sql) }
        }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      end
    end
  end
end
