# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §1.4 step 7, §5.4 F4, §7.20 and
# §10 A14 and F6, on real native pay: a paycheck paid from native clock time,
# or replacing one through any generation of corrections, can't carry
# certified pay.
RSpec.describe "Certified payroll native exclusion (CP-1.3a §10 A14, F6)" do
  include NativeTimePayFixture

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "super_admin", name: "Native Admin") }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }
  let(:message) { "Joaquin Cruz's paycheck replaces one paid from native clock time. Native and certified hours can't be combined yet." }
  let(:dates) { [ Date.new(2026, 12, 7), Date.new(2026, 12, 8), Date.new(2026, 12, 9), Date.new(2026, 12, 10), Date.new(2026, 12, 11) ] }

  before do
    ensure_verified_test_tax_years(2026)
    load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    @setup = native_pay_setup!(company, admin)
    @cook = native_pay_employee!(company, admin, @setup[:group], first_name: "Joaquin", last_name: "Cruz", pay_rate: 15)
    approved_native_shifts!(company: company, employee: @cook, admin: admin, setup: @setup, dates: dates)
    authorize_native_pay!(company, admin)
    @period = native_pay_period!(company)
    apply_native_time!(@period, admin)
    calculate_native_period!(@period, admin)
    TenantScope.with_company(company.id) { open_certified_switch!(company, admin) }
  end

  def scoped(&block) = TenantScope.with_company(company.id, &block)

  def private_entries!(run) = scoped { certified_entries!(run, @cook, admin, [ [ "2026-12-14", 8, nil, nil ] ]) }

  def commit!(run)
    scoped do
      native_lifecycle(run.reload, admin).approve! if run.reload.calculated?
      native_lifecycle(run.reload, admin).commit!
    end
  end

  def void_and_correct!(run)
    scoped do
      PayPeriodCorrectionService.void!(authorization: rollback, pay_period: run.reload, actor: admin, reason: "Synthetic void",
        acknowledge_later_runs: true)
      PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, actor: admin, reason: "Redo the native run")
    end
  end

  it "A14 refuses a calculation of a paycheck with native-clock allocations and certified entries" do
    private_entries!(@period)
    expect { scoped { certified_calculate!(@period, @cook) } }.to raise_error(CertifiedPayroll::CalculationError, message)
  end

  it "F6 refuses the calculation and blocks approval on a correction of native pay, on a third generation and after delete-and-recreate" do
    commit!(@period)
    correction = void_and_correct!(@period)
    private_entries!(correction)
    expect { scoped { certified_calculate!(correction, @cook) } }.to raise_error(CertifiedPayroll::CalculationError, message)
    scoped { correction.update!(status: "calculated", calculated_at: Time.current) }
    expect { scoped { native_lifecycle(correction.reload, admin).approve! } }
      .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, include(message))

    # Without certified entries the correction is ordinary and commits; the third generation still finds the native root.
    scoped { correction.update!(status: "draft", calculated_at: nil) }
    scoped { CertifiedPayroll::TimeEntries.discard!(pay_period: correction.reload, employee_ids: [ @cook.id ], actor: admin, reason: "Pay as native") }
    scoped { certified_calculate!(correction, @cook) }
    commit!(correction)
    third = void_and_correct!(correction)
    expect(CertifiedPayroll::Lineage.ancestor_ids(third)).to include(@period.id, correction.id)
    private_entries!(third)
    expect { scoped { certified_calculate!(third, @cook) } }.to raise_error(CertifiedPayroll::CalculationError, message)

    # Deleting and recreating the copied draft paycheck drops its origin link and snapshot; lineage comes from the run.
    scoped { PayrollItem.find_by!(pay_period: third, employee: @cook).destroy! }
    expect { scoped { certified_calculate!(third, @cook) } }.to raise_error(CertifiedPayroll::CalculationError, message)
    expect(CertifiedPayroll::Lineage.native?(third, @cook.id)).to be(true)
  end
end
