# frozen_string_literal: true

require "tempfile"

module DemoCompany
  # A dedicated new-shape demo company for register import across tax years
  # (M4.5 #818 J3.1), separate from the Harbor Finch fixtures. Its 2025
  # history from a previous provider is recorded and activated through the
  # real prior-provider services, paid through June 30, 2025, with takeover on
  # July 1, 2025 and no native payroll in 2026. payroll.register_import is
  # turned on for this company only, through the audited demo activation path.
  #
  # Uses the historical 2025 Social Security wage base
  # (AnnualTaxConfig::HISTORICAL_SS_WAGE_BASES) and writes no AnnualTaxConfig
  # or tax table rows. Safe to run again: each step is skipped once done.
  class MultiYearHistory
    class Refused < StandardError; end

    Result = Data.define(:company, :onboarding, :company_created, :switch_turned_on, :history_recorded)

    FIXTURE_KEY = "register-import-multi-year"
    NAME = "Lantern Reef Bakery"
    TAX_YEAR = 2025
    TAKEOVER_ON = Date.new(2025, 7, 1)
    PROVIDER_NAME = "Previous Payroll Provider (demo)"
    IDEMPOTENCY_KEY = "demo-register-import-2025"
    SWITCH_REASON = "Demo company setup: register import across tax years"
    # Distinct 64-bit advisory lock base (separate from the other DemoCompany bases).
    LOCK_KEY_BASE = 4_200_000_200_000_000_000

    # 07 EIN prefix is never issued; 900-area SSNs are never issued; 555-01xx
    # phone numbers are reserved for fiction; .example never delivers.
    PROFILE = {
      ein: "07-2026201", address_line1: "404 Lantern Reef Road", city: "Hagåtña", state: "GU", zip: "96910",
      phone: "(671) 555-0170", email: "office@lanternreef-demo.example", filing_contact_name: Roster::CLIENT_MANAGER_LABEL
    }.freeze

    # Annual salaries paid semimonthly. Employee 22's 2026 pay is the one that
    # crosses the Social Security and Additional Medicare thresholds in tests.
    PEOPLE = [
      { first: "Employee", last: "21", ssn: "900-02-2001", salary: 48_000, dob: Date.new(1990, 4, 2), hire_date: Date.new(2023, 3, 6) },
      { first: "Employee", last: "22", ssn: "900-02-2002", salary: 288_000, dob: Date.new(1984, 9, 17), hire_date: Date.new(2021, 1, 11) },
      { first: "Employee", last: "23", ssn: "900-02-2003", salary: 60_000, dob: Date.new(1997, 12, 1), hire_date: Date.new(2024, 8, 19) }
    ].freeze

    def initialize(organization:, actor:)
      @organization = organization
      @actor = actor
    end

    def call
      # It moves from a system scope (company setup) to this company's scope,
      # so it never runs inside another scope: fail fast before any read.
      if TenantScope.current
        raise TenantScope::ConflictingContextError, "Cannot change tenant scope inside an active scope"
      end

      with_organization_lock do
        company, created = system_scope do
          EnableFeatures.authorize_org_admin!(organization: organization, actor: actor)
          ensure_company!.tap do
            # A fresh actor, so memoized company access includes the new company.
            @actor = User.find(actor.id)
          end
        end
        company_scope(company) do
          demo!(company)
          employees = PEOPLE.map { |person| ensure_employee!(company, person) }
          switch_turned_on = ensure_switch!(company)
          onboarding, recorded = ensure_history!(company, employees)
          Result.new(company: company.reload, onboarding: onboarding, company_created: created,
            switch_turned_on: switch_turned_on, history_recorded: recorded)
        end
      end
    rescue EnableFeatures::Refused => error
      raise Refused, error.message
    end

    private

    attr_reader :organization, :actor

    def with_organization_lock(&)
      DedicatedAdvisoryLock.with_lock(LOCK_KEY_BASE + Integer(organization.id), wait_seconds: 0, &)
    rescue DedicatedAdvisoryLock::Unavailable
      raise Refused, "Another multi-year demo setup is in progress for this organization"
    end

    def system_scope(&)
      TenantScope.as_system(reason: "Set up the multi-year register import demo company", &)
    end

    def company_scope(company, &)
      TenantScope.with_company(company.id, &)
    end

    # Checked before the company's writes start, so only a new-shape demo
    # company is ever changed.
    def demo!(company)
      company.reload
      raise Refused, "Refusing to set up #{company.name}: it is not a new-shape demo company" unless company[:demo] == true && !company.legacy_demo? && !company.practice_copy?
    end

    def find_company
      Company.where(organization_id: organization.id).where("test_workspace_manifest ->> 'demo_fixture_key' = ?", FIXTURE_KEY).first
    end

    def ensure_company!
      if (company = find_company)
        demo!(company)
        Entitlements.ensure!(company, actor: actor, addon_module_keys: [ PlatformModuleCatalog.owning_module(ModuleSwitch::REGISTER_IMPORT_KEY) ])
        return [ company, false ]
      end

      # The organization advisory lock serializes this setup; the unique
      # fixture-key index refuses a demo company created another way meanwhile.
      company = Company.transaction do
        Company.create!(PROFILE.merge(
          organization: organization, name: NAME, pay_frequency: "semimonthly", active: true,
          demo: true, payroll_environment: "live", historical_payroll_enabled: true,
          test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => FIXTURE_KEY },
          auto_create_fit_check: false, check_stock_type: "top_check", check_offset_x: 0.0, check_offset_y: 0.0,
          next_check_number: 1001, created_by: actor
        )).tap do |created|
          AuditLog.record!(user: actor, organization_id: organization.id, company_id: created.id, action: "companies#create",
            record_type: "Company", record_id: created.id, subject_name: created.name, metadata: {})
        end
      end
      Entitlements.ensure!(company, actor: actor, addon_module_keys: [ PlatformModuleCatalog.owning_module(ModuleSwitch::REGISTER_IMPORT_KEY) ])
      [ company, true ]
    end

    def ensure_employee!(company, person)
      last_four = person[:ssn].last(4)
      existing = company.employees.where(first_name: person[:first], last_name: person[:last]).detect { |employee| employee.ssn_last_four == last_four }
      return existing if existing

      department = Department.find_or_create_by!(company: company, name: "Bakery")
      ApplicationRecord.transaction do
        Employee.create!(
          company: company, department: department, first_name: person[:first], last_name: person[:last],
          email: nil, ssn_encrypted: person[:ssn], employment_type: "salary", salary_type: "annual",
          pay_rate: person[:salary], pay_frequency: "semimonthly", status: "active", filing_status: "single", allowances: 0,
          w4_effective_on: person[:hire_date], hire_date: person[:hire_date], date_of_birth: person[:dob],
          payment_delivery_method: "paper_check", address_line1: "#{person[:last]} Lantern Reef Lane",
          city: Roster::EMPLOYEE_CITY, state: Roster::EMPLOYEE_STATE, zip: Roster::EMPLOYEE_ZIP
        ).tap do |employee|
          EmployeeW4ElectionChangeService.new(
            employee: employee,
            attributes: EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) },
            actor: actor, source: "employee_creation", reason: "Initial W-4 election"
          ).call!
        end
      end
    end

    def ensure_switch!(company)
      return false if ModuleSwitch.on?(company, ModuleSwitch::REGISTER_IMPORT_KEY)

      latest = CompanyModuleSwitch.where(company_id: company.id, key: ModuleSwitch::REGISTER_IMPORT_KEY).order(id: :desc).first
      ModuleSwitch.turn_on_for_demo!(company, ModuleSwitch::REGISTER_IMPORT_KEY, actor: actor, expected_id: latest&.id, reason: SWITCH_REASON)
      true
    end

    def ensure_history!(company, employees)
      onboarding = PriorProviderHistoryOnboarding.where(company_id: company.id, tax_year: TAX_YEAR).where.not(status: "reversed").first
      recorded = false
      unless onboarding
        payload = history_payload(employees)
        plan = PriorProviderHistory::Plan.new(company: company, payload: payload).call
        raise Refused, "The demo 2025 history does not reconcile: #{plan.errors.join('; ')}" unless plan.ready?

        onboarding = with_register_file do |file|
          PriorProviderHistory::Conversion.new(company: company, actor: actor, payload: payload, preview_digest: plan.digest,
            idempotency_key: IDEMPOTENCY_KEY, files: [ file ], acknowledgement: PriorProviderHistory::Conversion::ACKNOWLEDGEMENT,
            consume_draft: false).call
        end
        recorded = true
      end
      if onboarding.status == "converted"
        PriorProviderHistory::Activation.new(onboarding: onboarding, actor: actor,
          acknowledgement: PriorProviderHistory::Activation::ACKNOWLEDGEMENT).call
      end
      [ onboarding.reload, recorded ]
    end

    # Twelve semimonthly paydays, January 15 through June 30, 2025.
    def pay_dates
      (1..6).flat_map { |month| [ Date.new(TAX_YEAR, month, 15), Date.new(TAX_YEAR, month, -1) ] }
    end

    def history_payload(employees)
      periods = pay_dates.map do |pay_date|
        start_date = pay_date.day == 15 ? pay_date.beginning_of_month : Date.new(TAX_YEAR, pay_date.month, 16)
        paychecks = employees.zip(PEOPLE).map { |employee, person| paycheck(employee, person) }
        {
          "key" => "demo-provider-#{pay_date.iso8601}", "start_date" => start_date.iso8601, "end_date" => pay_date.iso8601,
          "pay_date" => pay_date.iso8601, "source_reference" => "Demo provider register #{pay_date.iso8601}, page 1",
          "register_totals" => PriorProviderHistory::Amounts.totals(paychecks).slice(*PriorProviderHistory::Amounts::REGISTER_FIELDS),
          "paychecks" => paychecks
        }
      end
      {
        "tax_year" => TAX_YEAR, "takeover_on" => TAKEOVER_ON.iso8601, "provider_name" => PROVIDER_NAME,
        "same_employer_confirmed" => true, "complete_history_confirmed" => true, "periods" => periods,
        "identities" => employees.to_h { |employee| [ employee.id.to_s, { "source_name" => employee.full_name, "ssn_last4" => employee.ssn_last_four } ] }
      }
    end

    # Every 2025 paycheck stays under the 2025 wage base ($176,100) and the
    # Additional Medicare threshold, so the annual bases reconcile exactly.
    def paycheck(employee, person)
      gross = (person[:salary].to_d / 24).round(2)
      fit = (gross * "0.12".to_d).round(2)
      ss = (gross * "0.062".to_d).round(2)
      medicare = (gross * "0.0145".to_d).round(2)
      amounts = PriorProviderHistory::Amounts::FIELDS.index_with { "0.0" }.merge(
        "gross_pay" => gross, "federal_income_tax" => fit, "social_security_tax" => ss, "medicare_tax" => medicare,
        "net_pay" => gross - fit - ss - medicare, "employer_social_security_tax" => ss, "employer_medicare_tax" => medicare,
        "fit_taxable_wages" => gross, "social_security_taxable_wages" => gross, "medicare_taxable_wages" => gross
      ).transform_values { |value| value.is_a?(String) ? value : value.to_s("F") }
      amounts.merge(
        "employee_id" => employee.id, "source_employee_name" => employee.full_name,
        "earnings_breakdown" => [ { "label" => "Salary", "amount" => amounts.fetch("gross_pay") } ],
        "pretax_deduction_breakdown" => [], "after_tax_deduction_breakdown" => [], "employer_contribution_breakdown" => []
      )
    end

    def with_register_file
      file = Tempfile.new([ "demo-provider-register", ".csv" ])
      file.write("Demo previous-provider paid register (fictional)\npay_date,employees\n")
      pay_dates.each { |pay_date| file.write("#{pay_date.iso8601},#{PEOPLE.size}\n") }
      file.flush
      yield ActionDispatch::Http::UploadedFile.new(tempfile: file, filename: "demo-provider-registers-2025.csv", type: "text/csv")
    ensure
      file&.close!
    end
  end
end
