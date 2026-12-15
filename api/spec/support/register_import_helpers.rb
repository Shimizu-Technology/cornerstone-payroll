# frozen_string_literal: true

# Shared by the p3.03 (#869) register import specs: the payroll.register_import
# switch, and native payroll committed through the real lifecycle.
module RegisterImportHelpers
  REGISTER_IMPORT_SS_WAGE_BASES = { 2025 => 176_100, 2026 => 184_500, 2027 => 192_300 }.freeze

  def register_import_on!(company, actor)
    latest = CompanyModuleSwitch.where(company_id: company.id, key: ModuleSwitch::REGISTER_IMPORT_KEY).maximum(:id)
    ModuleSwitch.turn_on!(company, ModuleSwitch::REGISTER_IMPORT_KEY, actor: actor, expected_id: latest)
  end

  def register_import_off!(company, actor, reason: "Pause register import")
    activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: ModuleSwitch::REGISTER_IMPORT_KEY)
    ModuleSwitch.turn_off!(company, ModuleSwitch::REGISTER_IMPORT_KEY, actor: actor, expected_id: activation.id, reason: reason)
  end

  # Calculates, approves and commits one semimonthly run for the employees.
  # rates: employee id => annual salary for this run (default 48,000).
  def commit_native_run!(company, actor, employees, start_date:, end_date:, pay_date:, rates: {})
    year = pay_date.year
    unless TaxTable.for_year(year).where(pay_frequency: "semimonthly").exists?
      create(:tax_table, tax_year: year, pay_frequency: "semimonthly", ss_wage_base: REGISTER_IMPORT_SS_WAGE_BASES.fetch(year))
    end
    period = create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: pay_date)
    employees.each do |employee|
      create(:payroll_item, :salary, company: company, employee: employee, pay_period: period,
        pay_rate: rates.fetch(employee.id, 48_000)).calculate!
    end
    period.update!(status: "calculated")
    PayPeriodLifecycleService.new(pay_period: period, actor: actor).approve!
    PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!
    period.reload
  end

  # Everything a later-year import must leave untouched in an earlier year.
  def tax_year_snapshot(company, year)
    range = Date.new(year, 1, 1)..Date.new(year, 12, 31)
    {
      runs: company.pay_periods.where(pay_date: range).order(:id).map { |run| run.attributes.except("updated_at") },
      items: PayrollItem.joins(:pay_period).where(pay_periods: { company_id: company.id, pay_date: range }).order(:id).map(&:attributes),
      employee_ytd: EmployeeYtdTotal.where(employee_id: company.employees.select(:id), year: year).order(:id).map(&:attributes),
      company_ytd: CompanyYtdTotal.where(company_id: company.id, year: year).order(:id).map(&:attributes),
      history: HistoricalPaycheck.where(company_id: company.id, pay_date: range).order(:id).map(&:attributes),
      batches: HistoricalImportBatch.where(id: HistoricalPaycheck.where(company_id: company.id, pay_date: range).select(:historical_import_batch_id)).order(:id).map(&:attributes),
      bridges: HistoricalYtdBridge.where(company_id: company.id, historical_import_batch_id: HistoricalPaycheck.where(company_id: company.id, pay_date: range).select(:historical_import_batch_id)).order(:id).map(&:attributes),
      balances: HistoricalEmployeeYtdBalance.where(company_id: company.id, tax_year: year).order(:id).map(&:attributes),
      onboardings: PriorProviderHistoryOnboarding.where(company_id: company.id, tax_year: year).order(:id).map(&:attributes),
      filing: company.payroll_filing_responsibilities.for_year(year).order(:id).map(&:attributes)
    }
  end
end

RSpec.configure do |config|
  config.include RegisterImportHelpers
end
