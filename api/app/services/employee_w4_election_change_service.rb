# frozen_string_literal: true

class EmployeeW4ElectionChangeService
  class Error < StandardError; end

  def initialize(employee:, attributes:, actor:, source:, reason:, election_received: false, force_append: false, corrects_election_id: nil)
    @employee = employee
    given = attributes.to_h.symbolize_keys
    @attributes = given.slice(*EmployeeW4Election::PROFILE_ATTRIBUTES, *EmployeeW4Election::ELECTION_ONLY_ATTRIBUTES)
    # Receipt evidence goes straight onto a new row; it never decides whether one is needed.
    @receipt_evidence = given.slice(*EmployeeW4Election::EVIDENCE_ATTRIBUTES)
    @attributes[:w4_source_reference] = @attributes[:w4_source_reference].to_s.strip.presence if @attributes.key?(:w4_source_reference)
    @election_received = ActiveModel::Type::Boolean.new.cast(election_received)
    @force_append = ActiveModel::Type::Boolean.new.cast(force_append)
    @corrects_election_id = corrects_election_id
    @actor = actor
    @source = source
    @reason = reason.to_s.strip
  end

  def call!
    return if employee.contractor?

    validate_received_election!
    return if attributes.empty?

    # Never manufacture an initial election for an intake exception lacking a dated election.
    if employee.intake_exception.present? && employee.employee_w4_elections.none? && attributes[:w4_effective_on].blank? && employee.w4_effective_on.blank?
      return
    end
    values = complete_values
    prior = employee.employee_w4_elections.recent_first.first
    changed = changed_from?(prior, values)
    replacing_default = prior&.source == "default_withholding" && source != "default_withholding"
    return prior unless @force_append || changed || (replacing_default && election_received)

    validate_default_replacement!(prior: prior, values: values)

    raise Error, "W-4 effective date is required when withholding elections change" if values[:effective_on].blank?
    if prior.present? && reason.blank?
      raise Error, "Explain why the W-4 election is changing"
    end

    election = employee.employee_w4_elections.create!(
      values.merge(receipt_evidence).merge(
        corrects_election_id: corrects_election_id,
        company: employee.company,
        created_by: actor,
        source: source,
        reason: reason.presence || "Initial W-4 election"
      )
    )
    sync_employee_cache!
    election
  rescue Date::Error
    raise Error, "Provide a valid received election signed date"
  end

  # An explicit receipt assertion needs its own submitted evidence. Ordinary
  # initial/legacy elections without that assertion keep their existing contract.
  def validate_received_election!
    return unless election_received && !employee.contractor?

    unless attributes[:w4_effective_on].present? && (attributes[:w4_signed_on].present? || attributes[:w4_source_reference].present?)
      raise Error, "Provide the received election effective date and signed date or source reference"
    end
    Date.iso8601(attributes[:w4_effective_on].to_s)
    Date.iso8601(attributes[:w4_signed_on].to_s) if attributes[:w4_signed_on].present?
  rescue Date::Error
    raise Error, "Provide a valid received election effective or signed date"
  end

  def effective_before_signature?
    values = complete_values
    prior = employee.employee_w4_elections.recent_first.first
    return false unless changed_from?(prior, values)

    EmployeeW4Election.new(values.merge(source: source)).effective_before_signature?
  end

  def validate_default_replacement!(prior: employee.employee_w4_elections.recent_first.first, values: complete_values)
    return if source == "default_withholding" || (source.in?(EmployeeW4Election::AGENCY_SOURCES) && receipt_evidence[:employee_withholding_letter_id].present?)
    return unless changed_from?(prior, values) || election_received

    prior = default_election_to_replace(prior, values)
    return unless prior

    raise Error, "Explicitly record receipt of the employee withholding election" unless election_received
    source_reference = attributes[:w4_source_reference].to_s.strip
    evidence = attributes[:w4_signed_on].present? ||
      (source_reference.present? && source_reference != prior.w4_source_reference)
    Date.iso8601(attributes[:w4_signed_on].to_s) if attributes[:w4_signed_on].present?
    unless attributes[:w4_effective_on].present? && evidence
      raise Error, "Provide the received election effective date and signed date or source reference"
    end
  rescue Date::Error
    raise Error, "Provide a valid received election signed date"
  end

  private

  attr_reader :employee, :attributes, :receipt_evidence, :actor, :source, :reason, :election_received, :corrects_election_id

  def default_election_to_replace(prior, values)
    return prior if prior&.source == "default_withholding"

    # A signed future election can be the newest row while an override's
    # default still governs the payday that this backdated change would replace.
    date = EmployeeW4Election.type_for_attribute("effective_on").cast(values[:effective_on])
    return unless prior && date && date < prior.effective_on

    applicable = employee.w4_election_on(date)
    if applicable&.source == "default_withholding" &&
        employee.employee_readiness_overrides.exists?(default_w4_election_id: applicable.id)
      applicable
    end
  end

  def complete_values
    prior = employee.employee_w4_elections.recent_first.first
    applicable_default = default_election_to_replace(prior, { effective_on: attributes[:w4_effective_on] }) unless source == "default_withholding"
    baseline_election = applicable_default || prior
    baseline = baseline_election&.profile_attributes ||
      EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) }
    # A new employee-furnished W-4 replaces the whole form: its exempt and
    # nonresident-alien values come from the new form (default false/nil) and
    # are never carried forward from the prior election.
    default_election_only = { withholding_exempt: false, exempt_tax_year: nil, nonresident_alien: false }
    election_only = if source.in?(EmployeeW4Election::SIGNED_FORM_SOURCES)
      default_election_only
    else
      baseline_election&.election_only_attributes || default_election_only
    end
    profile = baseline.merge(election_only).merge(attributes)
    if profile[:w4_effective_on].blank? && employee.employee_w4_elections.none?
      profile[:w4_effective_on] = employee.hire_date || Date.current
    end
    # Agency letters and the exempt lapse have no employee signature to carry forward.
    if source.in?(EmployeeW4Election::UNSIGNED_SOURCES)
      profile[:w4_signed_on] = nil
      profile[:w4_source_reference] = nil
    end

    compared_attributes.index_with { |attribute| profile[attribute] }
      .merge(effective_on: profile[:w4_effective_on])
  end

  def compared_attributes
    EmployeeW4Election::SNAPSHOT_ATTRIBUTES + EmployeeW4Election::ELECTION_ONLY_ATTRIBUTES
  end

  def changed_from?(prior, values)
    return true unless prior

    # Compare through Active Record's type casting. Controller payloads arrive as
    # strings, while persisted elections expose dates, decimals, integers, and
    # booleans. Comparing the raw payload would append a duplicate election when
    # an unrelated employee field was edited.
    candidate_record = EmployeeW4Election.new(values)
    candidate = compared_attributes.index_with do |attribute|
      comparable(candidate_record.public_send(attribute))
    end.merge(effective_on: comparable(candidate_record.effective_on))
    existing = compared_attributes.index_with { |attribute| comparable(prior.public_send(attribute)) }
      .merge(effective_on: comparable(prior.effective_on))
    candidate != existing
  end

  def comparable(value)
    case value
    when BigDecimal, Numeric
      BigDecimal(value.to_s).to_s("F")
    when Date, Time, DateTime
      value.to_date.iso8601
    else
      value
    end
  end

  def sync_employee_cache!
    latest = employee.employee_w4_elections.reload.recent_first.first
    changes = latest.profile_attributes.each_with_object({}) do |(attribute, value), updates|
      updates[attribute] = value if comparable(employee.public_send(attribute)) != comparable(value)
    end
    changes[:intake_payroll_confirmed_at] = nil if employee.intake_exception.present? && changes.present?
    employee.update_columns(changes.merge(updated_at: Time.current)) if changes.present?
  end
end
