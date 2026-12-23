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
  CLIENT_RECEIPT_FIELDS = %i[
    filing_status w4_step2_multiple_jobs w4_dependent_credit w4_step4a_other_income w4_step4b_deductions
    additional_withholding w4_form_version w4_signed_on received_on w4_effective_on withholding_exempt
    exempt_tax_year nonresident_alien w4_original_holder w4_original_location
  ].freeze

  ORIGINAL_HOLDERS = {
    "client_office" => "Client office",
    "cornerstone_file" => "Cornerstone file"
  }.freeze

  CORRECTABLE_SOURCES = %w[paper staff client_direct client_approved employee_creation].freeze
  MAX_LOCATION_LENGTH = 180
  STRICT_DECIMAL_PATTERN = /\A(?:\d+(?:\.\d+)?|\.\d+)\z/

  PreparedEntry = Data.define(:election_attrs, :original, :final_reason, :replayed_election, :target_pay_date)
  TimingPlan = Data.define(:timing, :targets, :default_target, :conflict, :prospective_correction, :original, :successor)

  class Error < StandardError
    attr_reader :field

    def initialize(message, field: :base)
      @field = field
      super(message)
    end
  end

  def self.editions_payload(as_of: PayrollBusinessClock.today)
    # Staff also need prior editions for historical paper forms and corrections.
    editions = W4FormEdition.years.filter_map do |year|
      edition = W4FormEdition.fetch(year)
      edition if edition.paper_available_on <= as_of.to_date
    end
    editions.map do |edition|
      {
        year: edition.year,
        available_on: edition.paper_available_on.iso8601,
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
    corrects_election_id: nil,
    today: PayrollBusinessClock.today,
    client_managed: false
  )
    today_date = today.to_date
    original = resolve_corrected_election_for!(employee: employee, corrects_election_id: corrects_election_id)
    received, signed = resolve_dates_for_entry!(
      received_on_raw: received_on,
      signed_on_raw: signed_on,
      original: original,
      today: today_date,
      allow_missing_signed: true
    )

    parsed_form_year = parse_form_year(form_year)
    edition = validate_edition!(form_year: parsed_form_year, signed_on: signed, today: today_date) if parsed_form_year

    parsed_hire_date = hire_date.present? ? parse_iso_date!(hire_date, field: :hire_date, label: "Hire date") : nil
    target_employee = employee || Employee.new(company: company, hire_date: parsed_hire_date)
    exempt = ActiveModel::Type::Boolean.new.cast(withholding_exempt) == true
    resolved_exempt_year = if exempt
      year = exempt_tax_year.present? ? parse_form_year(exempt_tax_year, field: :exempt_tax_year) : parsed_form_year
      validate_exempt_edition!(exempt_tax_year: year, form_year: parsed_form_year, received_on: received)
    end
    exempt_deadline = resolved_exempt_year ? W4FormEdition.for(resolved_exempt_year)&.exempt_renewal_deadline : nil

    plan = build_timing_plan!(
      employee: target_employee,
      received_on: received,
      signed_on: signed,
      form_year: edition&.year,
      first_w4: employee.nil? ? true : nil,
      withholding_exempt: exempt,
      exempt_tax_year: resolved_exempt_year,
      original: original,
      today: today_date
    )

    if client_managed
      review = W4ReviewTiming.new(employee: target_employee, values: {
        received_on: received, w4_signed_on: signed, w4_form_version: edition&.year,
        withholding_exempt: exempt, exempt_tax_year: resolved_exempt_year
      })
      plan = plan.with(targets: review.targets, default_target: review.default_target, conflict: review.conflict)
    end

    {
      first_w4: plan.timing.first_w4?,
      fixed_effective_on: plan.timing.fixed_effective_on?,
      predictable: plan.timing.predictable?,
      prospective_correction: plan.prospective_correction,
      received_on: received.iso8601,
      signed_on: signed.iso8601,
      due_on: plan.timing.due_on.iso8601,
      apply_by: serialize_target(plan.timing.apply_by),
      default_effective_on: plan.default_target&.effective_on&.iso8601,
      targets: plan.targets.map { |target| serialize_target(target, exempt_deadline: exempt_deadline) },
      conflict: serialize_conflict(plan.conflict),
      editions: editions_payload(as_of: today_date),
      original_holders: ORIGINAL_HOLDERS.map { |value, label| { value: value, label: label } }
    }
  rescue W4Timing::TimingError => error
    raise Error.new(error.message, field: :w4_effective_on)
  end

  def self.resolve_dates_for_entry!(received_on_raw:, signed_on_raw:, original:, today:, allow_missing_signed: false)
    if original.present?
      # For a paper correction, always derive signature and receipt dates from
      # the original election when present and ignore client-supplied dates.
      signed = original.w4_signed_on || (signed_on_raw.present? ? parse_iso_date!(signed_on_raw, field: :w4_signed_on, label: "Signed date") : nil)
      received = original.received_on || (received_on_raw.present? ? parse_iso_date!(received_on_raw, field: :received_on, label: "Date received") : nil)
      if signed.nil?
        raise Error.new("Signed date is required", field: :w4_signed_on) unless allow_missing_signed

        signed = received
      end
      received ||= signed
      raise Error.new("Date received is required", field: :received_on) unless received
    else
      received = parse_iso_date!(received_on_raw, field: :received_on, label: "Date received")
      signed = if signed_on_raw.present?
        parse_iso_date!(signed_on_raw, field: :w4_signed_on, label: "Signed date")
      elsif allow_missing_signed
        received
      else
        raise Error.new("Signed date is required", field: :w4_signed_on)
      end
    end

    raise Error.new("Date received can't be after today", field: :received_on) if received > today
    raise Error.new("Signed date can't be after today", field: :w4_signed_on) if signed > today
    raise Error.new("Date received can't be before the date the W-4 was signed", field: :received_on) if received < signed

    [ received, signed ]
  end

  def self.next_election_after(employee, original)
    return nil unless employee&.persisted? && original

    employee.employee_w4_elections.chronological.find do |candidate|
      next false if candidate.id == original.id
      next true if candidate.effective_on > original.effective_on
      next false if candidate.effective_on < original.effective_on

      created_cmp = candidate.created_at <=> original.created_at
      created_cmp == 1 || ((created_cmp.nil? || created_cmp.zero?) && candidate.id > original.id)
    end
  end

  def self.build_timing_plan!(
    employee:,
    received_on:,
    signed_on:,
    form_year:,
    first_w4:,
    withholding_exempt:,
    exempt_tax_year:,
    original:,
    today:
  )
    successor = next_election_after(employee, original)
    if original.present? && successor.present? && successor.effective_on == original.effective_on
      raise Error.new(
        "Election ##{original.id} has already been superseded by a newer W-4 election on #{successor.effective_on.iso8601}.",
        field: :w4_corrects_election_id
      )
    end
    lower_bound = original&.effective_on
    upper_bound = successor ? successor.effective_on - 1 : nil

    exempt_deadline = exempt_renewal_deadline_for(
      employee: employee.persisted? ? employee : nil,
      received_on: received_on,
      withholding_exempt: withholding_exempt,
      exempt_tax_year: exempt_tax_year
    )

    timing = W4Timing.new(
      employee: employee,
      received_on: received_on,
      signed_on: signed_on,
      form_year: form_year,
      first_w4: first_w4,
      exempt_deadline: exempt_deadline,
      min_effective_on: lower_bound,
      max_effective_on: upper_bound,
      today: today
    )

    prospective_correction = false
    if original.present? && timing.conflict.present?
      latest_closed = timing.latest_closed_pay_date
      prospective_received = [ received_on, lower_bound, latest_closed&.next_day ].compact.max

      if successor.present? && prospective_received >= successor.effective_on
        raise Error.new(
          "Cannot correct election ##{original.id} prospectively because a newer W-4 election already governs starting #{successor.effective_on.iso8601}.",
          field: :w4_corrects_election_id
        )
      end

      # Paper transcription correction after closed payroll (plan §3.4.4 / §3.5):
      # leave closed runs untouched (handled by corrective-paycheck workflow) and
      # compute prospective open targets starting after the latest closed pay date,
      # while preserving the original form's received_on and w4_signed_on on the row.
      timing = W4Timing.new(
        employee: employee,
        received_on: prospective_received,
        signed_on: signed_on,
        form_year: form_year,
        first_w4: false,
        exempt_deadline: exempt_deadline,
        min_effective_on: lower_bound,
        max_effective_on: upper_bound,
        today: today
      )
      prospective_correction = true
    end

    targets = timing.targets
    conflict = timing.conflict

    if original.present? && upper_bound.present? && targets.empty? && conflict.nil?
      raise Error.new(
        "Cannot correct election ##{original.id} because a newer W-4 election already governs starting #{successor.effective_on.iso8601}.",
        field: :w4_corrects_election_id
      )
    end

    if withholding_exempt && exempt_tax_year.present?
      exempt_edition = W4FormEdition.for(exempt_tax_year)
      if exempt_edition
        deadline = exempt_edition.exempt_renewal_deadline
        targets = targets.select do |target|
          target.effective_on <= deadline && (target.pay_date.nil? || target.pay_date <= deadline)
        end
        if targets.empty? && conflict.nil?
          raise Error.new(
            "#{exempt_edition.year} Form W-4 exempt claims expire after #{deadline.iso8601} and cannot take effect on a later payroll.",
            field: :w4_effective_on
          )
        end
      end
    end

    default_target = targets.find(&:all_open_drafts?) || targets.first
    TimingPlan.new(
      timing: timing,
      targets: targets,
      default_target: default_target,
      conflict: conflict,
      prospective_correction: prospective_correction,
      original: original,
      successor: successor
    )
  end

  def self.validate_edition!(form_year:, signed_on:, today:)
    raise Error.new("Select a valid Form W-4 edition year from the registry", field: :w4_form_version) unless form_year

    edition = W4FormEdition.for(form_year)
    unless edition
      raise Error.new("Form W-4 (#{form_year}) is not available for paper entry", field: :w4_form_version)
    end
    if edition.paper_available_on > today
      raise Error.new("Form W-4 (#{edition.year}) is not available yet", field: :w4_form_version)
    end
    if signed_on < edition.paper_available_on
      raise Error.new(
        "Form W-4 (#{edition.year}) was not available on #{signed_on.iso8601} (available #{edition.paper_available_on.iso8601})",
        field: :w4_form_version
      )
    end

    edition
  end

  def self.validate_exempt_edition!(exempt_tax_year:, form_year:, received_on:)
    year = exempt_tax_year || form_year
    unless year && W4FormEdition.for(year)
      raise Error.new("Select a valid Form W-4 edition year for the exempt claim", field: :exempt_tax_year)
    end
    if form_year && year != form_year
      raise Error.new("Exempt tax year must match the selected Form W-4 edition year (#{form_year})", field: :exempt_tax_year)
    end

    edition = W4FormEdition.for(year)
    if received_on > edition.exempt_renewal_deadline
      raise Error.new(
        "#{edition.year} Form W-4 exempt claims expired after #{edition.exempt_renewal_deadline.iso8601} and cannot be recorded for later payrolls.",
        field: :withholding_exempt
      )
    end

    year
  end

  def self.resolve_corrected_election_for!(employee:, corrects_election_id:)
    return nil if corrects_election_id.blank?
    raise Error.new("Original W-4 election not found", field: :w4_corrects_election_id) unless employee&.persisted?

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

  def self.serialize_target(target, exempt_deadline: nil)
    return nil unless target

    payload = {
      pay_date: target.pay_date&.iso8601,
      effective_on: target.effective_on.iso8601,
      recalculation_needed: target.recalculation_needed?,
      all_open_drafts: target.all_open_drafts?,
      runs: target.runs.map { |run| serialize_run(run) }
    }
    if target.pay_date.nil? && exempt_deadline.present?
      payload[:must_pay_on_or_before] = exempt_deadline.iso8601
    end
    payload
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

  def self.parse_form_year(raw, field: :w4_form_version)
    return nil if raw.blank?

    Integer(raw.to_s, 10)
  rescue ArgumentError
    message = field == :exempt_tax_year ? "Enter a valid exempt tax year" : "Select a valid Form W-4 edition year"
    raise Error.new(message, field: field)
  end

  def initialize(employee:, attributes:, actor:, reason: nil, corrects_election_id: nil, today: PayrollBusinessClock.today)
    @employee = employee
    @raw = attributes.to_h.symbolize_keys
    @actor = actor
    @reason = reason.to_s.strip
    @corrects_election_id = corrects_election_id.presence
    @today = today.to_date
  end

  # Receipt data is fixed on submission. The reviewer selects payroll timing
  # later, including when a closed run already makes the form late.
  def prepare_for_review!
    Current.prevent_view_as_side_effects!
    raise Error, "Form W-4 applies to W-2 employees only" if employee.contractor?

    received, signed = self.class.resolve_dates_for_entry!(
      received_on_raw: raw[:received_on], signed_on_raw: raw[:w4_signed_on], original: nil, today: today
    )
    form_year = self.class.parse_form_year(raw[:w4_form_version])
    edition = self.class.validate_edition!(form_year: form_year, signed_on: signed, today: today)
    exempt = ActiveModel::Type::Boolean.new.cast(raw[:withholding_exempt]) == true
    nra = ActiveModel::Type::Boolean.new.cast(raw[:nonresident_alien]) == true
    values = build_election_attributes(
      form_year: edition.year, signed_on: signed, received_on: received, effective_on: received,
      source_reference: build_source_reference!(location_optional: true), withholding_exempt: exempt, nonresident_alien: nra,
      exempt_tax_year: validate_exempt_year!(withholding_exempt: exempt, form_year: edition.year, received_on: received)
    )
    candidate = EmployeeW4Election.new(values.except(:w4_effective_on).merge(
      employee: employee, company: employee.company, effective_on: received, source: "paper", reason: "Paper W-4 received"
    ))
    raise ActiveRecord::RecordInvalid, candidate unless candidate.valid?

    values.except(:w4_effective_on)
  end

  def prepare!(first_w4: nil)
    Current.prevent_view_as_side_effects!
    raise Error.new("Form W-4 applies to W-2 employees only", field: :base) if employee.contractor?

    original = self.class.resolve_corrected_election_for!(employee: employee, corrects_election_id: corrects_election_id)
    received_on, signed_on = self.class.resolve_dates_for_entry!(
      received_on_raw: raw[:received_on],
      signed_on_raw: raw[:w4_signed_on],
      original: original,
      today: today,
      allow_missing_signed: false
    )

    form_year = self.class.parse_form_year(raw[:w4_form_version])
    edition = self.class.validate_edition!(form_year: form_year, signed_on: signed_on, today: today)

    withholding_exempt = ActiveModel::Type::Boolean.new.cast(raw[:withholding_exempt]) == true
    nonresident_alien = ActiveModel::Type::Boolean.new.cast(raw[:nonresident_alien]) == true

    if nonresident_alien && withholding_exempt
      raise Error.new("A nonresident alien cannot claim exempt from withholding", field: :withholding_exempt)
    end

    exempt_tax_year = validate_exempt_year!(
      withholding_exempt: withholding_exempt,
      form_year: edition.year,
      received_on: received_on
    )
    source_reference = build_source_reference!
    check_no_identifiers!(reason, field: :w4_change_reason) if reason.present?
    correction_reason = build_reason!(original: original) if original.present?

    if employee.persisted? && raw[:w4_effective_on].present?
      submitted_effective_on = self.class.parse_iso_date!(raw[:w4_effective_on], field: :w4_effective_on, label: "Effective payroll")
      replay_attrs = build_election_attributes(
        form_year: edition.year,
        signed_on: signed_on,
        received_on: received_on,
        effective_on: submitted_effective_on,
        source_reference: source_reference,
        withholding_exempt: withholding_exempt,
        exempt_tax_year: exempt_tax_year,
        nonresident_alien: nonresident_alien
      )
      replayed = find_exact_paper_replay(submitted_effective_on, replay_attrs, original: original)
      if replayed
        return PreparedEntry.new(
          election_attrs: replay_attrs,
          original: original,
          final_reason: correction_reason,
          replayed_election: replayed, target_pay_date: nil
        )
      end
    end

    final_reason = correction_reason || build_reason!(original: original)

    plan = self.class.build_timing_plan!(
      employee: employee,
      received_on: received_on,
      signed_on: signed_on,
      form_year: edition.year,
      first_w4: first_w4.nil? ? (employee.persisted? ? nil : true) : first_w4,
      withholding_exempt: withholding_exempt,
      exempt_tax_year: exempt_tax_year,
      original: original,
      today: today
    )
    raise Error.new(self.class.conflict_message(plan.conflict), field: :w4_effective_on) if plan.conflict

    effective_on = resolve_effective_on!(plan, withholding_exempt: withholding_exempt, exempt_tax_year: exempt_tax_year)
    election_attrs = build_election_attributes(
      form_year: edition.year,
      signed_on: signed_on,
      received_on: received_on,
      effective_on: effective_on,
      source_reference: source_reference,
      withholding_exempt: withholding_exempt,
      exempt_tax_year: exempt_tax_year,
      nonresident_alien: nonresident_alien
    )

    pay_date = plan.targets.find { |target| target.effective_on == effective_on }&.pay_date
    PreparedEntry.new(election_attrs: election_attrs, original: original, final_reason: final_reason,
      replayed_election: nil, target_pay_date: pay_date)
  rescue W4Timing::TimingError => error
    raise Error.new(error.message, field: :w4_effective_on)
  end

  def persist!(prepared)
    return prepared.replayed_election if prepared.replayed_election

    replayed = find_exact_paper_replay(
      prepared.election_attrs[:w4_effective_on],
      prepared.election_attrs,
      original: prepared.original
    )
    return replayed if replayed

    values = prepared.election_attrs
    begin
      W4LockInGuard.check!(employee: employee, values: values, on: values.fetch(:received_on))
      W4LockInGuard.check_payroll!(employee: employee, values: values, on: prepared.target_pay_date || values.fetch(:w4_effective_on))
    rescue W4LockInGuard::InvalidElection => error
      return W4ReviewSubmission.invalid_paper!(employee: employee, actor: actor, values: values, reason: error.reason)
    end

    election = EmployeeW4ElectionChangeService.new(
      employee: employee,
      attributes: prepared.election_attrs,
      actor: actor,
      source: "paper",
      reason: prepared.final_reason,
      election_received: true,
      force_append: true,
      corrects_election_id: prepared.original&.id
    ).call!
    # A paper W-4 is in, so an emailed W-4 link still open can't sign another.
    # Every caller (the staff paper entry and W4IntakeCoordinator's employee
    # saves) holds the company and then the employee lock here.
    if EmployeeW4Invite.where(company_id: employee.company_id, employee_id: employee.id, status: "pending").exists?
      W4Routes.close_others!(employee: employee, reason: "paper_received", actor: actor)
    end

    AuditLog.record!(
      user: actor,
      company_id: employee.company_id,
      organization_id: employee.company.organization_id,
      action: prepared.original ? "employee_w4#paper_corrected" : "employee_w4#paper_recorded",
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
        corrects_election_id: prepared.original&.id
      }.compact
    )

    W4HrTasks.complete!(employee, on: election.received_on)
    PortalNotifications.w4_paper_applied!(employee, election, pay_date: prepared.target_pay_date)
    election
  rescue EmployeeW4ElectionChangeService::Error => error
    raise Error.new(error.message, field: :w4_effective_on)
  end

  def call!
    persist!(prepare!)
  end

  private

  attr_reader :employee, :raw, :actor, :reason, :corrects_election_id, :today

  def find_exact_paper_replay(effective_on, election_attrs, original: nil)
    return nil unless employee.persisted? && effective_on.present?

    employee.employee_w4_elections.where(effective_on: effective_on).recent_first.detect do |row|
      next false if original && !correction_of?(row, original)

      exact_paper_duplicate?(row, election_attrs)
    end
  end

  def correction_of?(row, original)
    return false if row.id == original.id
    return row.corrects_election_id == original.id if row.corrects_election_id

    audited_correction_of?(row, original)
  end

  # Corrections saved before corrects_election_id existed have no link, and the
  # append-only table can't backfill them. Their correction audit event names
  # the election they corrected; the reason text is free text and proves
  # nothing, since an ordinary entry can start with the same words. Remove this
  # fallback once no election has corrects_election_id NULL and a
  # employee_w4#paper_corrected event.
  def audited_correction_of?(row, original)
    AuditLog.where(
      company_id: row.company_id,
      action: "employee_w4#paper_corrected",
      record_type: "EmployeeW4Election",
      record_id: row.id
    ).where("metadata ->> 'corrects_election_id' = ?", original.id.to_s).exists?
  end

  def correction_reason_prefix(original)
    "Correction to election ##{original.id}: "
  end

  def exact_paper_duplicate?(prior, election_attrs)
    return false unless prior
    return false unless prior.source == "paper" && prior.receipt_method == "paper"

    candidate = EmployeeW4Election.new(
      election_attrs.except(:w4_effective_on).merge(effective_on: election_attrs[:w4_effective_on], source: "paper")
    )
    compared = EmployeeW4Election::SNAPSHOT_ATTRIBUTES +
      EmployeeW4Election::ELECTION_ONLY_ATTRIBUTES +
      [ :effective_on, :received_on, :receipt_method ]

    compared.all? { |attr| comparable_value(prior.public_send(attr)) == comparable_value(candidate.public_send(attr)) }
  end

  def comparable_value(value)
    case value
    when BigDecimal, Numeric
      BigDecimal(value.to_s)
    when Date, Time, DateTime
      value.to_date.iso8601
    else
      value
    end
  end

  def validate_exempt_year!(withholding_exempt:, form_year:, received_on:)
    if withholding_exempt
      year = raw[:exempt_tax_year].present? ? Integer(raw[:exempt_tax_year].to_s, 10) : form_year
      self.class.validate_exempt_edition!(exempt_tax_year: year, form_year: form_year, received_on: received_on)
    else
      if raw[:exempt_tax_year].present?
        raise Error.new("Exempt tax year applies only when claiming exempt", field: :exempt_tax_year)
      end

      nil
    end
  rescue ArgumentError
    raise Error.new("Enter a valid exempt tax year", field: :exempt_tax_year)
  end

  def build_source_reference!(location_optional: false)
    holder = raw[:w4_original_holder].to_s.strip
    unless ORIGINAL_HOLDERS.key?(holder)
      raise Error.new("Choose where the signed paper original is kept (Client office or Cornerstone file)", field: :w4_original_holder)
    end

    location = raw[:w4_original_location].to_s.strip
    return ORIGINAL_HOLDERS.fetch(holder) if location.blank? && location_optional
    raise Error.new("Enter where the signed paper original is kept", field: :w4_original_location) if location.blank?
    if location.length > MAX_LOCATION_LENGTH
      raise Error.new("Original location must be #{MAX_LOCATION_LENGTH} characters or fewer", field: :w4_original_location)
    end

    check_no_identifiers!(location, field: :w4_original_location)
    "#{ORIGINAL_HOLDERS.fetch(holder)}: #{location}"
  end

  def build_reason!(original:)
    check_no_identifiers!(reason, field: :w4_change_reason) if reason.present?

    if original
      raise Error.new("Explain the data-entry mistake being corrected", field: :w4_change_reason) if reason.blank?

      prefix = correction_reason_prefix(original)
      reason.start_with?(prefix) ? reason : "#{prefix}#{reason}"
    elsif employee.persisted? && employee.employee_w4_elections.exists?
      raise Error.new("Explain why this W-4 election is changing", field: :w4_change_reason) if reason.blank?

      reason
    else
      reason.presence || "Initial paper W-4 received"
    end
  end

  def resolve_effective_on!(plan, withholding_exempt:, exempt_tax_year:)
    effective_on = self.class.parse_iso_date!(raw[:w4_effective_on], field: :w4_effective_on, label: "Effective payroll")

    if plan.original.present? && effective_on < plan.original.effective_on
      raise Error.new(
        "Cannot correct election ##{plan.original.id} effective before it governed on #{plan.original.effective_on.iso8601}.",
        field: :w4_effective_on
      )
    end

    if plan.successor.present? && effective_on >= plan.successor.effective_on
      raise Error.new(
        "Cannot correct election ##{corrects_election_id} effective on or after the replacement W-4 starting #{plan.successor.effective_on.iso8601}.",
        field: :w4_effective_on
      )
    end

    plan.timing.validate_effective_on!(effective_on)

    if withholding_exempt && exempt_tax_year.present?
      edition = W4FormEdition.for(exempt_tax_year)
      if edition && effective_on > edition.exempt_renewal_deadline
        raise Error.new(
          "#{edition.year} Form W-4 exempt claims expire after #{edition.exempt_renewal_deadline.iso8601} and cannot take effect on a later payroll.",
          field: :w4_effective_on
        )
      end
    end

    allowed_dates = plan.targets.map(&:effective_on)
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
    dep_credit = parse_monetary_amount!(raw[:w4_dependent_credit], field: :w4_dependent_credit)
    other_income = parse_monetary_amount!(raw[:w4_step4a_other_income], field: :w4_step4a_other_income)
    deductions = parse_monetary_amount!(raw[:w4_step4b_deductions], field: :w4_step4b_deductions)
    extra = parse_monetary_amount!(raw[:additional_withholding], field: :additional_withholding)

    if withholding_exempt
      # Form W-4 (2026): an exempt claimant completes only Steps 1(a), 1(b) and 5.
      # If caller explicitly sent non-zero Steps 2-4 or non-single filing status,
      # let those reach the model validation so invalid combinations are rejected;
      # if omitted, explicitly clear them so prior election values never carry over.
      filing_status = raw[:filing_status].presence || "single"
      step2 = raw.key?(:w4_step2_multiple_jobs) ? ActiveModel::Type::Boolean.new.cast(raw[:w4_step2_multiple_jobs]) == true : false
    else
      filing_status = raw[:filing_status].to_s.strip
      raise Error.new("Select a filing status", field: :filing_status) if filing_status.blank?
      if nonresident_alien && !filing_status.in?(EmployeeW4Election::NONRESIDENT_ALIEN_FILING_STATUSES)
        raise Error.new("Nonresident aliens must use Single or Married filing separately", field: :filing_status)
      end

      step2 = ActiveModel::Type::Boolean.new.cast(raw[:w4_step2_multiple_jobs]) == true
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

  def parse_monetary_amount!(value, field:)
    return BigDecimal("0") if value.nil?

    amount = case value
    when Integer
      BigDecimal(value)
    when BigDecimal
      raise Error.new("must be a valid non-negative number", field: field) unless value.finite?

      value
    when Float
      raise Error.new("must be a valid non-negative number", field: field) unless value.finite?

      BigDecimal(value.to_s)
    when String
      text = value.strip
      return BigDecimal("0") if text.blank?
      raise Error.new("must be a valid non-negative number", field: field) unless text.match?(STRICT_DECIMAL_PATTERN)

      BigDecimal(text)
    else
      raise Error.new("must be a valid non-negative number", field: field)
    end

    raise Error.new("must be greater than or equal to 0", field: field) if amount.negative?

    amount
  end

  def check_no_identifiers!(value, field:)
    HrTaskEvidence.reject_identifiers!(value)
  rescue HrTaskWriter::Invalid => error
    raise Error.new(error.message, field: field)
  end
end
