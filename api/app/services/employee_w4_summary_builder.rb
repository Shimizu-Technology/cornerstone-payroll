# frozen_string_literal: true

class EmployeeW4SummaryBuilder
  SOURCE_LABELS = {
    "staff" => "Staff entry",
    "client_approved" => "Client request (approved)",
    "client_direct" => "Client manager entry",
    "employee_creation" => "Initial hire entry",
    "legacy_profile" => "Legacy profile",
    "quickbooks_history" => "QuickBooks history",
    "default_withholding" => "Default withholding"
  }.freeze

  APPROVAL_STATUS_LABELS = {
    "approved" => "Approved by Cornerstone",
    "verified" => "Verified by Cornerstone",
    "pending_verification" => "Pending Cornerstone verification",
    "returned_to_client" => "Returned to client for confirmation",
    "superseded" => "Superseded",
    "staff_recorded" => "Entered by Cornerstone staff",
    "default_withholding" => "Temporary default withholding",
    "imported" => "Imported historical record"
  }.freeze

  CHANGE_REQUEST_REASON_PATTERN = /\AApproved client employee change request #(\d+)\z/
  EXEMPT_PATTERN = /\b(?<!non-)(?<!non )(?<!not )exempt\b/i
  SSN_TEXT_PATTERN = /\b\d{3}[-\s]?\d{2}[-\s]?(\d{4})\b/
  EIN_TEXT_PATTERN = /\b\d{2}-\d{3}(\d{4})\b/

  def self.parse_pay_date(raw_date)
    return PayrollBusinessClock.today if raw_date.blank?

    text = raw_date.to_s.strip
    raise ArgumentError, "Enter pay_date in YYYY-MM-DD format" unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(text)
  rescue Date::Error
    raise ArgumentError, "Enter a valid pay_date in YYYY-MM-DD format"
  end

  def self.mask_tax_ids_in_text(value)
    return nil if value.blank?

    value.to_s
      .gsub(SSN_TEXT_PATTERN, '***-**-\1')
      .gsub(EIN_TEXT_PATTERN, '**-***\1')
  end

  def initialize(employee:, as_of_pay_date: PayrollBusinessClock.today, audience: :staff)
    @employee = employee
    @as_of_pay_date = as_of_pay_date.to_date
    @audience = audience.to_sym
  end

  def call
    today = PayrollBusinessClock.today
    base = {
      applicable: !employee.contractor?,
      audience: audience.to_s,
      as_of_pay_date: as_of_pay_date.iso8601,
      guam_today: today.iso8601,
      company: {
        id: employee.company_id,
        name: employee.company.name
      },
      employee: serialize_employee_identity
    }

    unless base[:applicable]
      return base.merge(
        effective_election: nil,
        upcoming_election: nil,
        elections: [],
        exempt_renewal: empty_exempt_renewal,
        completeness_hints: [],
        linked_documents: [],
        withholding_requirement: nil
      )
    end

    elections = employee.employee_w4_elections.includes(:created_by).recent_first.to_a
    effective_record = employee.w4_election_on(as_of_pay_date)
    upcoming_record = elections
      .select { |record| record.effective_on > as_of_pay_date }
      .min_by { |record| [ record.effective_on, record.id ] }

    change_requests_by_id = load_change_requests(elections)
    verification_items_by_election_id = load_verification_items(elections)

    serialized_elections = elections.map do |record|
      serialize_election(
        record,
        all_elections: elections,
        effective_record: effective_record,
        change_requests_by_id: change_requests_by_id,
        verification_items_by_election_id: verification_items_by_election_id
      )
    end

    effective_serialized = serialized_elections.find { |item| item[:id] == effective_record&.id }
    upcoming_serialized = serialized_elections.find { |item| item[:id] == upcoming_record&.id }
    requirement = employee.employee_document_requirements
      .includes(:client_document, :reviewed_by)
      .find_by(company_id: employee.company_id, requirement_type: "withholding_election")

    base.merge(
      effective_election: effective_serialized,
      upcoming_election: upcoming_serialized,
      elections: serialized_elections,
      exempt_renewal: build_exempt_renewal_summary(serialized_elections, effective_serialized),
      completeness_hints: top_level_completeness_hints(effective_serialized, serialized_elections),
      linked_documents: load_linked_documents(requirement),
      withholding_requirement: serialize_requirement(requirement)
    )
  end

  private

  attr_reader :employee, :as_of_pay_date, :audience

  def client_audience?
    audience == :client
  end

  def serialize_employee_identity
    last4 = employee.ssn_last_four
    {
      id: employee.id,
      full_name: employee.full_name,
      status: employee.status,
      employment_type: employee.employment_type,
      hire_date: employee.hire_date&.iso8601,
      department_name: employee.department&.name,
      ssn_last_four: last4,
      ssn_masked: last4.present? ? "***-**-#{last4}" : nil
    }
  end

  def load_change_requests(elections)
    ids = elections.filter_map do |record|
      next unless record.source == "client_approved"

      match = CHANGE_REQUEST_REASON_PATTERN.match(record.reason.to_s.strip)
      match[1].to_i if match
    end.uniq
    return {} if ids.empty?

    EmployeeChangeRequest
      .where(company_id: employee.company_id, employee_id: employee.id, id: ids)
      .includes(:requested_by, :reviewed_by)
      .index_by(&:id)
  end

  def load_verification_items(elections)
    election_ids = elections.map(&:id)
    return {} if election_ids.empty?

    items = EmployeeVerificationItem
      .where(
        company_id: employee.company_id,
        employee_id: employee.id,
        source_record_type: "EmployeeW4Election",
        source_record_id: election_ids
      )
      .includes(:source_actor, :verified_by)
      .order(created_at: :desc, id: :desc)
      .to_a

    items.each_with_object({}) do |item, map|
      map[item.source_record_id] ||= item
    end
  end

  def serialize_election(record, all_elections:, effective_record:, change_requests_by_id:, verification_items_by_election_id:)
    attribution = resolve_attribution(
      record,
      change_requests_by_id: change_requests_by_id,
      verification_items_by_election_id: verification_items_by_election_id
    )
    exempt_claim = build_election_exempt_claim(record, all_elections: all_elections)
    hints = build_election_hints(record, exempt_claim: exempt_claim)
    status = election_status_for_pay_date(record, effective_record: effective_record)

    {
      id: record.id,
      effective_on: record.effective_on.iso8601,
      in_effect_for_pay_date: record.id == effective_record&.id,
      status_for_pay_date: status,
      filing_status: record.filing_status,
      w4_form_version: record.w4_form_version,
      w4_signed_on: record.w4_signed_on&.iso8601,
      w4_step2_multiple_jobs: record.w4_step2_multiple_jobs,
      w4_dependent_credit: record.w4_dependent_credit.to_f,
      w4_step4a_other_income: record.w4_step4a_other_income.to_f,
      w4_step4b_deductions: record.w4_step4b_deductions.to_f,
      additional_withholding: record.additional_withholding.to_f,
      allowances: record.allowances,
      source: record.source,
      source_label: SOURCE_LABELS.fetch(record.source, record.source.humanize),
      w4_source_reference: self.class.mask_tax_ids_in_text(record.w4_source_reference),
      reason: self.class.mask_tax_ids_in_text(record.reason),
      created_at: record.created_at.iso8601,
      entered_by_name: attribution[:entered_by_name],
      approved_by_name: attribution[:approved_by_name],
      approved_at: attribution[:approved_at],
      approval_status: attribution[:approval_status],
      approval_status_label: APPROVAL_STATUS_LABELS.fetch(attribution[:approval_status], attribution[:approval_status].humanize),
      exempt_claim: exempt_claim,
      completeness_hints: hints
    }
  end

  def election_status_for_pay_date(record, effective_record:)
    return "active" if record.id == effective_record&.id
    return "upcoming" if record.effective_on > as_of_pay_date
    return "signed_after_pay_date" if record.w4_signed_on.present? && record.w4_signed_on > as_of_pay_date

    "superseded"
  end

  def resolve_attribution(record, change_requests_by_id:, verification_items_by_election_id:)
    if record.source == "client_approved"
      match = CHANGE_REQUEST_REASON_PATTERN.match(record.reason.to_s.strip)
      change_request = match ? change_requests_by_id[match[1].to_i] : nil
      return {
        entered_by_name: change_request&.requested_by&.name || record.created_by&.name,
        approved_by_name: change_request&.reviewed_by&.name || record.created_by&.name,
        approved_at: (change_request&.reviewed_at || record.created_at)&.iso8601,
        approval_status: "approved"
      }
    end

    verification = verification_items_by_election_id[record.id]
    if verification
      return {
        entered_by_name: verification.source_actor&.name || record.created_by&.name,
        approved_by_name: verification.status == "verified" ? verification.verified_by&.name : nil,
        approved_at: verification.status == "verified" ? verification.verified_at&.iso8601 : nil,
        approval_status: verification.status
      }
    end

    case record.source
    when "client_direct"
      {
        entered_by_name: record.created_by&.name,
        approved_by_name: nil,
        approved_at: nil,
        approval_status: "pending_verification"
      }
    when "staff", "employee_creation"
      {
        entered_by_name: record.created_by&.name,
        approved_by_name: record.created_by&.name,
        approved_at: record.created_at.iso8601,
        approval_status: "staff_recorded"
      }
    when "default_withholding"
      {
        entered_by_name: record.created_by&.name,
        approved_by_name: record.created_by&.name,
        approved_at: record.created_at.iso8601,
        approval_status: "default_withholding"
      }
    else
      {
        entered_by_name: record.created_by&.name,
        approved_by_name: nil,
        approved_at: nil,
        approval_status: "imported"
      }
    end
  end

  def exempt_claimed?(record)
    return false if record.source == "default_withholding"

    [ record.w4_source_reference, record.reason ].any? { |text| text.present? && EXEMPT_PATTERN.match?(text.to_s) }
  end

  def build_election_exempt_claim(record, all_elections:)
    unless exempt_claimed?(record)
      return {
        claimed: false,
        exempt_year: nil,
        renewal_year: nil,
        renewal_due_on: nil,
        renewal_status: "none",
        notice: nil
      }
    end

    exempt_year = (record.w4_signed_on || record.effective_on).year
    renewal_year = exempt_year + 1
    renewal_due_on = Date.new(renewal_year, 2, 15)
    renewed_by_later = all_elections.any? do |candidate|
      next false if candidate.id == record.id
      next false if candidate.source == "default_withholding"

      candidate_year = (candidate.w4_signed_on || candidate.effective_on).year
      candidate_year >= renewal_year && candidate.effective_on > record.effective_on
    end

    status = if renewed_by_later
      "renewed"
    elsif as_of_pay_date > renewal_due_on
      "overdue"
    else
      "renewal_required"
    end

    notice = case status
    when "renewed"
      "#{exempt_year} exempt election was followed by a #{renewal_year} Form W-4 election."
    when "overdue"
      "#{exempt_year} exempt status expired after Feb 15, #{renewal_year}. Collect a new signed paper Form W-4 (#{renewal_year} exempt renewals stay on paper)."
    else
      holiday_note = renewal_year == 2027 ? " Confirm Feb 15 vs Feb 16 holiday rule with DRT." : ""
      "#{exempt_year} exempt election requires a new signed paper Form W-4 by Feb 15, #{renewal_year}.#{holiday_note} #{renewal_year} exempt renewals stay on paper."
    end

    {
      claimed: true,
      exempt_year: exempt_year,
      renewal_year: renewal_year,
      renewal_due_on: renewal_due_on.iso8601,
      renewal_status: status,
      notice: notice
    }
  end

  def build_election_hints(record, exempt_claim:)
    hints = []

    if record.source == "default_withholding"
      hints << {
        code: "default_withholding_active",
        severity: "warning",
        message: "Default withholding is in effect (Single, no adjustments). Collect and enter a signed paper Form W-4."
      }
      return hints
    end

    if record.w4_signed_on.blank?
      hints << {
        code: "missing_signed_date",
        severity: "warning",
        message: "Signed date is not recorded. Confirm the signature date on the paper Form W-4."
      }
    else
      if record.w4_form_version > record.w4_signed_on.year
        hints << {
          code: "edition_after_signed_year",
          severity: "warning",
          message: "Form edition (#{record.w4_form_version}) is later than the signing year (#{record.w4_signed_on.year}). Verify the edition printed on the paper W-4."
        }
      elsif record.w4_form_version < record.w4_signed_on.year
        hints << {
          code: "edition_older_than_signed_year",
          severity: "info",
          message: "Form edition (#{record.w4_form_version}) is older than the signing year (#{record.w4_signed_on.year}). Confirm the employee signed the current-year edition."
        }
      end

      if record.effective_on < record.w4_signed_on
        hints << {
          code: "effective_before_signed",
          severity: "warning",
          message: "Effective date (#{record.effective_on.iso8601}) is before the signed date (#{record.w4_signed_on.iso8601}). Payroll only applies this election on or after the signed date."
        }
      end
    end

    if record.w4_form_version < Employee::MIN_SUPPORTED_W4_FORM_VERSION
      hints << {
        code: "pre_2020_edition",
        severity: "warning",
        message: "Uses a pre-2020 Form W-4 edition (#{record.w4_form_version}). Collect a 2020 or newer paper Form W-4 if withholding changes."
      }
    end

    if record.w4_signed_on.blank? && record.w4_source_reference.blank?
      hints << {
        code: "missing_source_evidence",
        severity: "warning",
        message: "Neither a signed date nor a source reference is recorded for this election."
      }
    end

    step3 = record.w4_dependent_credit.to_d
    if step3.positive?
      if (step3 % 1).nonzero?
        hints << {
          code: "step3_not_whole_dollars",
          severity: "warning",
          message: "Step 3 dependent credit ($#{format('%.2f', step3)}) includes cents. Form W-4 Step 3 is entered in whole dollars; verify against the paper form."
        }
      elsif (step3.to_i % 500).nonzero?
        hints << {
          code: "step3_non_standard_increment",
          severity: "info",
          message: "Step 3 dependent credit ($#{step3.to_i}) is not a multiple of $500. Confirm whether other tax credits are included on the paper W-4."
        }
      end
    end

    if exempt_claim[:claimed]
      if exempt_claim[:renewal_status] == "overdue"
        hints << {
          code: "exempt_renewal_overdue",
          severity: "warning",
          message: exempt_claim[:notice]
        }
      elsif exempt_claim[:renewal_status] == "renewal_required"
        hints << {
          code: "exempt_renewal_required",
          severity: "warning",
          message: exempt_claim[:notice]
        }
      end

      has_step_adjustments = record.w4_step2_multiple_jobs ||
        record.w4_dependent_credit.to_d.positive? ||
        record.w4_step4a_other_income.to_d.positive? ||
        record.w4_step4b_deductions.to_d.positive? ||
        record.additional_withholding.to_d.positive?
      if has_step_adjustments
        hints << {
          code: "exempt_with_adjustments",
          severity: "warning",
          message: "Exempt is noted alongside Step 2–4 entries. On Form W-4, employees claiming exempt leave Steps 2–4 blank."
        }
      end

      hints << {
        code: "exempt_paper_verification",
        severity: "info",
        message: "This summary flags exempt notes for review and does not change payroll withholding calculation."
      }
    end

    hints
  end

  def build_exempt_renewal_summary(serialized_elections, effective_serialized)
    candidate = if effective_serialized&.dig(:exempt_claim, :claimed)
      effective_serialized
    else
      serialized_elections.find do |item|
        item.dig(:exempt_claim, :claimed) && item.dig(:exempt_claim, :renewal_status).in?(%w[renewal_required overdue])
      end
    end

    return empty_exempt_renewal unless candidate

    claim = candidate[:exempt_claim]
    flagged = claim[:renewal_status].in?(%w[renewal_required overdue])
    {
      flagged: flagged,
      election_id: candidate[:id],
      exempt_year: claim[:exempt_year],
      renewal_year: claim[:renewal_year],
      renewal_due_on: claim[:renewal_due_on],
      status: claim[:renewal_status],
      paper_only: true,
      notice: claim[:notice]
    }
  end

  def empty_exempt_renewal
    {
      flagged: false,
      election_id: nil,
      exempt_year: nil,
      renewal_year: nil,
      renewal_due_on: nil,
      status: "none",
      paper_only: true,
      notice: nil
    }
  end

  def top_level_completeness_hints(effective_serialized, serialized_elections)
    return effective_serialized[:completeness_hints] if effective_serialized

    if serialized_elections.empty?
      [ {
        code: "no_election_recorded",
        severity: "warning",
        message: "No dated Form W-4 election is on file. Collect a signed paper Form W-4 before the next payroll."
      } ]
    else
      [ {
        code: "no_election_for_pay_date",
        severity: "warning",
        message: "No recorded Form W-4 election is in effect for pay date #{as_of_pay_date.iso8601}. Payroll uses IRS Pub 15-T default withholding when no election is in effect."
      } ]
    end
  end

  def load_linked_documents(requirement)
    docs = ClientDocument
      .where(company_id: employee.company_id, employee_id: employee.id, category: "employee_onboarding")
      .includes(:uploaded_by)
      .recent_first
    docs = client_audience? ? docs.active.client_visible : docs.active
    doc_list = docs.limit(10).to_a

    requirement_doc = requirement&.client_document
    if requirement_doc &&
        requirement_doc.company_id == employee.company_id &&
        requirement_doc.employee_id == employee.id &&
        (!client_audience? || (requirement_doc.visible_to_client? && !requirement_doc.archived?)) &&
        doc_list.none? { |doc| doc.id == requirement_doc.id }
      doc_list.unshift(requirement_doc)
    end

    doc_list.map do |doc|
      {
        id: doc.id,
        title: doc.title,
        file_name: doc.file_name,
        category: doc.category,
        created_at: doc.created_at.iso8601,
        uploaded_by_name: doc.uploaded_by&.name,
        visible_to_client: doc.visible_to_client?,
        archived: doc.archived?,
        preview_available: doc.preview_available?(staff_read: !client_audience?),
        linked_to_requirement: requirement_doc&.id == doc.id
      }
    end
  end

  def serialize_requirement(requirement)
    return nil unless requirement

    doc = requirement.client_document
    doc_visible = doc.present? && (!client_audience? || (doc.visible_to_client? && !doc.archived?))
    {
      id: requirement.id,
      status: requirement.status,
      label: requirement.label,
      reviewed_at: requirement.reviewed_at&.iso8601,
      reviewed_by_name: client_audience? ? nil : requirement.reviewed_by&.name,
      client_document_id: doc_visible ? doc.id : nil,
      document_title: doc_visible ? doc.title : nil
    }
  end
end
