# frozen_string_literal: true

require "rails_helper"

# The dedicated multi-year register import demo (p3.03 #869, #818 J3.1): 2025
# history paid through June 30, 2025, no 2026 native runs, and
# payroll.register_import on for this demo company only.
RSpec.describe DemoCompany::MultiYearHistory do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:home) { create(:company, organization: organization, name: "Firm HQ") }
  let(:admin) { create(:user, company: home, organization: organization, role: "admin") }
  let(:key) { ModuleSwitch::REGISTER_IMPORT_KEY }

  before { ActiveJob::Base.queue_adapter = :test }

  after do
    travel_back
    HistoricalImportSourceFile.where(company_id: @company&.id).find_each { |file| R2StorageService.new.delete(file.storage_key) } if @company
  end

  def seed!
    result = described_class.new(organization: organization, actor: admin).call
    @company = result.company
    @employees = @company.employees.order(:last_name).to_a
    result
  end

  def employee_22 = @employees.find { |employee| employee.last_name == "22" }

  it "records 2025 history through June 30, 2025 with the historical wage base and no tax-config writes, and is safe to rerun" do
    travel_to(Time.utc(2026, 12, 7, 2))
    harbor_finch = create(:company, organization: organization, demo: true, payroll_environment: "live",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => DemoCompany::Roster::CATERING })
    tax_configs = [ AnnualTaxConfig.where(tax_year: 2025).count, TaxTable.where(tax_year: 2025).count ]

    result = seed!
    expect(result).to have_attributes(company_created: true, switch_turned_on: true, history_recorded: true)
    expect(@company).to have_attributes(name: described_class::NAME, demo: true, payroll_environment: "live", practice_copy?: false, legacy_demo?: false)
    expect(@company.test_workspace_manifest).to include("demo_fixture_key" => described_class::FIXTURE_KEY)
    onboarding = result.onboarding
    expect(onboarding).to have_attributes(status: "active", tax_year: 2025, takeover_on: Date.new(2025, 7, 1), requires_admin_activation: true)
    expect(onboarding.mid_quarter_takeover?).to be(false)
    checks = onboarding.historical_import_batch.historical_paychecks
    expect(checks.count).to eq(36)
    expect(checks.maximum(:pay_date)).to eq(Date.new(2025, 6, 30))
    expect(HistoricalYtdBridge.find_by!(prior_provider_history_onboarding: onboarding).preview_summary).to include("through_pay_date" => "2025-06-30")
    balance = HistoricalEmployeeYtdBalance.find_by!(company: @company, employee: employee_22, tax_year: 2025)
    expect(balance).to have_attributes(gross_pay: 144_000, social_security_taxable_wages: 144_000, medicare_taxable_wages: 144_000)
    expect(AnnualTaxConfig.historical_ss_wage_base(2025)).to eq(176_100)
    expect([ AnnualTaxConfig.where(tax_year: 2025).count, TaxTable.where(tax_year: 2025).count ]).to eq(tax_configs)
    expect(@company.pay_periods.where(pay_date: Date.new(2026, 1, 1)..Date.new(2026, 12, 31))).to be_empty
    expect(CompanyModuleSwitch.open.where(key: key).pluck(:company_id)).to eq([ @company.id ])
    expect(ModuleSwitch.on?(harbor_finch, key)).to be(false)
    expect(AuditLog.find_by!(action: "module_switch#turned_on", record_type: "CompanyModuleSwitch").metadata).to include("demo_setup" => true)

    again = seed!
    expect(again).to have_attributes(company_created: false, switch_turned_on: false, history_recorded: false)
    expect(again.onboarding).to eq(onboarding)
    expect(Company.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", described_class::FIXTURE_KEY).count).to eq(1)
    expect(@company.employees.count).to eq(3)
  end

  it "refuses anyone but an organization administrator" do
    accountant = create(:user, company: home, organization: organization, role: "accountant")
    expect { described_class.new(organization: organization, actor: accountant).call }.to raise_error(described_class::Refused)
    expect(Company.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", described_class::FIXTURE_KEY)).to be_empty
  end

  it "commits a 2026 run crossing the Social Security and Additional Medicare thresholds without touching 2025, and still saves July 2025 drafts" do
    travel_to(Time.utc(2026, 12, 7, 2))
    seed!
    before_2025 = tax_year_snapshot(@company, 2025)

    run = commit_native_run!(@company, admin, @employees, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14),
      pay_date: Date.new(2026, 12, 18), rates: { employee_22.id => 5_000_000 })
    item = run.payroll_items.find_by!(employee: employee_22)
    expect(item.gross_pay).to be > 200_000
    expect(item.social_security_taxable_wages).to eq(184_500)
    expect(item.additional_medicare_taxable_wages).to eq(item.medicare_taxable_wages - 200_000)
    expect(run).to be_committed
    expect(EmployeeYtdTotal.where(employee: employee_22).pluck(:year)).to eq([ 2026 ])
    expect(tax_year_snapshot(@company, 2025)).to eq(before_2025)

    july = @company.pay_periods.build(start_date: Date.new(2025, 7, 1), end_date: Date.new(2025, 7, 15), pay_date: Date.new(2025, 7, 15), status: "draft")
    expect(july).to be_valid
    july.save!
    june = @company.pay_periods.build(start_date: Date.new(2025, 6, 16), end_date: Date.new(2025, 6, 30), pay_date: Date.new(2025, 7, 3), status: "draft")
    expect(june).not_to be_valid
    expect(june.errors[:start_date]).to include(/06\/30\/2025/)
    expect(tax_year_snapshot(@company, 2025).except(:runs)).to eq(before_2025.except(:runs))
  end

  # #818 J3.1: committed 2026 payroll, then January 2027 prior-provider history
  # imported, activated and reversed before any 2027 commitment.
  it "imports, activates and reverses January 2027 history beside committed 2026 payroll without interfering with 2026 or 2025" do
    travel_to(Time.utc(2026, 12, 7, 2))
    seed!
    commit_native_run!(@company, admin, @employees, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18),
      rates: { employee_22.id => 288_000 })
    before = { 2025 => tax_year_snapshot(@company, 2025), 2026 => tax_year_snapshot(@company, 2026) }
    accountant = create(:user, company: home, organization: organization, role: "accountant")
    CompanyAssignment.create!(user: accountant, company: @company, granted_by: admin)

    travel_to(Time.utc(2027, 2, 10, 2))
    create(:tax_table, tax_year: 2027, pay_frequency: "semimonthly", ss_wage_base: 192_300) unless TaxTable.for_year(2027).exists?
    paychecks = @employees.map do |employee|
      PriorProviderHistory::Amounts::FIELDS.index_with { "0.0" }.merge(
        "employee_id" => employee.id, "source_employee_name" => employee.full_name, "gross_pay" => "2000.0", "federal_income_tax" => "200.0",
        "social_security_tax" => "124.0", "medicare_tax" => "29.0", "net_pay" => "1647.0", "employer_social_security_tax" => "124.0",
        "employer_medicare_tax" => "29.0", "fit_taxable_wages" => "2000.0", "social_security_taxable_wages" => "2000.0", "medicare_taxable_wages" => "2000.0",
        "earnings_breakdown" => [ { "label" => "Salary", "amount" => "2000.0" } ], "pretax_deduction_breakdown" => [],
        "after_tax_deduction_breakdown" => [], "employer_contribution_breakdown" => []
      )
    end
    payload = {
      "tax_year" => 2027, "takeover_on" => "2027-02-01", "provider_name" => "Interim provider (demo)",
      "same_employer_confirmed" => true, "complete_history_confirmed" => true,
      "periods" => [ { "key" => "interim-2027-01-15", "start_date" => "2027-01-01", "end_date" => "2027-01-15", "pay_date" => "2027-01-15",
        "source_reference" => "Interim provider register 2027-01-15, page 1", "paychecks" => paychecks,
        "register_totals" => PriorProviderHistory::Amounts.totals(paychecks).slice(*PriorProviderHistory::Amounts::REGISTER_FIELDS) } ],
      "identities" => @employees.to_h { |employee| [ employee.id.to_s, { "source_name" => employee.full_name, "ssn_last4" => employee.ssn_last_four } ] }
    }

    onboarding = convert_history(@company, accountant, payload)
    expect(onboarding).to have_attributes(tax_year: 2027, requires_admin_activation: true)
    expect { activate_history(onboarding, accountant) }.to raise_error(PriorProviderHistory::Authorization::NotAuthorized)
    activate_history(onboarding, admin)
    expect(onboarding.reload.status).to eq("active")
    expect(employee_22.reload.ytd_totals_before(year: 2027, pay_date: Date.new(2027, 12, 31), pay_period_id: 0)[:gross_pay]).to eq(2_000)
    expect(employee_22.ytd_totals_before(year: 2026, pay_date: Date.new(2027, 1, 1), pay_period_id: 0)[:gross_pay]).to eq(12_000)
    expect(tax_year_snapshot(@company, 2026)).to eq(before[2026])
    expect(tax_year_snapshot(@company, 2025)).to eq(before[2025])

    reverse_history(onboarding, admin)
    expect(onboarding.reload.status).to eq("reversed")
    expect(employee_22.reload.ytd_totals_before(year: 2027, pay_date: Date.new(2027, 12, 31), pay_period_id: 0)[:gross_pay]).to eq(0)
    expect(tax_year_snapshot(@company, 2026)).to eq(before[2026])
    expect(tax_year_snapshot(@company, 2025)).to eq(before[2025])
    expect(@company.pay_periods.build(start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 18), status: "draft"))
      .not_to be_valid
  end
end
