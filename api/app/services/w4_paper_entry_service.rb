# frozen_string_literal: true

# Staff paper Form W-4 entry when hr.w4_digital is enabled for the client
# (digital W-4 plan, sections 3.4 and 4.3).
#
# Records received_on, receipt_method="paper", source="paper", edition year,
# exempt + exempt_tax_year, nonresident_alien, and where the signed original is
# kept (checked by HrTaskEvidence.reject_identifiers!). Effective-date options
# and validation come strictly from W4Timing.
class W4PaperEntryService
  KEY = "hr.w4_digital"

  ORIGINAL_HOLDERS = {
    "client_office" => "Client office",
    "cornerstone_file" => "Cornerstone file"
  }.freeze

  CORRECTABLE_SOURCES = %w[paper staff client_direct client_approved employee_creation].freeze
  MAX_LOCATION_LENGTH = 180

  class Error < StandardError
    attr_reader :field

    def initialize(message, field: :base)
      @field = field
      super(message)
    end
  end

  def self.editions_payload(as_of: PayrollBusinessClock.today)
    offered = W4FormEdition.offered_on(as_of)
    editions = offered.any? ? offered : W4FormEdition::EDITIONS.values.sort_by(&:year)
    editions.map do |edition|
      {
        year: edition.year,
        available_on: edition.available_on.iso8601,
        exempt_renewal_deadline: edition.exempt_renewal_deadline.iso8601,
        step3_child_amount: edition.step3_child_amount.to_f,
        source_url: edition.source_url
      }
    end
  end

  def self.timing_payload(
    company:,
    received_on:,
    employee: nil,
    signed_on: nil,
    form_year: nil,
    hire_date: nil,
    withholding_exempt: false,
    exempt_tax_year: nil,
    today: PayrollBusinessClock.today
  )
    today_date = today.to_date
    received = parse_iso_date!(received_on, field: :received_on, label: "Date received")
    raise Error.new("Date received can't be after today", field: :received_on) if received > today_date

    signed = signed_on.present? ? parse_iso_date!(signed_on, field: :w4_signed_on, label: "Signed date") : received
    raise Error.new("Signed date can't be after today", field: :w4_signed_on) if signed > today_date
    raise Error.new("Date received can't be before the date the W-4 was signed", field: :received_on) if received < signed

    parsed_form_year = parse_form_year(form_year)
    parsed_hire_date = hire_date.present? ? parse_iso_date!(hire_date, field: :hire_date, label: "Hire date") : nil
    target_employee = employee || Employee.new(company: company, hire_date: parsed_hire_date)
    exempt = ActiveModel::Type::Boolean.new.cast(withholding_exempt) == true
    exempt_deadline = exempt_renewal_deadline_for(
      employee: employee,
      received_on: received,
      withholding_exempt: exempt,
      exempt_tax_year: exempt_tax_year || parsed_form_year
    )

    timing = W4Timing.new(
      employee: target_employee,
      received_on: received,
      signed_on: signed,
      form_year: parsed_form_year,
      first_w4: employee.nil? ? true : nil,
      exempt_deadline: exempt_deadline,
      today: today_date
    )

    {
      first_w4: timing.first_w4?,
      fixed_effective_on: timing.fixed_effective_on?,
      predictable: timing.predictable?,
      received_on: timing.received_on.iso8601,
      signed_on: timing.signed_on.iso8601,
      due_on: timing.due_on.iso8601,
      apply_by: serialize_target(timing.apply_by),
      default_effective_on: timing.default_target&.effective_on&.iso8601,
      targets: timing.targets.map { |target| serialize_target(target) },
      conflict: serialize_conflict(timing.conflict),
      editions: editions_payload(as_of: today_date),
      original_holders: ORIGINAL_HOLDERS.map { |value, label| { value: value, label: label } }
    }
  rescue W4Timing::TimingError => error
    raise Error.new(error.message, field: :w4_effective_on)
  end

  def self.serialize_target(target)
    return nil unless target

    {
      pay_date: target.pay_date&.iso8601,
      effective_on: target.effective_on.iso8601,
      recalculation_needed: target.recalculation_needed?,
      all_open_drafts: target.all_open_drafts?,
      runs: target.runs.map { |run| serialize_run(run) }
    }
  end

  def self.serialize_run(run)
    {
      id: run.pay_period&.id,
      start_date: run.start_date&.iso8601,
      end_date: run.end_date&.iso8601,
      pay_date: run.pay_date.iso8601,
      status: run.status,
      run_purpose: run.run_purpose,
      predicted: run.predicted?
    }
  end

  def self.serialize_conflict(conflict)
    return nil unless conflict

    {
      due_on: conflict.due_on.iso8601,
      closed_runs: conflict.closed_runs.map { |run| serialize_run(run) },
      message: conflict_message(conflict)
    }
  end

  def self.conflict_message(conflict)
    labels = conflict.closed_runs.map do |run|
      period = if run.start_date && run.end_date
        "#{run.start_date.strftime('%b %-d')}–#{run.end_date.strftime('%b %-d, %Y')}"
      else
        run.pay_date.strftime("%b %-d, %Y")
      end
      "#{period} (#{run.status}, paid #{run.pay_date.strftime('%b %-d, %Y')})"
    end
    "Unapprove and recalculate #{labels.join(', ')}, or this W-4 will be late."
  end

  def self.exempt_renewal_deadline_for(employee:, received_on:, withholding_exempt:, exempt_tax_year:)
    return nil unless employee && withholding_exempt

    prior = employee.w4_election_on(received_on)
    return nil unless prior&.withholding_exempt? && prior.exempt_tax_year.present?
    return nil if exempt_tax_year.present? && exempt_tax_year.to_i <= prior.exempt_tax_year

    W4FormEdition.for(prior.exempt_tax_year)&.exempt_renewal_deadline
  end

  def self.parse_iso_date!(raw, field:, label:)
    text = raw.to_s.strip
    raise Error.new("#{label} is required", field: field) if text.blank?
    raise Error.new("Enter a valid #{label.downcase} (YYYY-MM-DD)", field: field) unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(text)
  rescue Date::Error
    raise Error.new("Enter a valid #{label.downcase} (YYYY-MM-DD)", field: field)
  end

  def self.parse_form_year(raw)
    return nil if raw.blank?

    Integer(raw.to_s, 10)
  rescue ArgumentError
    raise Error.new("Select a valid Form W-4 edition year", field: :w4_form_version)
  end

  def initialize(employee:, attributes:, actor:, reason: nil, corrects_election_id: nil, today: PayrollBusinessClock.today)
    @employee = employee
    @raw = attributes.to_h.symbolize_keys
    @actor = actor
    @reason = reason.to_s.strip
    @corrects_election_id = corrects_election_id.presence
    @today = today.to_date
  end

  def call!
    Current.prevent_view_as_side_effects!
    raise Error.new("Form W-4 applies to W-2 employees only", field: :base) if employee.contractor?

    received_on = self.class.parse_iso_date!(raw[:received_on], field: :received_on, label: "Date received")
    raise Error.new("Date received can't be after today", field: :received_on) if received_on > today

    signed_on = self.class.parse_iso_date!(raw[:w4_signed_on], field: :w4_signed_on, label: "Signed date")
    raise Error.new("Signed date can't be after today", field: :w4_signed_on) if signed_on > today
    raise Error.new("Date received can't be before the date the W-4 was signed", field: :received_on) if received_on < signed_on

    form_year = self.class.parse_form_year(raw[:w4_form_version])
    unless form_year && W4FormEdition.for(form_year)
      raise Error.new("Select a valid Form W-4 edition year from the registry", field: :w4_form_version)
    end

    withholding_exempt = ActiveModel::Type::Boolean.new.cast(raw[:withholding_exempt]) == true
    nonresident_alien = ActiveModel::Type::Boolean.new.cast(raw[:nonresident_alien]) == true

    if nonresident_alien && withholding_exempt
      raise Error.new("A nonresident alien cannot claim exempt from withholding", field: :withholding_exempt)
    end

    exempt_tax_year = validate_exempt_year!(withholding_exempt: withholding_exempt, form_year: form_year)
    source_reference = build_source_reference!
    original = resolve_corrected_election!
    final_reason = build_reason!(original: original)

    exempt_deadline = self.class.exempt_renewal_deadline_for(
      employee: employee,
      received_on: received_on,
      withholding_exempt: withholding_exempt,
      exempt_tax_year: exempt_tax_year
    )
    timing = W4Timing.new(
      employee: employee,
      received_on: received_on,
      signed_on: signed_on,
      form_year: form_year,
      exempt_deadline: exempt_deadline,
      today: today
    )
    raise Error.new(self.class.conflict_message(timing.conflict), field: :w4_effective_on) if timing.conflict

    effective_on = resolve_effective_on!(timing)
    election_attrs = build_election_attributes(
      form_year: form_year,
      signed_on: signed_on,
      received_on: received_on,
      effective_on: effective_on,
      source_reference: source_reference,
      withholding_exempt: withholding_exempt,
      exempt_tax_year: exempt_tax_year,
      nonresident_alien: nonresident_alien
    )

    election = EmployeeW4ElectionChangeService.new(
      employee: employee,
      attributes: election_attrs,
      actor: actor,
      source: "paper",
      reason: final_reason,
      election_received: true,
      force_append: original.present?
    ).call!

    AuditLog.record!(
      user: actor,
      company_id: employee.company_id,
      organization_id: employee.company.organization_id,
      action: original ? "employee_w4#paper_corrected" : "employee_w4#paper_recorded",
      record_type: "EmployeeW4Election",
      record_id: election.id,
      subject_name: employee.full_name,
      event_category: "compliance",
      metadata: {
        employee_id: employee.id,
        effective_on: election.effective_on.iso8601,
        received_on: election.received_on&.iso8601,
        w4_form_version: election.w4_form_version,
        withholding_exempt: election.withholding_exempt,
        exempt_tax_year: election.exempt_tax_year,
        nonresident_alien: election.nonresident_alien,
        corrects_election_id: original&.id
      }.compact
    )

    election
  rescue W4Timing::TimingError => error
    raise Error.new(error.message, field: :w4_effective_on)
  rescue EmployeeW4ElectionChangeService::Error => error
    raise Error.new(error.message, field: :w4_effective_on)
  end

  private

  attr_reader :employee, :raw, :actor, :reason, :corrects_election_id, :today

  def validate_exempt_year!(withholding_exempt:, form_year:)
    if withholding_exempt
      year = raw[:exempt_tax_year].present? ? Integer(raw[:exempt_tax_year].to_s, 10) : form_year
      unless year == form_year
        raise Error.new("Exempt tax year must match the selected Form W-4 edition year (#{form_year})", field: :exempt_tax_year)
      end

      year
    else
      if raw[:exempt_tax_year].present?
        raise Error.new("Exempt tax year applies only when claiming exempt", field: :exempt_tax_year)
      end

      nil
    end
  rescue ArgumentError
    raise Error.new("Enter a valid exempt tax year", field: :exempt_tax_year)
  end

  def build_source_reference!
    holder = raw[:w4_original_holder].to_s.strip
    unless ORIGINAL_HOLDERS.key?(holder)
      raise Error.new("Choose where the signed paper original is kept (Client office or Cornerstone file)", field: :w4_original_holder)
    end

    location = raw[:w4_original_location].to_s.strip
    raise Error.new("Enter where the signed paper original is kept", field: :w4_original_location) if location.blank?
    if location.length > MAX_LOCATION_LENGTH
      raise Error.new("Original location must be #{MAX_LOCATION_LENGTH} characters or fewer", field: :w4_original_location)
    end

    check_no_identifiers!(location, field: :w4_original_location)
    "#{ORIGINAL_HOLDERS.fetch(holder)}: #{location}"
  end

  def resolve_corrected_election!
    return nil unless corrects_election_id

    original = employee.employee_w4_elections.find_by(id: corrects_election_id)
    raise Error.new("Original W-4 election not found", field: :w4_corrects_election_id) unless original

    if original.source == "employee_esigned"
      raise Error.new(
        "An employee e-signed Form W-4 cannot be corrected by staff. Ask the employee to sign a new W-4.",
        field: :w4_corrects_election_id
      )
    end

    unless original.source.in?(CORRECTABLE_SOURCES)
      raise Error.new("Only paper or staff-entered W-4 elections can be corrected", field: :w4_corrects_election_id)
    end

    original
  end

  def build_reason!(original:)
    check_no_identifiers!(reason, field: :w4_change_reason) if reason.present?

    if original
      raise Error.new("Explain the data-entry mistake being corrected", field: :w4_change_reason) if reason.blank?

      prefix = "Correction to election ##{original.id}: "
      reason.start_with?(prefix) ? reason : "#{prefix}#{reason}"
    elsif employee.employee_w4_elections.exists?
      raise Error.new("Explain why this W-4 election is changing", field: :w4_change_reason) if reason.blank?

      reason
    else
      reason.presence || "Initial paper W-4 received"
    end
  end

  def resolve_effective_on!(timing)
    effective_on = self.class.parse_iso_date!(raw[:w4_effective_on], field: :w4_effective_on, label: "Effective payroll")
    timing.validate_effective_on!(effective_on)

    allowed_dates = timing.targets.map(&:effective_on)
    unless allowed_dates.include?(effective_on)
      raise Error.new("Choose one of the eligible payroll effective dates", field: :w4_effective_on)
    end

    effective_on
  end

  def build_election_attributes(
    form_year:,
    signed_on:,
    received_on:,
    effective_on:,
    source_reference:,
    withholding_exempt:,
    exempt_tax_year:,
    nonresident_alien:
  )
    if withholding_exempt
      # Form W-4 (2026): an exempt claimant completes only Steps 1(a), 1(b) and 5.
      # If caller explicitly sent non-zero Steps 2-4 or non-single filing status,
      # let those reach the model validation so invalid combinations are rejected;
      # if omitted, explicitly clear them so prior election values never carry over.
      filing_status = raw[:filing_status].presence || "single"
      step2 = raw.key?(:w4_step2_multiple_jobs) ? ActiveModel::Type::Boolean.new.cast(raw[:w4_step2_multiple_jobs]) == true : false
      dep_credit = raw[:w4_dependent_credit].present? ? raw[:w4_dependent_credit] : 0
      other_income = raw[:w4_step4a_other_income].present? ? raw[:w4_step4a_other_income] : 0
      deductions = raw[:w4_step4b_deductions].present? ? raw[:w4_step4b_deductions] : 0
      extra = raw[:additional_withholding].present? ? raw[:additional_withholding] : 0
    else
      filing_status = raw[:filing_status].to_s.strip
      raise Error.new("Select a filing status", field: :filing_status) if filing_status.blank?
      if nonresident_alien && !filing_status.in?(EmployeeW4Election::NONRESIDENT_ALIEN_FILING_STATUSES)
        raise Error.new("Nonresident aliens must use Single or Married filing separately", field: :filing_status)
      end

      step2 = ActiveModel::Type::Boolean.new.cast(raw[:w4_step2_multiple_jobs]) == true
      dep_credit = raw[:w4_dependent_credit].presence || 0
      other_income = raw[:w4_step4a_other_income].presence || 0
      deductions = raw[:w4_step4b_deductions].presence || 0
      extra = raw[:additional_withholding].presence || 0
    end

    {
      filing_status: filing_status,
      allowances: 0,
      w4_step2_multiple_jobs: step2,
      w4_dependent_credit: dep_credit,
      w4_step4a_other_income: other_income,
      w4_step4b_deductions: deductions,
      additional_withholding: extra,
      w4_form_version: form_year,
      w4_signed_on: signed_on,
      w4_effective_on: effective_on,
      w4_source_reference: source_reference,
      withholding_exempt: withholding_exempt,
      exempt_tax_year: exempt_tax_year,
      nonresident_alien: nonresident_alien,
      received_on: received_on,
      receipt_method: "paper"
    }
  end

  def check_no_identifiers!(value, field:)
    HrTaskEvidence.reject_identifiers!(value)
  rescue HrTaskWriter::Invalid => error
    raise Error.new(error.message, field: field)
  end
end
