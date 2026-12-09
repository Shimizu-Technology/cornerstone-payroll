# frozen_string_literal: true

module MigrationPromotion
  class SetupSynchronizer
    EMPLOYEE_COLUMNS_EXCLUDED = %w[
      id company_id department_id company_job_role_id legacy_stub_regular_wage_label previous_employee_id test_workspace_source_employee_id created_at updated_at
      created_by_id email_verified_at phone_confirmed_by_employee_at
    ].freeze
    CONTACT_COLUMNS = %w[
      email phone address_line1 address_line2 city state zip contact_source
    ].freeze

    # w4_governs_from: the first promoted pay date. The rehearsal's W-4
    # elections must govern from then on; earlier dates pay nothing here.
    def initialize(rehearsal:, target_company:, actor:, mapping:, replace_contact_employee_ids: [],
      w4_governs_from: nil, w4_pay_dates: [], storage: nil, uploaded_keys: nil)
      @rehearsal = rehearsal
      @w4_governs_from = w4_governs_from&.to_date
      @w4_pay_dates = Array(w4_pay_dates).compact.map(&:to_date)
      @target_company = target_company
      @actor = actor
      @mapping = mapping
      @replace_contact_employee_ids = Array(replace_contact_employee_ids).filter_map { |id| Integer(id, exception: false) }.to_set
      @storage = storage
      @owns_uploaded_keys = uploaded_keys.nil?
      @uploaded_keys = uploaded_keys || []
    end

    def call
      clear_replaceable_setup!
      department_map = copy_collection(rehearsal.departments, Department, company: target_company)
      role_map = sync_roles!
      employee_map = sync_employees!(department_map, role_map)
      deduction_type_map = copy_collection(rehearsal.deduction_types, DeductionType, company: target_company)
      pay_schedule_map = copy_collection(rehearsal.company_pay_schedules, CompanyPaySchedule, company: target_company)
      workweek_map = copy_collection(rehearsal.company_workweeks, CompanyWorkweek, company: target_company)
      copy_collection(rehearsal.pay_component_tax_rules, PayComponentTaxRule, company: target_company)
      field_definition_map = copy_field_definitions!(employee_map)
      w4_maps = copy_employee_setup!(employee_map, deduction_type_map)
      loan_map = copy_loans!(employee_map, deduction_type_map)
      copy_payroll_fields!(employee_map, field_definition_map, loan_map)

      {
        employees: employee_map,
        departments: department_map,
        deduction_types: deduction_type_map,
        pay_schedules: pay_schedule_map,
        workweeks: workweek_map,
        payroll_field_definitions: field_definition_map,
        loans: loan_map
      }.merge(w4_maps)
    rescue StandardError
      if @owns_uploaded_keys && uploaded_keys.any? && !ApplicationRecord.connection.transaction_open?
        W4EvidencePromoter.cleanup_uncommitted_uploads!(
          company_id: target_company.id,
          keys: uploaded_keys,
          storage: storage
        )
      end
      raise
    end

    private

    attr_reader :rehearsal, :target_company, :actor, :mapping, :replace_contact_employee_ids, :w4_governs_from,
      :w4_pay_dates, :storage, :uploaded_keys

    def clear_replaceable_setup!
      # Company-scoped payroll fields, deductions, and loans must be replaced
      # across every identity. Other employee history is replaced only for the
      # mapped workforce so archived import identities retain their evidence.
      all_employee_ids = target_company.employees.select(:id)
      mapped_employee_ids = mapping.map.values.map(&:id)
      status_events = EmployeeStatusEvent.where(company_id: target_company.id, employee_id: mapped_employee_ids)
      status_event_ids = status_events.select(:id)
      if EmployeeI9Record.where(company_id: target_company.id, employment_event_id: status_event_ids).exists? ||
          NewHireReportSubmissionItem.where(company_id: target_company.id, employment_event_id: status_event_ids).exists?
        raise ArgumentError, "Setup cannot replace employee status history linked to paper I-9 or Guam new-hire records."
      end

      loan_ids = target_company.employee_loans.where(employee_id: all_employee_ids).select(:id)
      refuse_scheduled_loans!(loan_ids)
      LoanTransaction.where(employee_loan_id: loan_ids).delete_all
      EmployeePayrollField.where(employee_id: all_employee_ids).delete_all
      EmployeeDeduction.where(employee_id: all_employee_ids).delete_all
      EmployeeCompensationChangeService.purge_compensation_setup!(mapped_employee_ids)
      EmployeeWorkProfile.where(employee_id: mapped_employee_ids).delete_all
      status_events.delete_all
      EmployeeTippedOccupation.where(employee_id: mapped_employee_ids).delete_all
      EmployeeRetirementElection.where(employee_id: mapped_employee_ids).delete_all
      target_company.employee_loans.where(employee_id: all_employee_ids).delete_all

      target_company.employees.update_all(department_id: nil, updated_at: Time.current)
      target_company.employees.where(id: mapped_employee_ids).update_all(previous_employee_id: nil, updated_at: Time.current)
      target_company.payroll_field_definitions.delete_all
      target_company.deduction_types.delete_all
      target_company.pay_component_tax_rules.delete_all
      target_company.company_pay_schedules.delete_all
      target_company.company_workweeks.delete_all
      target_company.departments.delete_all
    end

    # docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8 (N3, R2-S5, R3-S1). The
    # rehearsal's copies are always every payday, so replacing a live loan that
    # deducts on a schedule, or has schedule history, would silently change it.
    def refuse_scheduled_loans!(loan_ids)
      if EmployeeLoanScheduleEntry.where(employee_loan_id: loan_ids).exists? ||
          PayrollItemLoanScheduleLine.where(employee_loan_id: loan_ids).exists?
        raise ArgumentError, "These loans have scheduled-deduction history and can't be replaced by a setup sync."
      end
      return unless EmployeeLoan.where(id: loan_ids).where.not(deduction_schedule: LoanSchedules::EVERY_PAYDAY).exists?

      raise ArgumentError, "These loans deduct on the second payday of each month and can't be replaced by a setup sync. " \
        "Switch them to every payday first."
    end

    def sync_roles!
      rehearsal.company_job_roles.order(:id).to_h do |source|
        role = target_company.company_job_roles.find_or_initialize_by(name: source.name)
        role.update!(source.slice("active", "occupation_code"))
        [ source.id, role ]
      end
    end

    def sync_employees!(department_map, role_map)
      employee_map = mapping.map.dup
      flagged_emails = EmployeeContactValidator.marked_placeholder_emails(organization_id: target_company.organization_id)
      rehearsal.employees.order(:id).each do |source|
        attributes = source.attributes.except(*EMPLOYEE_COLUMNS_EXCLUDED).merge(
          "company_id" => target_company.id,
          "department_id" => source.department_id && department_map.fetch(source.department_id).id,
          "company_job_role_id" => source.company_job_role_id && role_map.fetch(source.company_job_role_id).id,
          "previous_employee_id" => nil,
          "test_workspace_source_employee_id" => nil,
          "portal_pending_approval" => false
        )
        target = employee_map[source.id]
        if target
          if replace_contact_for?(source, target)
            apply_promoted_contact_attributes!(attributes, employee: target, flagged_emails: flagged_emails, strict: true)
          else
            attributes.except!(*CONTACT_COLUMNS)
          end
          target.allow_tax_classification_change = true
          # The rehearsal's compensation history replaces the target's below.
          EmployeeCompensationChangeService.writing_for(target.id) { target.update!(attributes) }
        else
          apply_promoted_contact_attributes!(attributes, employee: nil, flagged_emails: flagged_emails, strict: false)
          attributes["email_verified_at"] = nil
          attributes["phone_confirmed_by_employee_at"] = nil
          target = Employee.create!(attributes.merge("created_by" => actor, "skip_initial_compensation_history" => true))
          employee_map[source.id] = target
        end
      end

      rehearsal.employees.where.not(previous_employee_id: nil).find_each do |source|
        employee_map.fetch(source.id).update!(previous_employee: employee_map.fetch(source.previous_employee_id))
      end
      employee_map
    end

    def replace_contact_for?(source, target)
      replace_contact_employee_ids.include?(source.id) || replace_contact_employee_ids.include?(target.id)
    end

    def apply_promoted_contact_attributes!(attributes, employee:, flagged_emails:, strict:)
      raw_email = attributes["email"].presence
      raw_phone = attributes["phone"].presence
      email_unchanged = employee.present? &&
        EmployeeContactValidator.normalize_email(employee.email) == EmployeeContactValidator.normalize_email(raw_email)
      phone_unchanged = employee.present? && same_normalized_phone?(employee.phone, raw_phone)

      candidate = employee || Employee.new(
        company: target_company,
        first_name: attributes["first_name"],
        last_name: attributes["last_name"]
      )

      check_email = !email_unchanged && raw_email.present?
      check_phone = !phone_unchanged && raw_phone.present?

      if check_email || check_phone
        result = EmployeeContactValidator.call(
          employee: candidate,
          company: target_company,
          email: check_email ? raw_email : :unchanged,
          phone: check_phone ? raw_phone : :unchanged,
          actor: strict ? actor : nil,
          source: "import",
          flagged_emails: flagged_emails
        )
        if strict && !result.valid?
          result.apply_errors_to(candidate)
          raise ActiveRecord::RecordInvalid, candidate
        end

        if check_email
          attributes["email"] = result.errors[:email].present? ? nil : result.normalized_email
        end
        if check_phone
          attributes["phone"] = result.errors[:phone].present? ? nil : result.normalized_phone
        end
      end

      if email_unchanged
        attributes.delete("email")
      else
        attributes["email"] = nil if raw_email.blank?
        attributes["email_verified_at"] = nil
      end

      if phone_unchanged
        attributes.delete("phone")
      else
        attributes["phone"] = nil if raw_phone.blank?
        attributes["phone_confirmed_by_employee_at"] = nil
      end

      has_contact = EmployeeContactValidator::CONTACT_FIELDS.any? do |field|
        key = field.to_s
        value = attributes.key?(key) ? attributes[key] : employee&.public_send(field)
        value.present?
      end
      attributes["contact_source"] = has_contact ? "import" : nil
    end

    def same_normalized_phone?(current_phone, incoming_phone)
      return true if current_phone.blank? && incoming_phone.blank?
      return false if current_phone.blank? || incoming_phone.blank?

      normalized_incoming, error = EmployeeContactValidator.normalize_phone(incoming_phone)
      return false if error.present?

      normalized_current, = EmployeeContactValidator.normalize_phone(current_phone)
      (normalized_current || current_phone.to_s.strip) == normalized_incoming
    end

    # W-4 election history and compliance evidence are append-only, so the
    # rehearsal's evidence trail and elections are copied with remapped IDs
    # after the clean client's. From the first promoted pay date on, the newer
    # copies must govern every date the rehearsal's own elections do; verify
    # that before anything is paid.
    def copy_employee_setup!(employee_map, deduction_type_map)
      rehearsal.employees.order(:id).each do |source|
        target = employee_map.fetch(source.id)
        EmployeeCompensationChangeService.copy_history!(source: source, target: target, actor: actor) do
          copy_collection(source.employee_wage_rates, EmployeeWageRate, employee: target)
        end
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
        EmployeeRetirementYearInputCopier.call(source: source, target: target, actor: actor, mode: :latest_per_year)
        source.employee_deductions.order(:id).each do |deduction|
          copy_record!(
            deduction,
            employee: target,
            deduction_type: deduction_type_map.fetch(deduction.deduction_type_id)
          )
        end
      end

      w4_maps = W4EvidencePromoter.new(
        rehearsal: rehearsal,
        target_company: target_company,
        employee_map: employee_map,
        storage: storage
      ).promote!(uploaded_keys: uploaded_keys)

      rehearsal.employees.order(:id).each do |source|
        target = employee_map.fetch(source.id)
        verify_w4_elections_govern!(
          source,
          target,
          w4_maps.fetch(:w4_elections),
          w4_maps.fetch(:w4_withholding_letters)
        )
      end

      w4_maps
    end

    def verify_w4_elections_govern!(source, target, election_map, letter_map)
      source_elections = source.employee_w4_elections.to_a
      target_elections = target.employee_w4_elections.reload.to_a
      source_letters = source.employee_withholding_letters.to_a
      target_letters = target.employee_withholding_letters.reload.to_a
      rehire_dates = source.employee_status_events.where(HrEmploymentSpan::REHIRE_EVENT).pluck(:effective_date) +
        target.employee_status_events.reload.where(HrEmploymentSpan::REHIRE_EVENT).pluck(:effective_date)
      dates = (source_elections + target_elections).flat_map { |election| [ election.effective_on, election.w4_signed_on ] } +
        (source_letters + target_letters).map(&:effective_on) +
        rehire_dates +
        w4_pay_dates
      dates = dates.compact
      # The governing election changes only at election, letter, and >12-month
      # rehire lock-in expiration boundaries; include every promoted pay date too.
      if w4_governs_from
        dates = dates.select { |date| date >= w4_governs_from } + [ w4_governs_from ] + w4_pay_dates
      end
      dates = dates.uniq.sort
      dates.each do |date|
        source_governing = source.w4_election_on(date)
        target_governing = target.w4_election_on(date)
        next if governing_election_matches?(source_governing, target_governing, election_map, letter_map)

        raise ArgumentError, "#{target.full_name}'s clean-client W-4 election would still govern payroll paid on #{date.iso8601}. " \
          "Record the same W-4 in the rehearsal, then apply again."
      end
    end

    def governing_election_matches?(source_governing, target_governing, election_map, letter_map)
      return target_governing.nil? if source_governing.nil?
      return false if target_governing.nil?

      if source_governing.new_record? && source_governing.employee_withholding_letter_id.present?
        expected_letter = letter_map.fetch(source_governing.employee_withholding_letter_id)
        target_governing.new_record? && target_governing.employee_withholding_letter_id == expected_letter.id
      else
        target_governing == election_map.fetch(source_governing.id)
      end
    end

    def copy_field_definitions!(employee_map)
      rehearsal.payroll_field_definitions.order(:id).each_with_object({}) do |source, result|
        result[source.id] = copy_record!(
          source,
          company: target_company,
          owner_employee: source.owner_employee_id && employee_map.fetch(source.owner_employee_id)
        )
      end
    end

    def copy_loans!(employee_map, deduction_type_map)
      rehearsal.employee_loans.order(:id).each_with_object({}) do |source, result|
        result[source.id] = copy_record!(
          source,
          company: target_company,
          employee: employee_map.fetch(source.employee_id),
          deduction_type: source.deduction_type_id && deduction_type_map.fetch(source.deduction_type_id),
          created_by: actor,
          stopped_by: source.stopped_at.present? ? actor : nil
        )
      end
    end

    def copy_payroll_fields!(employee_map, field_definition_map, loan_map)
      EmployeePayrollField.joins(:employee)
        .where(employees: { company_id: rehearsal.id })
        .order(:id)
        .each do |source|
          copy_record!(
            source,
            employee: employee_map.fetch(source.employee_id),
            payroll_field_definition: field_definition_map.fetch(source.payroll_field_definition_id),
            employee_loan: source.employee_loan_id && loan_map.fetch(source.employee_loan_id)
          )
        end
    end

    def copy_collection(scope, target_class, **overrides)
      scope.order(:id).each_with_object({}) do |source, result|
        raise ArgumentError, "Unexpected rehearsal setup record" unless source.is_a?(target_class)

        result[source.id] = copy_record!(source, **overrides)
      end
    end

    def copy_record!(source, **overrides)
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
