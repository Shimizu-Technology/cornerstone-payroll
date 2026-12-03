# frozen_string_literal: true

class EmployeeDocumentReadiness
  class BlockedError < StandardError
    # Employees with missing new-hire documents, so staff can open each one.
    attr_reader :employees

    def initialize(message = nil, employees: [])
      @employees = employees
      super(message)
    end
  end

  DEFAULT_REQUIREMENTS = {
    "w2" => %w[identity_and_work_authorization withholding_election],
    "1099" => %w[contractor_tax_form]
  }.freeze

  # The explicit employee flag lets this gate fail closed for new hires without
  # retroactively blocking legacy and QuickBooks-cutover rosters at deployment.
  # Newly created client-managed hires (readiness_gate_enforced: true,
  # document_readiness_required: false) seed record-keeping rows with
  # required_for_payroll: false; staff-created hires and explicit staff opt-ins
  # keep document_readiness_required: true enforced in require_payroll_ready!.
  def self.seed_new_hire!(employee:, actor:)
    if employee.readiness_gate_enforced? && !employee.document_readiness_required?
      DEFAULT_REQUIREMENTS.fetch(employee.tax_classification).each do |requirement_type|
        employee.employee_document_requirements.create_or_find_by!(requirement_type: requirement_type) do |requirement|
          requirement.company = employee.company
          requirement.created_by = actor
          requirement.label = EmployeeDocumentRequirement::REQUIREMENT_TYPES.fetch(requirement_type)
          requirement.status = "missing"
          requirement.required_for_payroll = false
          requirement.due_on = employee.hire_date
        end
      end
      return
    end

    newly_seeded = !employee.document_readiness_required?
    employee.update!(document_readiness_required: true) if newly_seeded
    if newly_seeded && employee.intake_exception.present?
      AuditLog.record!(user: actor, company_id: employee.company_id, action: "employee_intake_exception#create",
        record_type: "employees", record_id: employee.id,
        metadata: employee.intake_exception.slice("reason", "authorized_by_id", "deferred_fields", "follow_up_owner_id", "follow_up_due_on"))
    end
    DEFAULT_REQUIREMENTS.fetch(employee.tax_classification).each do |requirement_type|
      employee.employee_document_requirements.create_or_find_by!(requirement_type: requirement_type) do |requirement|
        requirement.company = employee.company
        requirement.created_by = actor
        requirement.label = EmployeeDocumentRequirement::REQUIREMENT_TYPES.fetch(requirement_type)
        requirement.status = "missing"
        requirement.required_for_payroll = true
        requirement.due_on = employee.hire_date
      end
    end
  end

  def self.require_payroll_ready!(pay_period)
    employee_ids = pay_period.payroll_items.financially_reportable.select(:employee_id)
    items = pay_period.payroll_items.financially_reportable.includes(employee: [ :employee_w4_elections, :employee_withholding_letters ]).to_a
    stale_setup = items.select do |item|
      employee = item.employee
      next false if employee.intake_exception.blank? || employee.intake_payroll_confirmed_at.blank?
      recorded = item.calculation_context_snapshot.to_h["intake_setup_fingerprint"]
      recorded.blank? || recorded != PayrollCalculationContext.intake_setup_fingerprint(employee: employee, rates_on: item.pay_period.end_date)
    end
    if stale_setup.any?
      raise BlockedError, "Recalculate payroll after employee intake setup changed for: #{stale_setup.map(&:employee_full_name).join(', ')}."
    end
    w2_items = items.reject do |item|
      item.employee.payroll_compensation_on(pay_period.end_date).employment_type == "contractor"
    end
    stale_withholding = w2_items.select { |item| stale_withholding?(item, pay_period) }
    if stale_withholding.any?
      raise BlockedError, "Recalculate payroll after confirming or changing withholding setup for: #{stale_withholding.map(&:employee_full_name).join(', ')}."
    end
    expired_exemptions = w2_items.select do |item|
      !replays_original_w4?(item, pay_period) &&
        expired_exemption?(item.employee.w4_election_on(pay_period.pay_date), pay_period)
    end
    if expired_exemptions.any?
      raise BlockedError, "Exempt withholding ended after the renewal deadline for: #{expired_exemptions.map(&:employee_full_name).join(', ')}. " \
        "Record their new W-4 or the lapse to Single, then recalculate payroll."
    end
    nonresident_aliens = w2_items.select { |item| nonresident_alien_without_withholding?(item, pay_period) }
    if nonresident_aliens.any?
      raise BlockedError, "Enter the income tax withholding figured by hand (nonresident alien, Pub 15-T) as the withholding override for: " \
        "#{nonresident_aliens.map(&:employee_full_name).join(', ')}."
    end
    incomplete = Employee.where(company_id: pay_period.company_id, id: employee_ids).to_a.reject do |employee|
      EmployeeIntakePolicy.payroll_ready?(employee, pay_period.end_date, w4_on: pay_period.pay_date)
    end
    if incomplete.any?
      raise BlockedError, "Confirm payroll setup and the eligible date before approving or committing payroll: #{incomplete.map(&:full_name).join(', ')}."
    end
    employees = Employee.where(
      company_id: pay_period.company_id,
      id: employee_ids,
      document_readiness_required: true
    ).order(:last_name, :first_name, :id).to_a
    return if employees.empty?

    gaps = gaps_for(employees: employees)
    return if gaps.empty?

    details = gaps.map { |gap| "#{gap.fetch(:employee_name)}: #{gap.fetch(:label)} (#{gap.fetch(:status).tr('_', ' ')})" }

    raise BlockedError.new(
      "Resolve required new-hire documents before approving or committing payroll: #{details.join('; ')}.",
      employees: group_gaps(gaps)
    )
  end

  # The election that governs the pay date must be the one the item was
  # calculated with, for every W-2 employee. Items calculated before Sep 8,
  # 2026 recorded no election id and only exist on committed runs. A verified
  # correction paycheck that replays the original's frozen W-4 keeps the
  # election that governed it (digital W-4 plan, section 4.4.1).
  def self.stale_withholding?(item, pay_period)
    employee = item.employee
    w4 = (item.tax_rule_snapshot || {})["w4"]
    unless w4.is_a?(Hash) && w4.key?("election_id")
      # Intake exceptions keep their existing check: any missing record is stale.
      return employee.intake_exception.present? && employee.w4_election_on(pay_period.pay_date).present?
    end
    return false if replays_original_w4?(item, pay_period)

    governing = employee.w4_election_on(pay_period.pay_date)
    governing_letter_id = governing&.derived_letter_provenance&.fetch("withholding_letter_id", nil)
    return false if w4["election_id"] == governing&.id && w4["withholding_letter_id"] == governing_letter_id

    !promoted_copy_of_recorded_election?(w4, pay_period, governing)
  end

  # Recorded W-4 values in tax_rule_snapshot["w4"], by election attribute.
  RECORDED_W4_VALUES = {
    "form_version" => :w4_form_version, "effective_on" => :effective_on, "signed_on" => :w4_signed_on,
    "source_reference" => :w4_source_reference, "filing_status_entered" => :filing_status,
    "step2_multiple_jobs" => :w4_step2_multiple_jobs, "step3_dependent_credit" => :w4_dependent_credit,
    "step4a_other_income" => :w4_step4a_other_income, "step4b_deductions" => :w4_step4b_deductions,
    "step4c_configured_extra_withholding" => :additional_withholding, "legacy_allowances" => :allowances,
    "election_source" => :source
  }.freeze
  # Snapshots written from Sep 9 to Sep 11, 2026 didn't record these yet.
  LATER_RECORDED_W4_VALUES = %w[signed_on source_reference].freeze

  # Promotion before W-4 slice W4-1 recorded the rehearsal's election id on
  # promoted payroll; the clean client's copy of that election governs now.
  # It's the same W-4 when the copy was made before the promoted run and every
  # recorded W-4 value, including the exempt and nonresident-alien flags,
  # matches it. Any later election, or any differing value, is still stale.
  # A snapshot from before the signed date and source reference were recorded
  # matches only an election that has neither.
  def self.promoted_copy_of_recorded_election?(w4, pay_period, governing)
    return false unless governing && pay_period.promotion_source_pay_period_id.present?
    return false unless governing.created_at <= pay_period.created_at

    keys = RECORDED_W4_VALUES.keys
    if LATER_RECORDED_W4_VALUES.none? { |key| w4.key?(key) }
      return false unless governing.w4_signed_on.nil? && governing.w4_source_reference.nil?

      keys -= LATER_RECORDED_W4_VALUES
    end
    return false unless keys.all? { |key| w4.key?(key) }
    return false unless EmployeeW4Election::ENGINE_FLAGS.all? { |flag| (w4[flag] == true) == (governing.public_send(flag) == true) }

    keys.all? { |key| same_recorded_value?(w4[key], governing.public_send(RECORDED_W4_VALUES.fetch(key))) }
  end

  def self.same_recorded_value?(recorded, current)
    case current
    when Date then recorded == current.iso8601
    when BigDecimal, Float then recorded.is_a?(Numeric) && BigDecimal(recorded.to_s) == BigDecimal(current.to_s)
    else recorded == current
    end
  end

  # Second guard behind the exempt lapse: never pay an expired exemption,
  # whatever the lapse job's timing (digital W-4 plan, section 4.6).
  def self.expired_exemption?(election, pay_period)
    return false unless election&.withholding_exempt

    edition = W4FormEdition.for(election.exempt_tax_year)
    edition.nil? || edition.exemption_expired_on?(pay_period.pay_date)
  end

  # Payroll has no nonresident-alien wage adjustment. Cornerstone figures the
  # withholding by hand and enters it on the item (digital W-4 plan, section 9).
  # A correction that replays the original's frozen W-4 also replays its
  # entered amount.
  def self.nonresident_alien_without_withholding?(item, pay_period)
    return false unless item.withholding_tax_override.nil?
    return false if replays_original_w4?(item, pay_period)

    w4 = item.tax_rule_snapshot.to_h["w4"]
    (w4.is_a?(Hash) && w4["nonresident_alien"] == true) ||
      item.employee.w4_election_on(pay_period.pay_date)&.nonresident_alien == true
  end

  # A corrective paycheck recomputed from the original's calculation context
  # records no live election and carries the original's W-4 and tax inputs
  # unchanged. A void-and-redo, or a correction recalculated later, uses the
  # live election, so it is checked like any other paycheck.
  def self.replays_original_w4?(item, pay_period)
    original = item.correction_for_payroll_item
    w4 = item.tax_rule_snapshot.to_h["w4"]
    return false unless original && w4.is_a?(Hash) && w4.key?("election_id") && w4["election_id"].nil?
    return false unless item.calculation_context_snapshot.to_h["employee"] == original.calculation_context_snapshot.to_h["employee"]

    PayrollReadinessPolicy.verified_correction_paycheck?(pay_period: pay_period, employee: item.employee, payroll_item: item)
  end

  # One row per employee with the labels still needed, in roster order.
  def self.gaps_by_employee(employees:)
    group_gaps(gaps_for(employees: employees))
  end

  def self.group_gaps(gaps)
    gaps.group_by { |gap| gap.fetch(:employee_id) }.map do |employee_id, rows|
      { employee_id: employee_id, employee_name: rows.first.fetch(:employee_name), missing: rows.map { |row| row.fetch(:label) } }
    end
  end

  def self.gap_count(employees:)
    gaps_for(employees: employees).size
  end

  def self.gaps_for(employees:)
    employee_rows = employees.to_a
    return [] if employee_rows.empty?

    employee_ids = employee_rows.map(&:id)
    requirements = EmployeeDocumentRequirement.required_for_payroll
      .where(company_id: employee_rows.first.company_id, employee_id: employee_ids)
      .includes(:employee)
      .order("employees.last_name", "employees.first_name", :requirement_type)
      .references(:employee)
      .to_a
    requirements_by_employee = requirements.group_by(&:employee_id)
    gaps = requirements.reject(&:satisfied?).map do |requirement|
      {
        employee_id: requirement.employee_id,
        employee_name: requirement.employee.full_name,
        label: requirement.label,
        status: requirement.status
      }
    end
    employee_rows.each do |employee|
      present_types = Array(requirements_by_employee[employee.id]).map(&:requirement_type)
      (DEFAULT_REQUIREMENTS.fetch(employee.tax_classification) - present_types).each do |requirement_type|
        gaps << {
          employee_id: employee.id,
          employee_name: employee.full_name,
          label: EmployeeDocumentRequirement::REQUIREMENT_TYPES.fetch(requirement_type),
          status: "checklist_missing"
        }
      end
    end
    gaps
  end

  def self.summary(employee)
    requirements = employee.employee_document_requirements.to_a
    required = requirements.select(&:required_for_payroll?)
    expected_types = employee.document_readiness_required? ? DEFAULT_REQUIREMENTS.fetch(employee.tax_classification) : []
    missing_types = expected_types - required.map(&:requirement_type)
    missing = required.reject(&:satisfied?).map(&:label) + missing_types.map { |type| EmployeeDocumentRequirement::REQUIREMENT_TYPES.fetch(type) }
    {
      total: requirements.size,
      required: required.size + missing_types.size,
      satisfied: required.count(&:satisfied?),
      ready_for_payroll: missing_types.empty? && required.all?(&:satisfied?),
      missing: missing
    }
  end
end
