# frozen_string_literal: true

class W4ReviewDetails
  FORM_FIELDS = {
    "filing_status" => "Filing status", "w4_step2_multiple_jobs" => "Multiple jobs or spouse works",
    "w4_dependent_credit" => "Dependent and other credits", "w4_step4a_other_income" => "Other income",
    "w4_step4b_deductions" => "Deductions", "additional_withholding" => "Extra withholding",
    "withholding_exempt" => "Exempt from withholding", "nonresident_alien" => "Nonresident alien"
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
      signing_mode: signature ? signature.try(:signing_mode) || "self_service" : "paper",
      changes: comparison(default_date).select { |entry| entry[:before] != entry[:after] },
      flags: flags
    }
  end

  def detail
    default = review.default_target
    summary.merge(
      can_review: request.pending? && request.reviewable_by?(actor), can_download_agency_copy: can_download_agency_copy?,
      scan_upload_ids: scan_upload_ids, form_year: request.proposed_changes["w4_form_version"],
      signed_on: request.proposed_changes["w4_signed_on"], original_location: request.proposed_changes["w4_source_reference"],
      rejection: (JSON.parse(request.review_notes) if request.rejected? && request.review_notes.present?),
      timing: {
        default_effective_on: default&.effective_on, default_pay_date: default&.pay_date,
        conflict: (W4PaperEntryService.serialize_conflict(review.conflict))
      }.merge(targets: review.targets.map { |target| serialize_target(target) })
    )
  end

  private

  attr_reader :request, :employee, :actor, :review

  def signature = request.employee_w4_signature

  def default_date = review.default_target&.pay_date || review.default_target&.effective_on || review.received_on

  def scan_upload_ids
    return [] unless ModuleSwitch.on?(request.company, EmployeeSignedFormUpload::SWITCH_KEY)

    request.signed_form_uploads.where(company_id: request.company_id, employee_id: employee.id)
      .where.not(id: request.signed_form_uploads.where.not(replaces_upload_id: nil).select(:replaces_upload_id)).pluck(:id)
  end

  def can_download_agency_copy?
    signature.present? && Current.view_as_grant.nil? &&
      StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: request.company)
  end

  def flags
    identity = signature&.payload || request.original_values.fetch("paper_identity", {})
    data = request.proposed_changes
    list = []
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
      withholding_preview: withholding_preview(date),
      late: review.late_application?(target.effective_on)
    )
  end

  def comparison(date)
    before = election_values_on(date)
    after = request.proposed_changes
    FORM_FIELDS.map do |field, label|
      { label: label, before: display(field, before[field]), after: display(field, after[field]) }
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

  def display(field, value)
    return value.to_s.humanize if field == "filing_status"
    return value == true ? "Yes" : "No" if field.in?(%w[w4_step2_multiple_jobs withholding_exempt nonresident_alien])

    format("$%.2f", value.to_d)
  end

  def withholding_preview(date)
    basis = employee.payroll_compensation_on(date)
    rate = basis.pay_rate.to_d
    frequency = basis.pay_frequency
    periods = GuamTaxCalculatorV2::PAY_FREQUENCIES.fetch(frequency)
    gross = case basis.employment_type
    when "hourly"
      # Prefer scheduled hours for the selected run, then the most recent
      # recorded regular paycheck's hours. Variable pay needs a saved run.
      hours = latest_regular_hours(date)
      return { unavailable: "No recorded regular-pay hours are available for this estimate." } if hours.nil?

      rate * hours
    else
      return { unavailable: "Enter pay for this payroll to estimate withholding." } if basis.salary_type == "variable"

      basis.salary_type == "annual" ? rate / periods : rate
    end
    before = election_values_on(date)
    after = request.proposed_changes
    if before["nonresident_alien"] == true || after["nonresident_alien"] == true
      return { unavailable: "Nonresident alien withholding is entered manually." }
    end

    { before: withholding(before, gross, frequency, date), after: withholding(after, gross, frequency, date), gross: gross.round(2).to_f }
  rescue AnnualTaxConfig::UnverifiedTaxYearError, ArgumentError, KeyError
    { unavailable: "Verified tax rules and pay setup are required to estimate withholding." }
  end

  def latest_regular_hours(date)
    PayrollItem.financially_reportable.where(company_id: employee.company_id, employee_id: employee.id)
      .joins(:pay_period).where(pay_periods: { run_purpose: "regular", pay_date: ..date })
      .where("payroll_items.hours_worked > 0").order("pay_periods.pay_date DESC", id: :desc).pick(:hours_worked)
  end

  def withholding(values, gross, frequency, date)
    calculator = GuamTaxCalculatorV2.new(tax_year: date.year, filing_status: values["filing_status"], pay_frequency: frequency,
      w4_step2_multiple_jobs: values["w4_step2_multiple_jobs"], w4_step4a_other_income: values["w4_step4a_other_income"],
      w4_step4b_deductions: values["w4_step4b_deductions"], w4_form_version: values["w4_form_version"],
      withholding_exempt: values["withholding_exempt"])
    (calculator.calculate(gross_pay: gross, w4_dependent_credit: values["w4_dependent_credit"].to_d).fetch(:withholding) +
      values["additional_withholding"].to_d).round(2).to_f
  end
end
