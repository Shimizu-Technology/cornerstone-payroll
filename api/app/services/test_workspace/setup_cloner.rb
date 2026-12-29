# frozen_string_literal: true

module TestWorkspace
  class SetupCloner
    def initialize(source_company:, target_company:, actor:, employee_lineage: false, loan_balance_on: nil)
      @source_company = source_company
      @target_company = target_company
      @actor = actor
      @employee_lineage = employee_lineage
      @loan_balance_on = loan_balance_on
    end

    def call
      validate!

      department_map = copy_collection(source_company.departments, Department, company: target_company)
      role_map = copy_collection(source_company.company_job_roles, CompanyJobRole, company: target_company)
      deduction_type_map = copy_collection(source_company.deduction_types, DeductionType, company: target_company)
      pay_schedule_map = copy_collection(
        source_company.company_pay_schedules,
        CompanyPaySchedule,
        company: target_company
      )
      workweek_map = copy_collection(
        source_company.company_workweeks,
        CompanyWorkweek,
        company: target_company
      )
      operating_profile_map = copy_operating_profiles!
      copy_collection(source_company.pay_component_tax_rules, PayComponentTaxRule, company: target_company)

      employee_map = copy_employees!(department_map, role_map)
      field_definition_map = copy_payroll_field_definitions!(employee_map)
      copy_employee_setup!(employee_map, deduction_type_map)
      loan_map = copy_loans!(employee_map, deduction_type_map)
      copy_payroll_fields!(employee_map, field_definition_map, loan_map)

      {
        employees: employee_map,
        departments: department_map,
        deduction_types: deduction_type_map,
        payroll_field_definitions: field_definition_map,
        pay_schedules: pay_schedule_map,
        workweeks: workweek_map,
        operating_profiles: operating_profile_map,
        loans: loan_map
      }
    end

    private

    attr_reader :source_company, :target_company, :actor, :employee_lineage, :loan_balance_on

    def validate!
      raise ArgumentError, "Demo companies are provisioned from their own fixture, never copied from a client" if target_company.demo?
      raise ArgumentError, "Target must be a test workspace" unless target_company.test_workspace?
      raise ArgumentError, "Test workspace source changed" unless target_company.migration_source_company_id == source_company.id
      raise ArgumentError, "Source and test workspace must belong to the same organization" unless target_company.organization_id == source_company.organization_id
      raise ArgumentError, "Actor no longer belongs to this organization" unless actor.organization_id == target_company.organization_id
    end

    def copy_employees!(department_map, role_map)
      employee_map = {}
      flagged_emails = target_company.backup_snapshot? ? nil : EmployeeContactValidator.marked_placeholder_emails(organization_id: target_company.organization_id)
      source_company.employees.order(:id).each do |source|
        contact_overrides = if target_company.backup_snapshot?
          {}
        else
          sanitized_clone_contact_attributes(source, flagged_emails: flagged_emails)
        end

        employee_map[source.id] = copy_record!(
          source,
          company: target_company,
          department: source.department_id && department_map.fetch(source.department_id),
          company_job_role: source.company_job_role_id && role_map.fetch(source.company_job_role_id),
          previous_employee_id: nil,
          portal_pending_approval: false,
          test_workspace_source_employee: employee_lineage ? source : nil,
          created_by: actor,
          skip_initial_compensation_history: true,
          **contact_overrides
        )
      end

      source_company.employees.where.not(previous_employee_id: nil).find_each do |source|
        employee_map.fetch(source.id).update!(previous_employee: employee_map.fetch(source.previous_employee_id))
      end

      source_company.employees.order(:id).each do |source|
        employee_map.fetch(source.id).update_columns(
          configuration_source: source.configuration_source,
          configuration_review_status: source.configuration_review_status,
          configuration_review_items: source.configuration_review_items,
          updated_at: Time.current
        )
      end
      employee_map
    end

    def sanitized_clone_contact_attributes(source, flagged_emails:)
      raw_email = source.email.presence
      raw_phone = source.phone.presence
      email = raw_email
      phone = raw_phone

      if raw_email.present? || raw_phone.present?
        candidate = Employee.new(
          company: target_company,
          first_name: source.first_name,
          last_name: source.last_name
        )
        result = EmployeeContactValidator.call(
          employee: candidate,
          company: target_company,
          email: raw_email.present? ? raw_email : :unchanged,
          phone: raw_phone.present? ? raw_phone : :unchanged,
          actor: nil,
          source: "import",
          flagged_emails: flagged_emails
        )
        email = result.errors[:email].present? ? nil : result.normalized_email if raw_email.present?
        phone = result.errors[:phone].present? ? nil : result.normalized_phone if raw_phone.present?
      end

      {
        email: email,
        phone: phone,
        email_verified_at: nil,
        phone_confirmed_by_employee_at: nil
      }
    end

    def copy_employee_setup!(employee_map, deduction_type_map)
      source_company.employees.order(:id).each do |source|
        target = employee_map.fetch(source.id)
        EmployeeCompensationChangeService.copy_history!(source: source, target: target, actor: actor) do
          copy_collection(source.employee_wage_rates, EmployeeWageRate, employee: target)
        end
        copy_collection(source.employee_w4_elections, EmployeeW4Election, company: target_company, employee: target)
        copy_collection(source.employee_work_profiles, EmployeeWorkProfile, company: target_company, employee: target)
        copy_collection(source.employee_status_events, EmployeeStatusEvent, company: target_company, employee: target)
        copy_collection(source.employee_tipped_occupations, EmployeeTippedOccupation, employee: target)
        copy_collection(
          source.employee_retirement_elections,
          EmployeeRetirementElection,
          company: target_company,
          employee: target,
          created_by: actor
        )
        EmployeeRetirementYearInputCopier.call(source: source, target: target, actor: actor, mode: :history)
        source.employee_deductions.order(:id).each do |deduction|
          copy_record!(
            deduction,
            employee: target,
            deduction_type: deduction_type_map.fetch(deduction.deduction_type_id)
          )
        end
      end
    end

    def copy_payroll_field_definitions!(employee_map)
      source_company.payroll_field_definitions.order(:id).each_with_object({}) do |source, result|
        result[source.id] = copy_record!(
          source,
          company: target_company,
          owner_employee: source.owner_employee_id && employee_map.fetch(source.owner_employee_id)
        )
      end
    end

    def copy_loans!(employee_map, deduction_type_map)
      loans = source_company.employee_loans.order(:id).to_a
      zero_payoff_dates = if loan_balance_on
        EmployeeLoan.undone_zero_payoff_dates(company: source_company, loan_ids: loans.map(&:id), as_of_date: loan_balance_on - 1)
      else
        {}
      end
      loans.each_with_object({}) do |loan, result|
        cutoff_attributes = loan_attributes_at_cutoff(loan, zero_payoff_dates[loan.id])
        result[loan.id] = copy_record!(
          loan,
          cutoff_attributes.merge(practice_schedule_attributes(loan)).merge(
            company: target_company,
            employee: employee_map.fetch(loan.employee_id),
            deduction_type: loan.deduction_type_id && deduction_type_map.fetch(loan.deduction_type_id),
            created_by: actor,
            stopped_by: cutoff_attributes.fetch(:stopped_at, loan.stopped_at).present? ? actor : nil
          )
        )
      end
    end

    PRACTICE_SCHEDULE_NOTE = "Practice copy: in the live client this loan deducts on the second payday of each month. " \
      "Scheduled loan deductions don't run in practice copies, so here it uses the every-payday schedule when the loan is eligible."

    # A switch is never on in a practice copy, so a scheduled loan there could
    # never calculate or be reset: copy it as every payday and say so in its
    # notes (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8, R2-B4). A sealed,
    # read-only backup snapshot never runs payroll and must match the live
    # client, so it keeps the schedule and notes (R3-S1). No schedule ledger
    # rows are copied either way.
    def practice_schedule_attributes(loan)
      return {} if target_company.backup_snapshot? || !LoanSchedules.applies?(loan)

      { deduction_schedule: LoanSchedules::EVERY_PAYDAY, notes: [ loan.notes.presence, PRACTICE_SCHEDULE_NOTE ].compact.join("\n\n") }
    end

    def loan_attributes_at_cutoff(loan, zero_payoff_date)
      return {} if loan_balance_on.blank?
      return { current_balance: 0, status: "paid_off", paid_off_date: zero_payoff_date } if zero_payoff_date

      stopped_after_cutoff = loan.stopped_at.present? && loan.stopped_at.to_date > loan_balance_on
      if loan.recurring_no_balance?
        return {} unless stopped_after_cutoff

        return { status: "active", stopped_at: nil, stopped_by_id: nil }
      end

      transaction = loan.loan_transactions
        .where("transaction_date < ?", loan_balance_on)
        .chronological.reverse_order
        .first
      balance = transaction&.balance_after || loan.opening_balance
      status = balance.to_d.zero? ? "paid_off" : loan.status
      status = "active" if status == "paid_off" && balance.to_d.positive?
      status = "active" if stopped_after_cutoff
      payoff_date = transaction.transaction_date if transaction&.balance_after&.zero?
      payoff_date ||= loan.paid_off_date if loan.paid_off_date && loan.paid_off_date < loan_balance_on
      balance_date = transaction&.transaction_date || loan.balance_as_of

      {
        current_balance: balance,
        balance_as_of: balance_date,
        first_deduction_date: loan.first_deduction_date && [ loan.first_deduction_date, balance_date ].compact.max,
        status: status,
        paid_off_date: status == "paid_off" ? payoff_date : nil,
        stopped_at: stopped_after_cutoff ? nil : loan.stopped_at,
        stopped_by_id: stopped_after_cutoff ? nil : loan.stopped_by_id
      }
    end

    def copy_payroll_fields!(employee_map, field_definition_map, loan_map)
      EmployeePayrollField.joins(:employee)
        .where(employees: { company_id: source_company.id })
        .order(:id)
        .each do |field|
          copy_record!(
            field,
            employee: employee_map.fetch(field.employee_id),
            payroll_field_definition: field_definition_map.fetch(field.payroll_field_definition_id),
            employee_loan: field.employee_loan_id && loan_map.fetch(field.employee_loan_id)
          )
        end
    end

    def copy_operating_profiles!
      existing = ClientOperatingProfile.where(company_id: target_company.id)
      if existing.exists?
        non_backfill_exists = existing.where(
          "reason IS DISTINCT FROM ? OR changed_by_id IS NOT NULL",
          ClientOperatingProfiles::LegacyProfileBuilder::BACKFILL_REASON
        ).exists?
        existing.delete_all unless non_backfill_exists
      end

      copy_collection(
        source_company.client_operating_profiles,
        ClientOperatingProfile,
        company: target_company,
        lock_version: 0
      )
    end

    def copy_collection(scope, target_class, **overrides)
      scope.order(:id).each_with_object({}) do |source, result|
        raise ArgumentError, "Unexpected test workspace source type" unless source.is_a?(target_class)

        result[source.id] = copy_record!(source, overrides)
      end
    end

    def copy_record!(source, overrides = {})
      attributes = if source.is_a?(EmployeeW4Election)
        source.setup_copy_attributes
      else
        source.attributes.except("id", "created_at", "updated_at")
      end
      attributes.delete("company_id") if source.is_a?(CompanyFromParent)
      source.class.create!(attributes.merge(overrides.stringify_keys))
    end
  end
end
