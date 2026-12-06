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
      expect(status(period)).to eq("applies" => false, "state" => "not_applicable")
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

      expect { client_approve!(period) }.to raise_error(PayrollReview::RevisionService::StaleRevisionError, /Time changed after Cornerstone approval/)
      expect(PayrollSourceSeal.where(pay_period_id: period.id, stage: "client_approval")).to be_empty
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
