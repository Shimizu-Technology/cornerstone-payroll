# frozen_string_literal: true

require "rails_helper"

# The "Scheduled loan deductions" company switch (docs/payroll/
# LOAN_DEDUCTION_SCHEDULES.md §8): off by default, turned on only over a
# confirmed automatic pay schedule, and never turned off while a loan is on a
# schedule or carries an amount.
RSpec.describe "Scheduled loan deductions switch" do
  let(:key) { LoanSchedules::SCHEDULE_KEY }
  let(:checks) { ModuleSwitch::CHECKS.fetch(key).transform_values { "Verified on a synthetic company" } }
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:employee) { create(:employee, company: company) }

  def confirm_schedule!(target = company, **attributes)
    create(:company_pay_schedule, { company: target, confirmed_by: actor, effective_on: Date.new(2024, 1, 1) }.merge(attributes))
  end

  def turn_on!(target = company, by: actor)
    ModuleSwitch.turn_on!(target, key, actor: by, expected_id: nil, checks: checks)
  end

  it "is a registered, labelled, general client switch that starts off" do
    expect(ModuleSwitch::KEYS).to include(key)
    expect(ModuleSwitch::LABELS.fetch(key)).to eq("Scheduled loan deductions")
    expect(ModuleSwitch::NEW_SHAPE_DEMO_ONLY_KEYS).not_to include(key)
    expect(ModuleSwitch::PARENTS).not_to have_key(key)
    expect(PlatformModuleCatalog.switch_definition(key)).to include(registry: :module_switch, owning_module: "core.payroll")
    expect(DemoCompany::EnableFeatures::RESERVED_SWITCH_REASONS).to have_key(key)
    expect(ModuleSwitch.on?(company, key)).to be(false)
  end

  describe "turning on (R2-N4)" do
    it "requires a confirmed automatic pay schedule, under the lock" do
      expect { turn_on! }.to raise_error(ModuleSwitch::Invalid, ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER)

      confirm_schedule!(pay_date_rule: "manual", pay_date_offset_days: nil)
      expect { turn_on! }.to raise_error(ModuleSwitch::Invalid, ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty

      CompanyPaySchedule.where(company: company).delete_all
      confirm_schedule!
      expect(turn_on!).to be_open
      expect(ModuleSwitch.on?(company, key)).to be(true)
    end

    it "refuses an unconfirmed schedule" do
      confirm_schedule!(confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil, source: "production_inferred")
      expect { turn_on! }.to raise_error(ModuleSwitch::Invalid, ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER)
    end

    it "applies the same blocker to the demo activation path" do
      demo = create(:company, organization: company.organization, name: "Schedule Demo Co", payroll_environment: "live",
        demo: true, test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "loan-schedule-demo" })
      demo_actor = User.find(actor.id)
      expect { ModuleSwitch.turn_on_for_demo!(demo, key, actor: demo_actor, expected_id: nil, checks: checks) }
        .to raise_error(ModuleSwitch::Invalid, ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER)

      confirm_schedule!(demo)
      expect(ModuleSwitch.turn_on_for_demo!(demo, key, actor: User.find(actor.id), expected_id: nil, checks: checks)).to be_open
    end
  end

  describe "turning off (B5.2)" do
    let!(:activation) do
      confirm_schedule!
      turn_on!
    end

    def turn_off!
      ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Pause the rollout")
    end

    it "is refused while a loan is on a schedule" do
      scheduled_loan!(employee, actor: actor)
      expect { turn_off! }.to raise_error(ModuleSwitch::Invalid,
        "1 loan is still on the second payday of the month. To turn this off, switch that loan to every payday first.")
      expect(ModuleSwitch.on?(company, key)).to be(true)
    end

    it "is refused while an every-payday loan still carries an amount" do
      loan = scheduled_loan!(employee, actor: actor)
      period = create(:pay_period, company: company)
      due_entry!(loan, pay_period: period)
      # A void after the loan moved to every payday leaves this state; the
      # model refuses the switch itself while an amount is carried (PR 2).
      loan.update_columns(deduction_schedule: LoanSchedules::EVERY_PAYDAY)
      expect { turn_off! }.to raise_error(ModuleSwitch::Invalid,
        "1 loan has a carried amount. To turn this off, collect or waive the carried amounts first.")
    end

    it "names both steps when loans are scheduled and carry amounts" do
      2.times { |index| scheduled_loan!(employee, actor: actor, name: "Loan #{index}") }
      carried = scheduled_loan!(employee, actor: actor, name: "Carried loan")
      due_entry!(carried, pay_period: create(:pay_period, company: company))
      carried.update_columns(deduction_schedule: LoanSchedules::EVERY_PAYDAY)
      expect { turn_off! }.to raise_error(ModuleSwitch::Invalid,
        "2 loans are still on the second payday of the month, and 1 loan has a carried amount. " \
        "To turn this off, collect or waive the carried amounts and switch those loans to every payday first.")
    end

    it "turns off when every loan is on every payday with nothing carried" do
      EmployeeLoan.create!(employee: employee, company: company, name: "Advance", original_amount: 100,
        current_balance: 100, payment_amount: 25)
      expect(turn_off!).not_to be_open
      expect(ModuleSwitch.on?(company, key)).to be(false)
    end
  end

  describe "LoanSchedules lock helpers (R2-S3, R3-S2)" do
    it "raises Off from with_open_switch! when the switch is off, and yields without an activation from with_schedule_locks" do
      expect { LoanSchedules.with_open_switch!(company) { raise "not reached" } }
        .to raise_error(ModuleSwitch::Off, LoanSchedules::OFF_MESSAGE)

      yielded = nil
      LoanSchedules.with_schedule_locks(company) { |locked| yielded = locked }
      expect(yielded).to include(company: company, activation: nil)
    end

    it "yields the open activation from both helpers when the switch is on" do
      confirm_schedule!
      activation = turn_on!
      LoanSchedules.with_open_switch!(company) { |locked| expect(locked.fetch(:activation)).to eq(activation) }
      LoanSchedules.with_schedule_locks(company) { |locked| expect(locked.fetch(:activation)).to eq(activation) }
    end

    it "never opens in a practice copy" do
      practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_rehearsal_status: "ready", migration_source_company: company)
      expect { LoanSchedules.with_open_switch!(practice) { raise "not reached" } }.to raise_error(ModuleSwitch::Off)
    end
  end

  describe "permissions (Q4)" do
    it "lets super, organization and company admins and accountants make scheduled loan exceptions" do
      allowed = %w[super_admin org_admin admin accountant]
      expect(StaffRolePolicy::CAPABILITY_ROLES.fetch(:manage_loan_schedule_exceptions)).to match_array(allowed)
      User.roles.each_key do |role|
        expect(StaffRolePolicy.allowed?(build(:user, company: company, role: role), :manage_loan_schedule_exceptions))
          .to eq(allowed.include?(role)), role
      end
      expect(StaffRolePolicy::CAPABILITY_ERRORS).to have_key(:manage_loan_schedule_exceptions)
    end
  end

  describe "the intake fingerprint (B5.1)" do
    it "leaves out an every-payday schedule and changes when a loan goes on a schedule" do
      loan = EmployeeLoan.create!(employee: employee, company: company, name: "Advance", original_amount: 100,
        current_balance: 100, payment_amount: 25)
      every_payday = PayrollCalculationContext.intake_setup_fingerprint(employee: employee.reload)
      loan.update!(deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
      expect(PayrollCalculationContext.intake_setup_fingerprint(employee: employee.reload)).not_to eq(every_payday)
      loan.update!(deduction_schedule: LoanSchedules::EVERY_PAYDAY)
      expect(PayrollCalculationContext.intake_setup_fingerprint(employee: employee.reload)).to eq(every_payday)
    end
  end
end
