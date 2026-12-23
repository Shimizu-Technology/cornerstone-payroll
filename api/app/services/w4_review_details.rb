# frozen_string_literal: true

class W4ReviewDetails
  FORM_FIELDS = {
    "filing_status" => "Filing status", "w4_step2_multiple_jobs" => "Multiple jobs or spouse works",
    "w4_dependent_credit" => "Dependent and other credits", "w4_step4a_other_income" => "Other income",
    "w4_step4b_deductions" => "Deductions", "additional_withholding" => "Extra withholding",
    "withholding_exempt" => "Exempt from withholding", "nonresident_alien" => "Nonresident alien"
  }.freeze
  FILING_STATUS_LABELS = {
    "single" => "Single", "married" => "Married filing jointly",
    "married_separate" => "Married filing separately", "head_of_household" => "Head of household"
  }.freeze
  ADDRESS_FIELDS = %w[address_line1 address_line2 city state zip].freeze

  def initialize(request, actor:)
    @request = request
    @employee = request.employee
    @actor = actor
    @review = request.w4_timing
  end

  def summary
    {
      id: request.id, employee_id: employee.id, employee_name: employee.full_name, company_name: request.company.name,
      status: request.status, received_on: review.received_on, due_on: review.due_on,
      apply_by: W4PaperEntryService.serialize_target(review.timing.apply_by), attention: review.attention_needed?,
      signing_mode: signature ? signature.signing_mode : "paper",
      emailed_link: signature&.emailed_link? || false,
      changes: comparison(default_date).select { |entry| entry[:before] != entry[:after] },
      flags: flags
    }
  end

  def detail
    default = review.default_target
    summary.merge(
      can_review: can_review?, can_apply: can_apply?, can_download_agency_copy: can_download_agency_copy?,
      apply_blocked_reason: (W4ReviewDecision::STAFF_REVIEW_ONLY if can_review? && !can_apply?),
      assisted_details: assisted_details,
      lock_in_grid: lock_in_grid,
      comparison: comparison(request.pending? ? default_date : review.timing.today),
      scan_upload_ids: scan_upload_ids, can_download_scan: can_download_scan?, form_year: request.proposed_changes["w4_form_version"],
      signed_on: request.proposed_changes["w4_signed_on"], original_location: request.proposed_changes["w4_source_reference"],
      rejection: (JSON.parse(request.review_notes) if request.rejected? && request.review_notes.present?),
      timing: {
        default_effective_on: default&.effective_on, default_pay_date: default&.pay_date,
        conflict: W4PaperEntryService.serialize_conflict(review.conflict),
        unavailable_reason: unavailable_reason,
        targets: review.targets.map { |target| serialize_target(target) }
      }
    )
  end

  private

  attr_reader :request, :employee, :actor, :review

  def signature = request.employee_w4_signature

  def default_date = review.default_target&.pay_date || review.default_target&.effective_on || review.timing.today

  def unavailable_reason
    return unless request.pending? && review.targets.empty? && !review.conflict

    edition = W4FormEdition.for(request.proposed_changes["exempt_tax_year"])
    if edition&.exemption_expired_on?(review.timing.today)
      "This exemption has expired. Ask for a current W-4 before changing withholding."
    else
      "There is no eligible payroll for this form. Check the pay dates or ask for a corrected W-4."
    end
  end

  def scan_upload_ids
    return [] unless ModuleSwitch.on?(request.company, EmployeeSignedFormUpload::SWITCH_KEY)

    request.signed_form_uploads.where(company_id: request.company_id, employee_id: employee.id)
      .where.not(id: request.signed_form_uploads.where.not(replaces_upload_id: nil).select(:replaces_upload_id)).pluck(:id)
  end

  def can_review?
    return @can_review if defined?(@can_review)

    @can_review = request.pending? && request.reviewable_by?(actor)
  end

  def can_apply?
    can_review? && request.w4_approvable_by?(actor)
  end

  def can_download_scan?
    !actor&.client? || ClientManagerPolicy.scan_copy_denial(actor, request.company).nil?
  end

  def can_download_agency_copy?
    signature.present? && EmployeeTaxIdHistory.full_copy_allowed?(actor, request.company)
  end

  def assisted_details
    return unless signature&.assisted_in_person?

    {
      facilitator_name: signature.assisted_by_user&.name,
      facilitator_role: signature.assisted_by_role,
      assisted_id_type: signature.assisted_id_type,
      assisted_id_type_label: EmployeeW4AssistedSession.id_type_label(signature.assisted_id_type),
      assisted_id_attested_at: signature.assisted_id_attested_at&.utc&.iso8601,
      assisted_handoff_at: signature.assisted_handoff_at&.utc&.iso8601
    }
  end

  def lock_in_grid(date = default_date)
    letter = W4WithholdingLetterTimeline.new(employee).active_on(date)
    return unless letter

    W4WithholdingComparison.new(employee: employee, as_of: date).call(request.proposed_changes, letter.election_values)
  end

  def flags
    identity = signature&.payload || request.original_values.fetch("paper_identity", {})
    data = request.proposed_changes
    list = []
    list << "Locked by tax agency" if W4WithholdingLetterTimeline.new(employee).active_on(default_date)
    list << "Nonresident alien" if data["nonresident_alien"] == true
    list << "Exempt" if data["withholding_exempt"] == true
    list << "Multiple jobs or spouse works" if data["w4_step2_multiple_jobs"] == true
    list << "Off-island address" if identity["state"].present? && identity["state"] != "GU"
    if identity.present? && ADDRESS_FIELDS.any? { |key| identity[key].to_s.strip != employee.public_send(key).to_s.strip }
      list << "Address differs from employee record"
    end
    list
  end

  def serialize_target(target)
    date = target.pay_date || target.effective_on
    current = employee.w4_election_on(date)
    original = W4ReviewDecision.new(request).original_election_on(date)
    W4PaperEntryService.serialize_target(target).merge(
      current_election_id: current&.id,
      needs_confirmation: original&.id != current&.id,
      changes: comparison(date),
      withholding_preview: withholding_preview(target),
      lock_in_grid: lock_in_grid(date),
      late: review.late_application?(target.effective_on)
    )
  end

  def comparison(date)
    before = election_values_on(date)
    after = request.proposed_changes
    FORM_FIELDS.map do |field, label|
      { label: label, before: display(field, before), after: display(field, after) }
    end
  end

  def election_values_on(date)
    election = employee.w4_election_on(date)
    if election
      election.profile_attributes.merge(election.election_only_attributes).stringify_keys
    else
      EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.stringify_keys
    end
  end

  def display(field, values)
    value = values[field]
    if field == "filing_status"
      return "Blank (exempt; Single placeholder)" if values["withholding_exempt"] == true

      return FILING_STATUS_LABELS.fetch(value, "Unavailable")
    end
    return value == true ? "Yes" : "No" if field.in?(%w[w4_step2_multiple_jobs withholding_exempt nonresident_alien])

    format("$%.2f", value.to_d)
  end

  def withholding_preview(target)
    date = target.pay_date || target.effective_on
    saved_item = regular_payroll_items.where(pay_period_id: target.runs.filter_map { |run| run.pay_period&.id }).order(:id).last
    basis_date = saved_item&.pay_period&.end_date || target.runs.find { |run| run.run_purpose == "regular" }&.end_date || date
    basis = employee.payroll_compensation_on(basis_date)
    frequency = basis.pay_frequency
    gross = preview_gross(basis, saved_item, date)
    return { unavailable: "Enter positive pay for this payroll to estimate withholding." } unless gross&.positive?

    before = election_values_on(date)
    after = request.proposed_changes
    if before["nonresident_alien"] == true || after["nonresident_alien"] == true
      return { unavailable: "Nonresident alien withholding is entered manually." }
    end

    { before: withholding(before, gross, frequency, date), after: withholding(after, gross, frequency, date), gross: gross.round(2).to_f }
  rescue AnnualTaxConfig::UnverifiedTaxYearError, ArgumentError, KeyError
    { unavailable: "Verified tax rules and pay setup are required to estimate withholding." }
  end

  def preview_gross(basis, saved_item, date)
    return if basis.employment_type == "contractor"
    if saved_item
      return item_gross(saved_item) if basis.employment_type == "hourly"

      gross = saved_item.gross_pay.to_d
      return gross unless saved_item.pay_period.draft? && gross.zero?
    end

    case basis.employment_type
    when "hourly"
      prior = regular_payroll_items.where(pay_periods: { pay_date: ..date, status: %w[calculated approved committed] })
        .where("payroll_items.gross_pay > 0").order("pay_periods.pay_date DESC", id: :desc).first
      item_gross(prior) if prior
    when "salary"
      return if basis.salary_type == "variable"

      rate = basis.pay_rate.to_d
      basis.salary_type == "annual" ? rate / GuamTaxCalculatorV2::PAY_FREQUENCIES.fetch(basis.pay_frequency) : rate
    end
  end

  def regular_payroll_items
    PayrollItem.financially_reportable.where(company_id: employee.company_id, employee_id: employee.id)
      .where.not(employment_type: "contractor")
      .joins(:pay_period).includes(:pay_period)
      .merge(PayPeriod.reportable_periods.without_training_baselines.where(run_purpose: "regular", parallel_run: false))
  end

  def item_gross(item)
    gross = item.gross_pay.to_d
    return gross unless item.pay_period.draft? && gross.zero?

    hours_by_rate = item.wage_rate_hours.presence || [ {
      "rate" => item.pay_rate, "regular_hours" => item.hours_worked, "overtime_hours" => item.overtime_hours,
      "pto_hours" => item.pto_hours, "holiday_hours" => item.holiday_hours
    } ]
    hours_by_rate.sum do |entry|
      regular = entry["regular_hours"].to_d + entry["pto_hours"].to_d + entry["holiday_hours"].to_d
      entry["rate"].to_d * (regular + entry["overtime_hours"].to_d * 1.5.to_d)
    end
  end

  def withholding(values, gross, frequency, date)
    return 0.0 if values["withholding_exempt"] == true

    calculator = GuamTaxCalculatorV2.new(tax_year: date.year, filing_status: values["filing_status"], pay_frequency: frequency,
      w4_step2_multiple_jobs: values["w4_step2_multiple_jobs"], w4_step4a_other_income: values["w4_step4a_other_income"],
      w4_step4b_deductions: values["w4_step4b_deductions"], w4_form_version: values["w4_form_version"],
      withholding_exempt: values["withholding_exempt"])
    (calculator.calculate(gross_pay: gross, w4_dependent_credit: values["w4_dependent_credit"].to_d).fetch(:withholding) +
      values["additional_withholding"].to_d).round(2).to_f
  end
end
