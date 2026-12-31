# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "pathname"
require "prawn"
require "caxlsx"

class E2eReleaseFixture
  SYNTHETIC_ORGANIZATION_SLUG = "gate-0-synthetic-firm"
  SOURCE_SECRET = "gate0-fixture-secret-must-never-leak"

  class << self
    def seed!(output_path:)
      verify_safe_environment!
      verify_empty_application_data!
      verify_tax_configuration!

      fixture = ApplicationRecord.transaction do
        build_fixture
      end

      fixture.merge!(write_payroll_import_files!(output_path))
      write_fixture!(output_path, fixture)
      fixture
    end

    private

    def verify_safe_environment!
      return if Rails.env.test? && ENV["E2E_TEST_MODE"] == "true"

      raise "The Gate 0 E2E fixture may run only in Rails test with E2E_TEST_MODE=true"
    end

    def verify_empty_application_data!
      populated = {
        organizations: Organization.count,
        companies: Company.count,
        users: User.count,
        employees: Employee.count,
        pay_periods: PayPeriod.count
      }.reject { |_name, count| count.zero? }
      return if populated.empty?

      raise "Refusing to seed the Gate 0 E2E fixture into a populated database: #{populated.inspect}"
    end

    def verify_tax_configuration!
      return if AnnualTaxConfig.for_year(2026)&.config_for("single")

      raise "Seed the 2026 tax configuration before preparing the Gate 0 E2E fixture"
    end

    def build_fixture
      organization = Organization.create!(
        name: "Gate 0 Synthetic Firm",
        slug: SYNTHETIC_ORGANIZATION_SLUG,
        status: "active"
      )
      company = organization.companies.create!(
        name: "Synthetic Payroll Company",
        address_line1: "100 Test Avenue",
        city: "Hagåtña",
        state: "GU",
        zip: "96910",
        phone: "(671) 555-0100",
        email: "payroll-fixture@example.test",
        pay_frequency: "biweekly",
        ein: "00-0000001",
        historical_payroll_enabled: true,
        payroll_intake_source_types: [ "mosa_revel" ]
      )
      other_company = organization.companies.create!(
        name: "Synthetic Boundary Company",
        city: "Tamuning",
        state: "GU",
        zip: "96913",
        pay_frequency: "biweekly",
        ein: "00-0000002"
      )
      organization.update!(primary_company: company)

      admin = User.create!(
        organization: organization,
        company: company,
        email: "gate0-admin@example.test",
        name: "Gate 0 Admin",
        role: "org_admin",
        active: true
      )
      super_admin = User.create!(
        organization: organization,
        company: company,
        email: "gate0-super-admin@example.test",
        name: "Gate 0 Super Admin",
        role: "super_admin",
        active: true
      )
      client = User.create!(
        organization: organization,
        company: company,
        email: "gate0-client@example.test",
        name: "Gate 0 Client",
        role: "client",
        active: true
      )
      CompanyAssignment.create!(user: client, company: company)
      manager = User.create!(
        organization: organization,
        company: company,
        email: "gate0-manager@example.test",
        name: "Gate 0 Manager",
        role: "manager",
        active: true
      )
      CompanyAssignment.create!(user: manager, company: company)
      accountant = User.create!(
        organization: organization,
        company: company,
        email: "gate0-accountant@example.test",
        name: "Gate 0 Accountant",
        role: "accountant",
        active: true
      )
      CompanyAssignment.create!(user: accountant, company: company)
      inactive_user = User.create!(
        organization: organization,
        company: company,
        email: "gate0-inactive@example.test",
        name: "Gate 0 Inactive User",
        role: "accountant",
        active: false
      )

      workweek = CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: admin,
        confirmed_at: Time.utc(2026, 1, 1, 0, 0, 0),
        notes: "Synthetic Sunday workweek confirmed for Gate 0",
        effective_on: Date.new(2026, 1, 1)
      )
      pay_schedule = CompanyPaySchedule.create!(
        company: company,
        frequency: "biweekly",
        period_rule: "biweekly",
        pay_date_rule: "days_after_period_end",
        pay_date_offset_days: 6,
        period_start_weekday: 0,
        period_anchor_date: Date.new(2026, 1, 4),
        timezone: "Pacific/Guam",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: admin,
        confirmed_at: Time.utc(2026, 1, 1, 0, 0, 0),
        notes: "Synthetic biweekly schedule confirmed for Gate 0",
        effective_on: Date.new(2026, 1, 1)
      )

      department = Department.create!(company: company, name: "Synthetic Operations")
      other_department = Department.create!(company: other_company, name: "Boundary Operations")
      employee = create_employee!(
        company: company,
        department: department,
        first_name: "Avery",
        last_name: "Example",
        email: "avery@example.test",
        ssn: "900-00-0001",
        pay_rate: 22.50,
        hire_date: Date.new(2026, 1, 1)
      )
      client_employee = create_employee!(
        company: company,
        department: department,
        first_name: "Casey",
        last_name: "Fixture",
        email: "casey@example.test",
        ssn: "900-00-0002",
        pay_rate: 18.75,
        hire_date: Date.new(2027, 1, 1)
      )
      other_employee = create_employee!(
        company: other_company,
        department: other_department,
        first_name: "Jordan",
        last_name: "Boundary",
        email: "jordan@example.test",
        ssn: "900-00-0003",
        pay_rate: 19.25,
        hire_date: Date.new(2026, 1, 1)
      )
      other_employee.update!(
        configuration_source: "quickbooks_history",
        configuration_review_status: "needs_review",
        configuration_review_items: [ {
          "code" => "certify_employee_profile",
          "message" => "Confirm the successor employee profile against an authoritative current record before live payroll.",
          "fields" => %w[hire_date employment_type salary_type pay_rate],
          "requires_certification_evidence" => true
        } ]
      )
      EmployeeDocumentReadiness.seed_new_hire!(employee: employee, actor: admin)
      employee.employee_document_requirements.find_each do |requirement|
        EmployeeDocumentRequirementReviewService.new(
          requirement: requirement,
          actor: admin,
          attributes: {
            status: "waived",
            review_note: "Synthetic release fixture readiness reviewed",
            lock_version: requirement.lock_version
          }
        ).call!
      end

      bonus_alpha = create_employee!(
        company: company,
        department: department,
        first_name: "Bonus",
        last_name: "Alpha",
        email: "bonus-alpha@example.test",
        ssn: "900-00-0004",
        pay_rate: 10.00,
        hire_date: Date.new(2026, 1, 1),
        default_payroll_adjustments: existing_adjustments
      )
      bonus_beta = create_employee!(
        company: company,
        department: department,
        first_name: "Bonus",
        last_name: "Beta",
        email: "bonus-beta@example.test",
        ssn: "900-00-0005",
        pay_rate: 10.00,
        hire_date: Date.new(2026, 1, 1)
      )
      historical_hourly_contractor = create_employee!(
        company: company,
        department: department,
        first_name: "Historical",
        last_name: "Contractor",
        email: "historical-contractor@example.test",
        ssn: "900-00-0006",
        pay_rate: 25.00,
        hire_date: Date.new(2026, 1, 1),
        employment_type: "contractor",
        contractor_type: "individual",
        contractor_pay_type: "hourly"
      )
      reference_hourly_contractor = create_employee!(
        company: company,
        department: department,
        first_name: "Reference",
        last_name: "Contractor",
        email: "reference-contractor@example.test",
        ssn: "900-00-0007",
        pay_rate: 25.00,
        hire_date: Date.new(2026, 1, 1),
        employment_type: "contractor",
        contractor_type: "individual",
        contractor_pay_type: "hourly"
      )
      register_reconciliation_field = PayrollFieldDefinition.create!(
        company: company,
        name: "Fixture Employer Benefit",
        kind: "employer_contribution",
        tax_treatment: "employer_contribution",
        category: "benefit",
        amount_type: "fixed",
        show_in_payroll_grid: true,
        sort_order: 1
      )
      EmployeePayrollField.create!(
        employee: bonus_alpha,
        payroll_field_definition: register_reconciliation_field,
        amount: 12.34
      )
      EmployeePayrollField.create!(
        employee: bonus_beta,
        payroll_field_definition: register_reconciliation_field,
        amount: 23.45
      )
      [ bonus_alpha, bonus_beta, historical_hourly_contractor, reference_hourly_contractor ].each do |fixture_employee|
        fixture_employee.update!(status: "terminated", termination_date: Date.new(2026, 6, 5))
      end

      bonus_sync_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 5, 18),
        end_date: Date.new(2026, 5, 31),
        pay_date: Date.new(2026, 6, 4),
        notes: "Production-shaped recurring bonus synchronization scenario"
      )
      bonus_alpha_item = PayrollItem.create!(
        company: company,
        pay_period: bonus_sync_period,
        employee: bonus_alpha,
        employment_type: bonus_alpha.employment_type,
        pay_rate: bonus_alpha.pay_rate,
        hours_worked: 80,
        payroll_adjustments: bonus_alpha.default_payroll_adjustments,
        timekeeping_source: "manual"
      )
      bonus_beta_item = PayrollItem.create!(
        company: company,
        pay_period: bonus_sync_period,
        employee: bonus_beta,
        employment_type: bonus_beta.employment_type,
        pay_rate: bonus_beta.pay_rate,
        hours_worked: 80,
        payroll_adjustments: [],
        timekeeping_source: "manual"
      )
      historical_hourly_contractor_item = PayrollItem.create!(
        company: company,
        pay_period: bonus_sync_period,
        employee: historical_hourly_contractor,
        employment_type: historical_hourly_contractor.employment_type,
        pay_rate: historical_hourly_contractor.pay_rate,
        hours_worked: 4,
        timekeeping_source: "manual"
      )
      PayrollItem.create!(
        company: company,
        pay_period: bonus_sync_period,
        employee: reference_hourly_contractor,
        employment_type: reference_hourly_contractor.employment_type,
        pay_rate: reference_hourly_contractor.pay_rate,
        hours_worked: 5,
        timekeeping_source: "manual"
      )
      bonus_alpha.update!(
        default_payroll_adjustments: bonus_alpha.default_payroll_adjustments + [
          { "label" => "Bonus", "amount" => 1_234.56, "treatment" => "taxable_addition", "active" => true }
        ]
      )
      bonus_beta.update!(
        default_payroll_adjustments: [
          { "label" => "Bonus", "amount" => 876.54, "treatment" => "taxable_addition", "active" => true }
        ]
      )

      workflow_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 8, 2),
        end_date: Date.new(2026, 8, 15),
        pay_date: Date.new(2026, 8, 21),
        notes: "Gate 0 lifecycle scenario"
      )
      PayrollItem.create!(
        company: company,
        pay_period: workflow_period,
        employee: employee,
        employment_type: employee.employment_type,
        pay_rate: employee.pay_rate,
        hours_worked: 40,
        overtime_hours: 0,
        timekeeping_source: "manual"
      )

      # This browser scenario starts after a void. The request specs exercise
      # rollback authorization with locally signed claims.
      voided_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 4, 12),
        end_date: Date.new(2026, 4, 25),
        pay_date: Date.new(2026, 5, 1),
        notes: "Gate 0 correction navigation scenario"
      )
      # Seed post-rollback history. The navigation test has no payment to commit.
      voided_period.update_columns(status: "committed", correction_status: "voided",
        committed_at: Time.current, voided_at: Time.current, void_reason: "Synthetic correction navigation fixture")

      filter_race_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 7, 5),
        end_date: Date.new(2026, 7, 18),
        pay_date: Date.new(2026, 7, 24),
        notes: "Gate 0 pay-run filter race scenario"
      )

      mutation_race_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 6, 21),
        end_date: Date.new(2026, 7, 4),
        pay_date: Date.new(2026, 7, 10),
        notes: "Gate 0 pay-run mutation race scenario"
      )

      time_import_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 8, 16),
        end_date: Date.new(2026, 8, 29),
        pay_date: Date.new(2026, 9, 4),
        notes: "Gate 0 time-import scenario"
      )
      source = TimeTrackingSource.create!(
        company: company,
        name: "Unavailable Synthetic Source",
        source_type: "custom",
        base_url: "http://127.0.0.1:59999",
        shared_secret: SOURCE_SECRET,
        active: true
      )
      first_import = create_time_import!(
        pay_period: time_import_period,
        source: source,
        employee: employee,
        workweek: workweek,
        payload_key: "first"
      )
      retry_import = create_time_import!(
        pay_period: time_import_period,
        source: source,
        employee: employee,
        workweek: workweek,
        payload_key: "retry"
      )

      import_typo_employee = create_employee!(
        company: company,
        department: department,
        first_name: "Riley",
        last_name: "Marlowe",
        email: "riley@example.test",
        ssn: "900-00-0008",
        pay_rate: 19.25,
        hire_date: Date.new(2026, 8, 30)
      )
      safe_import_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 8, 30),
        end_date: Date.new(2026, 9, 12),
        pay_date: Date.new(2026, 9, 18),
        notes: "Gate 0 safe MoSa import scenario"
      )
      import_loan_type = DeductionType.create!(
        company: company,
        name: "Riley recurring repayment",
        category: "post_tax",
        sub_category: "loan",
        active: true
      )
      EmployeeLoan.create!(
        company: company,
        employee: import_typo_employee,
        deduction_type: import_loan_type,
        name: "Riley recurring repayment",
        tracking_mode: "recurring_no_balance",
        payment_amount: 123.50,
        first_deduction_date: safe_import_period.pay_date
      )
      import_typo_employee.employee_deductions.create!(
        deduction_type: import_loan_type,
        amount: 123.50,
        active: true
      )
      blocked_import_period = create_pay_period!(
        company: company,
        pay_schedule: pay_schedule,
        workweek: workweek,
        start_date: Date.new(2026, 9, 13),
        end_date: Date.new(2026, 9, 26),
        pay_date: Date.new(2026, 10, 2),
        notes: "Gate 0 unresolved MoSa import scenario"
      )

      historical_batch = HistoricalImportBatch.create!(
        company: company,
        source_label: "Synthetic QuickBooks 2025 history",
        bundle_digest: "gate0-quickbooks-history",
        importer_version: "quickbooks-online-payroll-v5",
        status: "locked",
        created_by: admin,
        locked_by: admin,
        locked_at: Time.utc(2026, 1, 2, 0, 0, 0),
        preview_summary: {
          "file_count" => 5,
          "worker_count" => 1,
          "period_count" => 1,
          "paycheck_count" => 1,
          "first_pay_date" => "2025-12-19",
          "last_pay_date" => "2025-12-19",
          "opening_summary_count" => 0,
          "check_number_count" => 1,
          "totals" => { "gross_pay" => "1800.00", "net_pay" => "1390.00" }
        },
        reconciliation_summary: {
          "passed" => true,
          "payroll_detail_rows" => 1,
          "matched_native_rows" => 1,
          "matched_summary_rows" => 1,
          "errors" => []
        }
      )
      historical_worker = HistoricalWorker.create!(
        historical_import_batch: historical_batch,
        company: company,
        employee: employee,
        external_key: "gate0-avery",
        source_name: "Example, Avery",
        normalized_name: "example avery",
        source_status: "active",
        mapping_status: "exact_match"
      )
      historical_period = HistoricalPayPeriod.create!(
        historical_import_batch: historical_batch,
        company: company,
        external_key: "gate0-2025-12-14",
        source_label: "Dec 1–14, 2025",
        start_date: Date.new(2025, 12, 1),
        end_date: Date.new(2025, 12, 14),
        pay_date: Date.new(2025, 12, 19),
        paycheck_count: 1,
        period_type: "regular",
        totals: { "gross_pay" => "1800.00", "net_pay" => "1390.00" }
      )
      historical_paycheck = HistoricalPaycheck.create!(
        historical_import_batch: historical_batch,
        historical_pay_period: historical_period,
        historical_worker: historical_worker,
        company: company,
        employee: employee,
        external_key: "gate0-check-2025-12-19-avery",
        source_employee_name: "Example, Avery",
        source_row_number: 1,
        source_status: "paid",
        reconciliation_status: "matched",
        period_start: historical_period.start_date,
        period_end: historical_period.end_date,
        pay_date: historical_period.pay_date,
        check_number: "QB-1201",
        payment_method: "check",
        hours_total: 80,
        gross_pay: 1800,
        adjusted_gross: 1800,
        employee_taxes: 310,
        federal_income_tax: 172.30,
        social_security_tax: 111.60,
        medicare_tax: 26.10,
        after_tax_deductions: 100,
        net_pay: 1390,
        employer_taxes: 137.70,
        total_payroll_cost: 1937.70
      )

      cutover_batch = HistoricalImportBatch.create!(
        company: other_company,
        source_label: "Synthetic cutover evidence",
        bundle_digest: "gate0-cutover-evidence",
        importer_version: "gate0-cutover-v1",
        status: "locked",
        created_by: admin,
        locked_by: admin,
        locked_at: Time.utc(2026, 8, 30, 0, 0, 0),
        preview_summary: {},
        reconciliation_summary: { "passed" => true }
      )
      PayrollGoLiveReview.create!(
        company: other_company,
        source_company: company,
        historical_import_batch: cutover_batch,
        created_by: admin,
        effective_on: Date.new(2026, 9, 1),
        plan_digest: "gate0-cutover-plan",
        status: "setup_applied",
        setup_applied_at: Time.utc(2026, 8, 30, 0, 0, 0),
        setup_applied_by: admin
      )

      AuditLog.record!(
        user: accountant,
        organization_id: organization.id,
        company_id: company.id,
        action: "pay_periods#created",
        record_type: "PayPeriod",
        record_id: bonus_sync_period.id,
        subject_name: "May 18 - 31, 2026"
      )

      delivery_fixture = build_payment_delivery_fixture!(organization, admin)
      {
        schema_version: 1,
        **delivery_fixture,
        raise_jobs: build_raise_jobs_fixture!(organization),
        organization_id: organization.id,
        company_id: company.id,
        other_company_id: other_company.id,
        admin_email: admin.email,
        super_admin_email: super_admin.email,
        manager_email: manager.email,
        accountant_email: accountant.email,
        client_email: client.email,
        inactive_user_email: inactive_user.email,
        employee_id: employee.id,
        client_employee_id: client_employee.id,
        other_employee_id: other_employee.id,
        historical_import_batch_id: historical_batch.id,
        historical_pay_period_id: historical_period.id,
        historical_paycheck_id: historical_paycheck.id,
        bonus_sync_pay_period_id: bonus_sync_period.id,
        bonus_alpha_employee_id: bonus_alpha.id,
        bonus_alpha_payroll_item_id: bonus_alpha_item.id,
        bonus_beta_employee_id: bonus_beta.id,
        bonus_beta_payroll_item_id: bonus_beta_item.id,
        historical_hourly_contractor_employee_id: historical_hourly_contractor.id,
        historical_hourly_contractor_payroll_item_id: historical_hourly_contractor_item.id,
        register_reconciliation_field_name: register_reconciliation_field.name,
        register_reconciliation_field_total: 35.79,
        workflow_pay_period_id: workflow_period.id,
        voided_pay_period_id: voided_period.id,
        workflow_payroll_item_id: workflow_period.payroll_items.find_by!(employee: employee).id,
        filter_race_pay_period_id: filter_race_period.id,
        mutation_race_pay_period_id: mutation_race_period.id,
        time_import_pay_period_id: time_import_period.id,
        time_tracking_source_id: source.id,
        first_time_import_id: first_import.id,
        retry_time_import_id: retry_import.id,
        safe_payroll_import_period_id: safe_import_period.id,
        blocked_payroll_import_period_id: blocked_import_period.id,
        import_typo_employee_id: import_typo_employee.id,
        import_typo_employee_rate: import_typo_employee.pay_rate.to_f,
        original_client_pay_rate: client_employee.pay_rate.to_f,
        original_client_ssn_last_four: client_employee.ssn_last_four
      }
    end

    def build_raise_jobs_fixture!(organization)
      company = organization.companies.create!(name: "Synthetic Lantern Kitchen", ein: "00-0000043", pay_frequency: "biweekly")
      department = company.departments.create!(name: "Kitchen")
      client = User.create!(organization: organization, company: company, name: "Lantern Manager", email: "gate0-raise@example.test",
        role: "client", client_access_level: "manager", active: true)
      CompanyAssignment.create!(user: client, company: company)
      employee = create_employee!(company: company, department: department, first_name: "Rowan", last_name: "Fixture",
        email: "gate0-raise-worker@example.test", ssn: "000-00-0043", pay_rate: 15, hire_date: Date.new(2026, 1, 5))
      employee.employee_wage_rates.create!(label: "Hourly rate", rate: 15, is_primary: true)
      joint = employee.employee_wage_rates.create!(label: "Joint", rate: 15)
      vacation = employee.employee_wage_rates.create!(label: "Vacation", rate: 15)
      employee.employee_wage_rates.create!(label: "Delivery", rate: 20)
      period = company.pay_periods.create!(start_date: Date.new(2026, 12, 15), end_date: Date.new(2026, 12, 28),
        pay_date: Date.new(2026, 12, 31), status: "draft", cycle: "regular")

      { company_id: company.id, client_email: client.email, worker_id: employee.id, joint_id: joint.id,
        vacation_id: vacation.id, period_id: period.id }
    end

    def build_payment_delivery_fixture!(organization, admin)
      company = organization.companies.create!(name: "Synthetic Payment Delivery", ein: "00-0000042", pay_frequency: "biweekly", next_check_number: 9200)
      department = company.departments.create!(name: "Synthetic Operations")
      period = company.pay_periods.create!(start_date: Date.new(2026, 9, 21), end_date: Date.new(2026, 10, 4),
        pay_date: Date.new(2026, 10, 8), status: "committed", cycle: "regular", committed_at: Time.current)
      records = [
        [ "Zero", "Earnings", 200, 0, "paper_check", nil, false ],
        [ "Delivery", "Paper", 600, 500, "paper_check", "9100", false ],
        [ "Printed", "Desktop", 600, 500, "paper_check", "9101", true ],
        [ "Printed", "Mobile", 600, 500, "paper_check", "9102", true ],
        [ "Zero", "Deposit", 200, 0, "direct_deposit", nil, false ]
      ].each_with_index.map do |values, index|
        first, last, gross, net, method, number, printed = values
        employee = create_employee!(company: company, department: department, first_name: first, last_name: last,
          email: "delivery-#{index}@example.test", ssn: format("900-00-%04d", 4200 + index), pay_rate: 10, hire_date: Date.new(2026, 9, 1))
        employee.update!(payment_delivery_method: method)
        item = period.payroll_items.create!(company: company, employee: employee, employment_type: "hourly", pay_rate: 10,
          hours_worked: gross / 10, gross_pay: gross, net_pay: net, total_deductions: gross - net,
          withholding_tax: net.zero? ? 0 : 54.1, social_security_tax: net.zero? ? 12.4 : 37.2,
          medicare_tax: net.zero? ? 2.9 : 8.7, loan_deduction: net.zero? ? 184.7 : 0, loan_payment: net.zero? ? 184.7 : 0,
          payment_delivery_method: method, check_number: number, check_printed_at: printed ? Time.current : nil, check_print_count: printed ? 1 : 0)
        item.check_events.create!(user: admin, event_type: "printed", check_number: number, reason: "Synthetic printed check awaiting delivery") if printed
        { employee_id: employee.id, item_id: item.id }
      end
      { delivery_company_id: company.id, delivery_pay_period_id: period.id, delivery_zero_item_id: records[0][:item_id],
        delivery_zero_employee_id: records[0][:employee_id], delivery_paper_item_id: records[1][:item_id],
        delivery_desktop_item_id: records[2][:item_id], delivery_desktop_employee_id: records[2][:employee_id],
        delivery_mobile_item_id: records[3][:item_id], delivery_mobile_employee_id: records[3][:employee_id] }
    end

    def create_employee!(company:, department:, first_name:, last_name:, email:, ssn:, pay_rate:, hire_date:, default_payroll_adjustments: [], employment_type: "hourly", contractor_type: nil, contractor_pay_type: nil)
      employee = Employee.create!(
        company: company,
        department: department,
        first_name: first_name,
        last_name: last_name,
        email: email,
        ssn_encrypted: ssn,
        employment_type: employment_type,
        contractor_type: contractor_type,
        contractor_pay_type: contractor_pay_type,
        pay_rate: pay_rate,
        pay_frequency: "biweekly",
        status: "active",
        filing_status: "single",
        allowances: 0,
        w4_effective_on: employment_type == "contractor" ? nil : hire_date,
        hire_date: hire_date,
        address_line1: "100 Test Avenue",
        city: "Hagåtña",
        state: "GU",
        zip: "96910",
        default_payroll_adjustments: default_payroll_adjustments
      )

      unless employee.contractor?
        EmployeeW4ElectionChangeService.new(
          employee: employee,
          attributes: EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) },
          actor: nil,
          source: "employee_creation",
          reason: "Initial W-4 election for the synthetic release fixture"
        ).call!
      end

      employee
    end

    def existing_adjustments
      [
        { "label" => "Fixture reimbursement A", "amount" => 111.11, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement B", "amount" => 222.22, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement C", "amount" => 33.33, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement D", "amount" => 44.44, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement E", "amount" => 55.55, "treatment" => "non_taxable_addition", "active" => true }
      ]
    end

    def create_pay_period!(company:, pay_schedule:, workweek:, start_date:, end_date:, pay_date:, notes:)
      PayPeriod.create!(
        company: company,
        company_pay_schedule: pay_schedule,
        company_workweek: workweek,
        start_date: start_date,
        end_date: end_date,
        pay_date: pay_date,
        status: "draft",
        notes: notes,
        run_purpose: "regular",
        run_purpose_source: "operator_selected",
        includes_base_salary: true
      )
    end

    def create_time_import!(pay_period:, source:, employee:, workweek:, payload_key:)
      TimeTrackingImport.create!(
        pay_period: pay_period,
        time_tracking_source: source,
        start_date: pay_period.start_date,
        end_date: pay_period.end_date,
        fetch_start_date: pay_period.start_date,
        fetch_end_date: pay_period.end_date,
        source_payload_hash: Digest::SHA256.hexdigest("gate-0-#{payload_key}"),
        raw_payload: { "fixture" => payload_key },
        processed_payload: {
          "schema_version" => "1.0",
          "validation_version" => "time_summary_v1",
          "start_date" => pay_period.start_date.iso8601,
          "end_date" => pay_period.end_date.iso8601,
          "legal_workweek" => {
            "company_workweek_id" => workweek.id,
            "starts_on_weekday" => workweek.starts_on_weekday,
            "starts_at_minutes" => workweek.starts_at_minutes,
            "timezone" => workweek.timezone
          },
          "rows" => [
            {
              "source_user_id" => "synthetic-worker-1",
              "source_email" => "avery@example.test",
              "source_display_name" => "Avery Example",
              "employee_id" => employee.id,
              "regular_hours" => 76.0,
              "overtime_hours" => 4.0,
              "warnings" => []
            }
          ]
        }
      )
    end

    def write_fixture!(output_path, fixture)
      path = Pathname(output_path)
      FileUtils.mkdir_p(path.dirname)
      path.write(JSON.pretty_generate(fixture))
    end

    def write_payroll_import_files!(output_path)
      directory = Pathname(output_path).dirname.join("payroll-import")
      FileUtils.mkdir_p(directory)

      safe_pdf = directory.join("revel-hours-with-reviewed-typo.pdf")
      blocked_pdf = directory.join("revel-hours-with-unmatched-worker.pdf")
      safe_workbook = directory.join("tips-and-deductions-with-reviewed-typo.xlsx")
      blocked_workbook = directory.join("tips-and-deductions-with-unmatched-worker.xlsx")

      write_revel_pdf!(
        safe_pdf,
        [
          { name: "Example, Avery", regular_hours: 40.0, overtime_hours: 2.0, source_pay: 9_999.99 },
          { name: "Malrowe, Riley", regular_hours: 37.5, overtime_hours: 0.0, source_pay: 8_888.88 }
        ],
        period_start: Date.new(2026, 8, 30),
        period_end: Date.new(2026, 9, 12)
      )
      write_revel_pdf!(
        blocked_pdf,
        [ { name: "Unknown, Worker", regular_hours: 40.0, overtime_hours: 0.0, source_pay: 7_777.77 } ],
        period_start: Date.new(2026, 9, 13),
        period_end: Date.new(2026, 9, 26)
      )
      write_payroll_workbook!(
        safe_workbook,
        [
          { last_name: "Example", first_name: "Avery", tips: 25.50, deduction: 0.0 },
          { last_name: "Malrowe", first_name: "Riley", tips: 117.50, deduction: 123.50 }
        ],
        period_end: Date.new(2026, 9, 12),
        pay_date: Date.new(2026, 9, 18)
      )
      write_payroll_workbook!(
        blocked_workbook,
        [ { last_name: "Unknown", first_name: "Worker", tips: 50.0, deduction: 25.0 } ],
        period_end: Date.new(2026, 9, 26),
        pay_date: Date.new(2026, 10, 2)
      )

      {
        safe_payroll_import_pdf_path: safe_pdf.to_s,
        safe_payroll_import_workbook_path: safe_workbook.to_s,
        blocked_payroll_import_pdf_path: blocked_pdf.to_s,
        blocked_payroll_import_workbook_path: blocked_workbook.to_s
      }
    end

    def write_revel_pdf!(path, rows, period_start:, period_end:)
      header = [
        "Employee", "Role", "Ext. ID", "Wage", "Regular h.", "Overtime h.", "Doubletime h.",
        "Regular", "Overtime", "Doubletime", "Total Hours", "Total", "Fees"
      ].map { |value| value.ljust(20) }
      header[0] = "Employee".ljust(40)

      Prawn::Document.generate(path.to_s, page_size: [ 1_000, 700 ], margin: 20) do |pdf|
        pdf.font("Courier")
        pdf.text("Synthetic payroll fixture — source pay is intentionally wrong", size: 6)
        pdf.text("Payroll period: #{period_start.iso8601} to #{period_end.iso8601}", size: 6)
        pdf.move_down(4)
        pdf.text(header.join, size: 4)
        rows.each do |row|
          regular_hours = row.fetch(:regular_hours)
          overtime_hours = row.fetch(:overtime_hours)
          source_pay = row.fetch(:source_pay)
          fields = [
            row.fetch(:name).ljust(40),
            "-".ljust(20),
            "-".ljust(20),
            "999.99".rjust(15).ljust(20),
            format("%.2f", regular_hours).rjust(15).ljust(20),
            format("%.2f", overtime_hours).rjust(15).ljust(20),
            "-".ljust(20),
            format("%.2f", source_pay).rjust(15).ljust(20),
            "0.00".rjust(15).ljust(20),
            "-".ljust(20),
            format("%.2f", regular_hours + overtime_hours).rjust(15).ljust(20),
            format("%.2f", source_pay).rjust(15).ljust(20),
            "-".ljust(20)
          ]
          pdf.text(fields.join, size: 4)
        end
      end
    end

    def write_payroll_workbook!(path, rows, period_end:, pay_date:)
      package = Axlsx::Package.new
      workbook = package.workbook

      workbook.add_worksheet(name: "TIPS - FOH") do |sheet|
        sheet.add_row([])
        sheet.add_row([ "PAY PERIOD ENDING", nil, nil, nil, nil, period_end ])
        sheet.add_row([ "PAY DAY", nil, nil, nil, nil, pay_date ])
        sheet.add_row([ nil, nil, "Last Name", "First Name", nil, "Tip Amount" ])
        rows.each do |row|
          sheet.add_row([ nil, nil, row.fetch(:last_name), row.fetch(:first_name), nil, row.fetch(:tips) ])
        end
      end
      workbook.add_worksheet(name: "LOANS (NO INSTALLMENTS)") do |sheet|
        sheet.add_row([])
        sheet.add_row([ "PAY PERIOD ENDING", nil, nil, nil, nil, period_end ])
        sheet.add_row([ "PAY DAY", nil, nil, nil, nil, pay_date ])
        sheet.add_row([ nil, nil, "Last Name", "First Name", nil, "Deduction" ])
        rows.each do |row|
          next if row.fetch(:deduction).zero?

          sheet.add_row([ nil, nil, row.fetch(:last_name), row.fetch(:first_name), nil, row.fetch(:deduction) ])
        end
      end

      package.serialize(path.to_s)
    end
  end
end
