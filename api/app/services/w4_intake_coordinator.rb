# frozen_string_literal: true

# Routes staff employee saves through paper entry, legacy entry, or incomplete
# intake. The caller holds the employee transaction and company lock across
# preparation, the employee save, and election persistence.
class W4IntakeCoordinator
  attr_reader :employee_attributes, :profile_attributes

  def initialize(company:, actor:, attributes:)
    @company = company
    @actor = actor
    @employee_attributes = attributes.symbolize_keys
    @reason = employee_attributes.delete(:w4_change_reason)
    @election_received = employee_attributes.delete(:w4_election_received)
    @paper_attributes = employee_attributes.extract!(
      :w4_paper_entry, :received_on, :withholding_exempt, :exempt_tax_year,
      :nonresident_alien, :w4_original_holder, :w4_original_location, :w4_corrects_election_id
    )
    @profile_attributes = employee_attributes.extract!(*EmployeeW4Election::PROFILE_ATTRIBUTES)
  end

  def prepare_create!(employee)
    unless digital_w4_on? && employee.w2_employee?
      employee.assign_attributes(profile_attributes)
      return
    end
    return if EmployeeIntakePolicy.enabled?(@company) && !w4_submitted_on_create?

    @paper_service = paper_service(employee)
    @prepared_paper = @paper_service.prepare!(first_w4: true)
    employee.assign_attributes(@prepared_paper.election_attrs.slice(*EmployeeW4Election::PROFILE_ATTRIBUTES))
  end

  def complete_create!(employee)
    if @prepared_paper
      ModuleSwitch.with_open!(@company, W4PaperEntryService::KEY) { @paper_service.persist!(@prepared_paper) }
    else
      persist_legacy!(employee, employee_profile(employee), source: "employee_creation")
    end
  end

  def prepare_update!(employee, employee_attributes:)
    if digital_w4_on?
      if employee.w2_employee?
        if paper_entry_requested? || profile_changed?(employee)
          @use_paper = true
        elsif boolean_true?(@election_received)
          employee.errors.add(:w4_election_received, "Record received paper Form W-4s through paper W-4 entry while digital W-4 is enabled.")
          raise ActiveRecord::RecordInvalid, employee
        end
      end
      employee.assign_attributes(employee_attributes)
    else
      employee.assign_attributes(employee_attributes.merge(profile_attributes))
      validate_legacy_first_election!(employee)
    end
  end

  def complete_update!(employee)
    if @use_paper
      return ModuleSwitch.with_open!(@company, W4PaperEntryService::KEY) { paper_service(employee).call! }
    end

    if !digital_w4_on? && (employee.employee_w4_elections.none? || profile_changed?(employee) || @election_received)
      persist_legacy!(employee, profile_attributes, source: "staff")
    end
    nil
  end

  private

  def digital_w4_on?
    return @digital_w4_on if defined?(@digital_w4_on)

    @digital_w4_on = ModuleSwitch.on?(@company, W4PaperEntryService::KEY)
  end

  def paper_service(employee)
    W4PaperEntryService.new(
      employee: employee, attributes: profile_attributes.merge(@paper_attributes), actor: @actor,
      reason: @reason, corrects_election_id: @paper_attributes[:w4_corrects_election_id]
    )
  end

  def persist_legacy!(employee, values, source:)
    EmployeeW4ElectionChangeService.new(
      employee: employee, attributes: values, actor: @actor, source: source,
      reason: @reason, election_received: @election_received
    ).call!
  end

  def validate_legacy_first_election!(employee)
    return unless employee.w2_employee? && profile_attributes.present? && profile_attributes[:w4_effective_on].blank?
    return if employee.intake_exception.present? && employee.w4_effective_on.blank?
    return if employee.employee_w4_elections.exists?

    employee.errors.add(:w4_effective_on, "Enter an effective date for the first W-4 election.")
    raise ActiveRecord::RecordInvalid, employee
  end

  def boolean_true?(value)
    ActiveModel::Type::Boolean.new.cast(value) == true
  end

  def w4_submitted_on_create?
    paper_entry_requested? || boolean_true?(@election_received) ||
      profile_attributes.values_at(:w4_effective_on, :w4_signed_on, :w4_source_reference).any?(&:present?) ||
      non_default_w4_values?
  end

  def paper_entry_requested?
    @paper_attributes.values_at(:w4_paper_entry, :withholding_exempt, :nonresident_alien).any? { |value| boolean_true?(value) } ||
      @paper_attributes.values_at(:received_on, :exempt_tax_year, :w4_original_holder, :w4_original_location, :w4_corrects_election_id)
        .any?(&:present?)
  end

  def non_default_w4_values?
    status = profile_attributes[:filing_status].presence
    return true if status && status.to_s != EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.fetch(:filing_status)
    return true if boolean_true?(profile_attributes[:w4_step2_multiple_jobs])

    %i[allowances additional_withholding w4_dependent_credit w4_step4a_other_income w4_step4b_deductions].any? do |field|
      raw = profile_attributes[field]
      raw.present? && BigDecimal(raw.to_s) != 0
    end
  rescue ArgumentError
    true
  end

  def employee_profile(employee)
    EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) }
  end

  def profile_changed?(employee)
    return false if profile_attributes.empty?

    baseline = employee.employee_w4_elections.recent_first.first&.profile_attributes || employee_profile(employee)
    submitted = digital_w4_on? ? without_form_echoes(profile_attributes, baseline) : profile_attributes
    candidate = comparison_election(baseline.merge(submitted))
    existing = comparison_election(baseline)
    (EmployeeW4Election::SNAPSHOT_ATTRIBUTES + [ :effective_on ]).any? do |attribute|
      candidate.public_send(attribute) != existing.public_send(attribute)
    end
  end

  # With online W-4s on, the edit form still sends back the W-4 it loaded, in
  # its own words: no source as "", no extra withholding as 0, and Married
  # filing separately as "single", the same box on the form. Those exact values
  # aren't a new W-4. The form sends no other W-4 details then, so a request
  # that has any is meant as a change. Anything else still needs paper entry.
  def without_form_echoes(submitted, baseline)
    return submitted if @paper_attributes.any?

    submitted.reject do |field, value|
      case field
      when :w4_source_reference then value == "" && baseline[field].nil?
      when :additional_withholding then value.is_a?(Numeric) && value.zero? && baseline[field].nil?
      when :filing_status then value == "single" && baseline[field] == "married_separate"
      end
    end
  end

  def comparison_election(values)
    EmployeeW4Election.new(values.slice(*EmployeeW4Election::SNAPSHOT_ATTRIBUTES).merge(effective_on: values[:w4_effective_on]))
  end
end
