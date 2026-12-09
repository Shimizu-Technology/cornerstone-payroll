# frozen_string_literal: true

module PriorProviderHistory
  # Which payroll a prior-provider lifecycle step may see. Under
  # payroll.register_import, and for any history recorded with the
  # admin-activation binding, each step works only in its own tax year (the pay
  # date's year): other years' runs, YTD totals, history and bridges never
  # block it and are never changed. Without the switch a client recording
  # history must have no payroll or history in any other year.
  module TaxYearScope
    SWITCH_KEY = ModuleSwitch::REGISTER_IMPORT_KEY
    CROSS_YEAR_OFF_ERROR = "This client already has payroll or history in another tax year. " \
      "Turn on Register import across tax years to record history for a second year"

    module_function

    def year_range(tax_year)
      Date.new(tax_year, 1, 1)..Date.new(tax_year, 12, 31)
    end

    def switch_on?(company)
      ModuleSwitch.on?(company, SWITCH_KEY)
    end

    # Whether the switch is open, from ModuleSwitch.with_open_locks' result.
    def switch_open?(locks)
      locks.fetch(:activations).key?(SWITCH_KEY)
    end

    # Payroll runs, YTD totals, recorded or imported history, or onboardings
    # dated in any tax year other than tax_year.
    def other_year_activity?(company, tax_year)
      range = year_range(tax_year)
      company.pay_periods.where.not(pay_date: range).exists? ||
        HistoricalPaycheck.joins(:historical_import_batch).where(company_id: company.id).where.not(pay_date: range)
          .where.not(historical_import_batches: { status: %w[failed reversed] }).exists? ||
        PriorProviderHistoryOnboarding.where(company_id: company.id).where.not(tax_year: tax_year).where.not(status: "reversed").exists? ||
        EmployeeYtdTotal.where(employee_id: company.employees.select(:id)).where.not(year: tax_year).exists? ||
        CompanyYtdTotal.where(company_id: company.id).where.not(year: tax_year).exists?
    end

    # Refuses a cross-year start (draft, confirmation or recording) while the
    # switch is off.
    def ensure_cross_year_allowed!(company, tax_year, switch_on:)
      raise ArgumentError, CROSS_YEAR_OFF_ERROR if !switch_on && other_year_activity?(company, tax_year)
    end

    # Activation and reversal stay year-scoped for bound history even after
    # the switch is turned off.
    def scoped?(onboarding, switch_on:)
      onboarding.requires_admin_activation? || switch_on
    end
  end
end
