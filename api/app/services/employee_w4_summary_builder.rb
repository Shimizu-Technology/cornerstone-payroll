# frozen_string_literal: true

class EmployeeW4SummaryBuilder
  class InvalidPayDateError < StandardError; end

  SOURCE_LABELS = {
    "staff" => "Staff entry",
    "client_approved" => "Client request (approved)",
    "client_direct" => "Client manager entry",
    "employee_creation" => "Initial hire entry",
    "legacy_profile" => "Legacy profile",
    "quickbooks_history" => "QuickBooks history",
    "default_withholding" => "Default withholding",
    "paper" => "Paper W-4",
    "employee_esigned" => "Employee e-signed",
    "agency_lock_in" => "Tax agency lock-in",
    "agency_release" => "Tax agency release",
    "system_exempt_lapse" => "Automatic exempt lapse"
  }.freeze

  APPROVAL_STATUS_LABELS = {
    "approved" => "Approved by Cornerstone",
    "verified" => "Verified by Cornerstone",
    "pending_verification" => "Pending Cornerstone verification",
    "returned_to_client" => "Returned to client for confirmation",
    "superseded" => "Superseded",
    "staff_recorded" => "Entered by Cornerstone staff",
    "default_withholding" => "Temporary default withholding",
    "imported" => "Imported historical record",
    "employee_esigned" => "E-signed and applied by Cornerstone",
    "agency_lock_in" => "Tax agency lock-in directive",
    "agency_release" => "Tax agency release directive",
    "system_exempt_lapse" => "Automatic lapse (expired exemption)"
  }.freeze

  # Sources that explicitly capture withholding_exempt on the election row and
  # must never fall back to free-text note scanning.
  STRUCTURED_EXEMPT_SOURCES = %w[paper employee_esigned agency_lock_in agency_release system_exempt_lapse].freeze

  CHANGE_REQUEST_REASON_PATTERN = /\AApproved client employee change request #(\d+)\z/
  EXEMPT_TERM_PATTERN = /\bexempt(?:ion)?\b/i
  EXEMPT_FALSE_ALARM_PATTERNS = [
    /\b(?:non[-\s]?|not\s+(?:claiming\s+)?(?:tax\s+)?|no\s+)exempt(?:ion)?\b/i,
    /\b(?:did|does|do)\s+not\s+claim\s+(?:tax\s+)?exempt(?:ion)?\b/i,
    /\b(?:flsa|overtime|ot|salaried|salary)[-\s]+exempt\b/i,
    /\bexempt(?:ion)?\s*(?::|=|-|\bis\b)?\s*(?:no|none|false|n\/a|not\s+claimed|unchecked|blank)\b/i
  ].freeze
  EXEMPT_NEGATION_PATTERN = Regexp.union(EXEMPT_FALSE_ALARM_PATTERNS)
  W4_DOCUMENT_PATTERN = /\b(?:w[-\s]?4|withholding)\b/i
  YEAR_IN_TEXT_PATTERN = /\b(20\d{2})\b/
  SSN_TEXT_PATTERN = /(?<!\d)\d{3}[-\u2010-\u2015\u2212\s]?\d{2}[-\u2010-\u2015\u2212\s]?(\d{4})(?!\d)/
  EIN_TEXT_PATTERN = /(?<!\d)\d{2}[-\u2010-\u2015\u2212]\d{3}(\d{4})(?!\d)/

  def self.parse_pay_date(raw_date)
    return nil if raw_date.blank?

    text = raw_date.to_s.strip
    raise InvalidPayDateError, "Enter pay_date in YYYY-MM-DD format" unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(text)
  rescue Date::Error
    raise InvalidPayDateError, "Enter a valid pay_date in YYYY-MM-DD format"
  end

  def self.default_pay_date_info(company)
    today = PayrollBusinessClock.today
    scope = company.pay_periods
      .without_training_baselines
      .reportable_periods
      .where(status: %w[draft calculated approved])
      .where("pay_date >= ?", today)
    scope = scope.where(parallel_run: false) unless company.practice_copy?

    next_period = scope.order(pay_date: :asc, id: :asc).first
    if next_period
      {
        pay_date: next_period.pay_date,
        source: "next_open_pay_period",
        label: "Next open pay period",
        pay_period_id: next_period.id
      }
    else
      {
        pay_date: today,
        source: "today",
        label: "Today",
        pay_period_id: nil
      }
    end
  end

  def self.mask_tax_ids_in_text(value)
    return nil if value.blank?

    value.to_s
      .gsub(SSN_TEXT_PATTERN, '***-**-\1')
      .gsub(EIN_TEXT_PATTERN, '**-***\1')
  end

  def self.text_indicates_exempt_claim?(value)
    return false if value.blank?

    cleaned = value.to_s.dup
    EXEMPT_FALSE_ALARM_PATTERNS.each { |pattern| cleaned.gsub!(pattern, " ") }
    EXEMPT_TERM_PATTERN.match?(cleaned)
  end

  def self.text_negates_exempt_claim?(value)
    return false if value.blank?

    EXEMPT_NEGATION_PATTERN.match?(value.to_s) && !text_indicates_exempt_claim?(value)
  end

  # viewer: the client user reading a client summary, for ClientDocumentAccess.
  def initialize(employee:, as_of_pay_date: nil, audience: :staff, viewer: nil)
    @employee = employee
    @default_pay_date_info = self.class.default_pay_date_info(employee.company)
    @as_of_pay_date = (as_of_pay_date || @default_pay_date_info[:pay_date]).to_date
    @audience = audience.to_sym
    @document_access = ClientDocumentAccess.new(company: employee.company, user: viewer) if client_audience?
  end

  def call
    today = PayrollBusinessClock.today
    base = {
      applicable: !employee.contractor?,
      audience: audience.to_s,
      as_of_pay_date: as_of_pay_date.iso8601,
      guam_today: today.iso8601,
      default_pay_date: default_pay_date_info[:pay_date].iso8601,
      default_pay_date_source: default_pay_date_info[:source],
      default_pay_date_label: default_pay_date_info[:label],
      signed_form_uploads_enabled: ModuleSwitch.on?(employee.company, EmployeeSignedFormUpload::SWITCH_KEY) &&
        ModuleSwitch.on?(employee.company, W4PaperEntryService::KEY) &&
        (!client_audience? || (ModuleSwitch.on?(employee.company, "hr.w4_summary") && ModuleSwitch.on?(employee.company, "hr.checklists.client_view"))),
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
        payroll_usage: empty_payroll_usage,
        exempt_renewal: empty_exempt_renewal,
        completeness_hints: [],
        linked_documents: [],
        withholding_requirement: nil
      )
    end

    elections = employee.employee_w4_elections.includes(:created_by, :employee_w4_signature).recent_first.to_a
    @first_pay_dates = load_first_pay_dates(elections)
    history_effective_record = employee.w4_election_on(as_of_pay_date)
    payroll_usage_context = build_payroll_usage_context(
      elections: elections,
      history_effective_record: history_effective_record
    )
    effective_record = if payroll_usage_context[:has_payroll_item] && payroll_usage_context[:election_id_recorded]
      payroll_usage_context[:used_record]
    else
      history_effective_record
    end

    upcoming_record = elections
      .select { |record| record.effective_on > as_of_pay_date }
      .min_by { |record| [ record.effective_on, record.id ] }

    change_requests_by_id = load_change_requests(elections)
    verification_items_by_election_id = load_verification_items(elections)
    requirement = employee.employee_document_requirements
      .includes(:client_document, :reviewed_by)
      .find_by(company_id: employee.company_id, requirement_type: "withholding_election")
    onboarding_docs_for_scan = load_onboarding_documents_for_scan(requirement)

    exempt_election_ids = resolve_exempt_election_ids(
      elections: elections,
      change_requests_by_id: change_requests_by_id,
      verification_items_by_election_id: verification_items_by_election_id,
      onboarding_documents: onboarding_docs_for_scan
    )

    serialized_elections = elections.map do |record|
      serialize_election(
        record,
        all_elections: elections,
        effective_record: effective_record,
        history_effective_record: history_effective_record,
        payroll_usage_context: payroll_usage_context,
        change_requests_by_id: change_requests_by_id,
        verification_items_by_election_id: verification_items_by_election_id,
        exempt_election_ids: exempt_election_ids
      )
    end

    effective_serialized = serialized_elections.find { |item| item[:id] == effective_record&.id }
    upcoming_serialized = serialized_elections.find { |item| item[:id] == upcoming_record&.id }
    payroll_usage = serialize_payroll_usage(payroll_usage_context)
    possible_exempt_signal = detect_possible_exempt_signal(
      elections: elections,
      exempt_election_ids: exempt_election_ids
    )
    exempt_renewal = build_exempt_renewal_summary(
      serialized_elections,
      effective_serialized,
      possible_exempt_signal: possible_exempt_signal
    )

    base.merge(
      effective_election: effective_serialized,
      upcoming_election: upcoming_serialized,
      elections: serialized_elections,
      payroll_usage: payroll_usage,
      exempt_renewal: exempt_renewal,
      completeness_hints: top_level_completeness_hints(
        effective_serialized,
        serialized_elections,
        payroll_usage: payroll_usage,
        exempt_renewal: exempt_renewal
      ),
      linked_documents: load_linked_documents(requirement),
      withholding_requirement: serialize_requirement(requirement)
    )
  end

  private

  attr_reader :employee, :as_of_pay_date, :audience, :default_pay_date_info, :document_access

  def client_audience?
    audience == :client
  end

  def client_owner_label(user, fallback_source: nil)
    if user.present?
      return "You" if user.client?
      if user.portal_employee?
        return fallback_source.to_s == "employee_esigned" ? "Employee (electronic)" : "Employee (on paper)"
      end

      return "Cornerstone"
    end

    case fallback_source.to_s
    when "client_direct", "client_approved"
      "You"
    when "employee_esigned"
      "Employee (electronic)"
    when "system_exempt_lapse"
      "System"
    when "staff", "paper", "employee_creation", "default_withholding", "legacy_profile", "quickbooks_history",
         "agency_lock_in", "agency_release"
      "Cornerstone"
    end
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

  def eligible_pay_periods_scope
    scope = PayPeriod
      .where(company_id: employee.company_id)
      .without_training_baselines
      .reportable_periods
      .where(status: %w[calculated approved committed])
    scope = scope.where(parallel_run: false) unless employee.company.practice_copy?
    scope
  end

  def load_payroll_items_for_pay_date
    items = PayrollItem
      .financially_reportable
      .not_voided
      .joins(:pay_period)
      .includes(:pay_period, correction_for_payroll_item: :pay_period)
      .where(
        company_id: employee.company_id,
        employee_id: employee.id,
        pay_period_id: eligible_pay_periods_scope.where(pay_date: as_of_pay_date).select(:id)
      )
      .order(
        Arel.sql("CASE pay_periods.status WHEN 'committed' THEN 0 WHEN 'approved' THEN 1 ELSE 2 END ASC"),
        Arel.sql("CASE pay_periods.cycle WHEN 'regular' THEN 0 ELSE 1 END ASC"),
        Arel.sql("pay_periods.committed_at DESC NULLS LAST"),
        id: :desc
      )
      .to_a

    items.filter_map do |item|
      snapshot = payroll_item_w4_snapshot(item)
      next unless snapshot

      { item: item, snapshot: snapshot }
    end
  end

  def payroll_item_w4_snapshot(item)
    w4 = item.tax_rule_snapshot.to_h["w4"]
    return nil unless w4.is_a?(Hash) && w4.present?

    if w4.key?("election_id")
      raw_election_id = w4["election_id"]
      election_id = raw_election_id.present? ? raw_election_id.to_i : nil
      if election_id.nil?
        provenance = PayrollItemW4Provenance.call(item)
        election_id = provenance[:election_id] if provenance
      end

      return {
        election_id: election_id,
        election_source: w4["election_source"],
        election_id_recorded: true
      }
    end

    provenance = PayrollItemW4Provenance.call(item)
    if provenance && provenance[:election_id].present?
      return {
        election_id: provenance[:election_id],
        election_source: provenance[:election_source] || w4["election_source"],
        election_id_recorded: true
      }
    end

    {
      election_id: nil,
      election_source: w4["election_source"],
      election_id_recorded: false
    }
  end

  def build_payroll_usage_context(elections:, history_effective_record:)
    entries = load_payroll_items_for_pay_date
    if entries.empty?
      return {
        has_payroll_item: false,
        election_id_recorded: nil,
        used_record: nil,
        differs_from_current_history: false,
        other_runs_differ: false,
        other_runs_note: nil,
        note: nil
      }
    end

    primary = entries.first
    item = primary[:item]
    snapshot = primary[:snapshot]
    pay_period_status = item.pay_period.status
    committed = pay_period_status == "committed"
    election_id_recorded = snapshot[:election_id_recorded]

    if election_id_recorded
      used_election_id = snapshot[:election_id]
      used_record = used_election_id ? elections.find { |record| record.id == used_election_id } : nil
      differs = used_election_id != history_effective_record&.id
      summary_label = build_payroll_usage_summary_label(
        committed: committed,
        used_election_id: used_election_id,
        used_record: used_record
      )
      warning = if differs
        build_payroll_divergence_warning(
          committed: committed,
          used_election_id: used_election_id,
          used_record: used_record,
          history_effective_record: history_effective_record
        )
      end
      note = nil
    else
      used_election_id = nil
      used_record = nil
      differs = false
      summary_label = nil
      warning = nil
      note = "This paycheck was calculated before Payroll recorded which W-4 it used; showing the W-4 on record for that date."
    end

    primary_reference_id = election_id_recorded ? used_election_id : history_effective_record&.id
    other_runs_note = build_other_runs_note(entries.drop(1), primary_reference_id: primary_reference_id)

    {
      has_payroll_item: true,
      pay_period_id: item.pay_period_id,
      pay_period_status: pay_period_status,
      payroll_item_id: item.id,
      election_id_recorded: election_id_recorded,
      used_election_id: used_election_id,
      used_record: used_record,
      current_history_election_id: history_effective_record&.id,
      differs_from_current_history: differs,
      summary_label: summary_label,
      warning: warning,
      note: note,
      other_runs_differ: other_runs_note.present?,
      other_runs_note: other_runs_note
    }
  end

  def build_payroll_usage_summary_label(committed:, used_election_id:, used_record:)
    if committed
      if used_record
        "Payroll used election ##{used_election_id} for this pay date"
      elsif used_election_id
        "Payroll used election ##{used_election_id} (no longer on record)"
      else
        "Payroll used default withholding for this pay date"
      end
    elsif used_record
      "Calculated, not committed — election ##{used_election_id} for this pay date"
    elsif used_election_id
      "Calculated, not committed — election ##{used_election_id} (no longer on record)"
    else
      "Calculated, not committed — default withholding for this pay date"
    end
  end

  def build_payroll_divergence_warning(committed:, used_election_id:, used_record:, history_effective_record:)
    used_desc = if used_record
      "election ##{used_record.id} (effective #{used_record.effective_on.iso8601})"
    elsif used_election_id
      "election ##{used_election_id} (no longer on record)"
    else
      "default withholding (no election record)"
    end

    later_desc = if history_effective_record
      "A different record (election ##{history_effective_record.id}, effective #{history_effective_record.effective_on.iso8601}) was entered later and now matches this pay date in W-4 history."
    elsif used_election_id
      "Election ##{used_election_id} is no longer on record in W-4 history for this pay date."
    else
      "Current W-4 history no longer resolves to the same election for this pay date."
    end

    prefix = committed ? "Payroll used" : "Calculated, not committed payroll selected"
    "#{prefix} #{used_desc} for pay date #{as_of_pay_date.iso8601}. #{later_desc}"
  end

  def build_other_runs_note(other_entries, primary_reference_id:)
    differing = other_entries.filter_map do |entry|
      other_snapshot = entry[:snapshot]
      next unless other_snapshot[:election_id_recorded]
      next if other_snapshot[:election_id] == primary_reference_id

      {
        election_id: other_snapshot[:election_id],
        committed: entry[:item].pay_period.status == "committed"
      }
    end
    return nil if differing.empty?

    descriptions = differing.map do |entry|
      label = entry[:election_id] ? "election ##{entry[:election_id]}" : "default withholding"
      entry[:committed] ? label : "#{label} (calculated, not committed)"
    end.uniq

    if differing.size == 1
      verb = differing.first[:committed] ? "used" : "selected"
      "Another payroll run on #{as_of_pay_date.iso8601} #{verb} a different W-4 election (#{descriptions.first})."
    else
      verb = differing.any? { |entry| entry[:committed] } ? "used" : "selected"
      "Other payroll runs on #{as_of_pay_date.iso8601} #{verb} different W-4 elections (#{descriptions.join(', ')})."
    end
  end

  def empty_payroll_usage
    {
      has_payroll_item: false,
      pay_period_id: nil,
      pay_period_status: nil,
      payroll_item_id: nil,
      election_id_recorded: nil,
      used_election_id: nil,
      current_history_election_id: nil,
      differs_from_current_history: false,
      summary_label: nil,
      warning: nil,
      note: nil,
      other_runs_differ: false,
      other_runs_note: nil
    }
  end

  def serialize_payroll_usage(context)
    return empty_payroll_usage unless context[:has_payroll_item]

    {
      has_payroll_item: true,
      pay_period_id: context[:pay_period_id],
      pay_period_status: context[:pay_period_status],
      payroll_item_id: context[:payroll_item_id],
      election_id_recorded: context[:election_id_recorded],
      used_election_id: context[:used_election_id],
      current_history_election_id: context[:current_history_election_id],
      differs_from_current_history: context[:differs_from_current_history],
      summary_label: context[:summary_label],
      warning: context[:warning],
      note: context[:note],
      other_runs_differ: context[:other_runs_differ],
      other_runs_note: context[:other_runs_note]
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

  def load_onboarding_documents_for_scan(requirement)
    docs_scope = ClientDocument
      .where(company_id: employee.company_id, employee_id: employee.id, category: "employee_onboarding")
      .active
    docs_scope = document_access.scope(docs_scope) if client_audience?
    docs = docs_scope.recent_first.to_a

    requirement_doc = requirement&.client_document
    if requirement_doc &&
        requirement_doc.company_id == employee.company_id &&
        requirement_doc.employee_id == employee.id &&
        !requirement_doc.archived? &&
        (!client_audience? || document_access.visible?(requirement_doc)) &&
        docs.none? { |doc| doc.id == requirement_doc.id }
      docs.unshift(requirement_doc)
    end

    docs
  end

  def resolve_exempt_election_ids(elections:, change_requests_by_id:, verification_items_by_election_id:, onboarding_documents:)
    exempt_ids = Set.new
    explicitly_non_exempt_ids = Set.new

    elections.each do |record|
      if record.withholding_exempt?
        exempt_ids.add(record.id)
        next
      end
      if record.source == "default_withholding" || record.source.in?(STRUCTURED_EXEMPT_SOURCES)
        explicitly_non_exempt_ids.add(record.id)
        next
      end

      texts = election_note_texts(
        record,
        change_requests_by_id: change_requests_by_id,
        verification_items_by_election_id: verification_items_by_election_id
      )
      if texts.any? { |text| self.class.text_indicates_exempt_claim?(text) }
        exempt_ids.add(record.id)
      elsif texts.any? { |text| self.class.text_negates_exempt_claim?(text) }
        explicitly_non_exempt_ids.add(record.id)
      end
    end

    non_default_elections = elections.reject { |record| record.source == "default_withholding" }
    onboarding_documents.each do |doc|
      next unless self.class.text_indicates_exempt_claim?(doc.title)

      matched = match_exempt_document_to_elections(doc, non_default_elections, explicitly_non_exempt_ids)
      matched.each { |record| exempt_ids.add(record.id) }
    end

    exempt_ids
  end

  def election_note_texts(record, change_requests_by_id:, verification_items_by_election_id:)
    texts = []
    if !client_audience? || client_entered_election?(record)
      texts << record.w4_source_reference
      texts << record.reason
    end

    if record.source == "client_approved"
      match = CHANGE_REQUEST_REASON_PATTERN.match(record.reason.to_s.strip)
      change_request = match ? change_requests_by_id[match[1].to_i] : nil
      if change_request
        texts << change_request.request_notes
        texts << change_request.review_notes
        texts << change_request.proposed_changes.to_h["w4_source_reference"] if client_audience?
      end
    end

    verification = verification_items_by_election_id[record.id]
    if verification
      texts << verification.verification_note unless client_audience?
      texts << verification.return_note
      texts << verification.metadata.to_h["client_response_note"]
    end

    texts.compact
  end

  def client_entered_election?(record)
    record.source == "client_direct" || record.created_by&.client? == true
  end

  def match_exempt_document_to_elections(doc, non_default_elections, explicitly_non_exempt_ids)
    candidates = non_default_elections.reject { |record| explicitly_non_exempt_ids.include?(record.id) }
    return [] if candidates.empty?

    title_years = doc.title.to_s.scan(YEAR_IN_TEXT_PATTERN).flatten.map(&:to_i).uniq
    if title_years.any?
      return candidates.select { |record| title_years.include?(election_tax_year(record)) }
    end

    doc_date = doc.created_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date
    on_or_before = candidates.find { |record| record.effective_on <= doc_date }
    return [ on_or_before ] if on_or_before

    same_year = candidates.find { |record| election_tax_year(record) == doc_date.year }
    same_year ? [ same_year ] : [ candidates.last ]
  end

  def serialize_election(
    record,
    all_elections:,
    effective_record:,
    history_effective_record:,
    payroll_usage_context:,
    change_requests_by_id:,
    verification_items_by_election_id:,
    exempt_election_ids:
  )
    attribution = resolve_attribution(
      record,
      change_requests_by_id: change_requests_by_id,
      verification_items_by_election_id: verification_items_by_election_id
    )
    exempt_claim = build_election_exempt_claim(
      record,
      all_elections: all_elections,
      exempt_election_ids: exempt_election_ids
    )
    hints = build_election_hints(record, exempt_claim: exempt_claim)
    status = election_status_for_pay_date(
      record,
      effective_record: effective_record,
      history_effective_record: history_effective_record,
      payroll_usage_context: payroll_usage_context
    )
    used_by_payroll = payroll_usage_context[:has_payroll_item] &&
      payroll_usage_context[:election_id_recorded] &&
      payroll_usage_context[:pay_period_status] == "committed" &&
      record.id == payroll_usage_context[:used_election_id]

    payload = {
      id: record.id,
      effective_on: record.effective_on.iso8601,
      in_effect_for_pay_date: record.id == effective_record&.id,
      used_by_payroll: used_by_payroll,
      status_for_pay_date: status,
      filing_status: record.filing_status,
      w4_form_version: record.w4_form_version,
      w4_signed_on: record.w4_signed_on&.iso8601,
      received_on: record.received_on&.iso8601,
      receipt_method: record.receipt_method,
      withholding_exempt: record.withholding_exempt,
      exempt_tax_year: record.exempt_tax_year,
      nonresident_alien: record.nonresident_alien,
      signed_by_label: signed_by_label_for(record),
      w4_step2_multiple_jobs: record.w4_step2_multiple_jobs,
      w4_dependent_credit: record.w4_dependent_credit.to_f,
      w4_step4a_other_income: record.w4_step4a_other_income.to_f,
      w4_step4b_deductions: record.w4_step4b_deductions.to_f,
      additional_withholding: record.additional_withholding.to_f,
      allowances: record.allowances,
      source: record.source,
      source_label: SOURCE_LABELS.fetch(record.source, record.source.humanize),
      # How the form came in (emailed link, employee app, in person, paper), or
      # nil for a record that wasn't a received form.
      signing_channel: W4SigningChannel.for_election(record),
      # The pay date staff chose when they applied it ("starting" on the
      # review). The election's own effective date can be earlier: it starts
      # the day after the payroll before that one.
      first_pay_date: @first_pay_dates&.[](record.id)&.iso8601,
      created_at: record.created_at.iso8601,
      entered_by_name: attribution[:entered_by_name],
      approved_by_name: attribution[:approved_by_name],
      approved_at: attribution[:approved_at],
      approval_status: attribution[:approval_status],
      approval_status_label: APPROVAL_STATUS_LABELS.fetch(attribution[:approval_status], attribution[:approval_status].humanize),
      exempt_claim: exempt_claim,
      completeness_hints: hints
    }

    unless client_audience?
      payload[:w4_source_reference] = self.class.mask_tax_ids_in_text(record.w4_source_reference)
      payload[:reason] = self.class.mask_tax_ids_in_text(record.reason)
    end

    payload
  end

  def election_status_for_pay_date(record, effective_record:, history_effective_record:, payroll_usage_context:)
    if payroll_usage_context[:has_payroll_item] && payroll_usage_context[:election_id_recorded]
      if record.id == payroll_usage_context[:used_election_id]
        return payroll_usage_context[:pay_period_status] == "committed" ? "used_by_payroll" : "calculated_not_committed"
      end
      if payroll_usage_context[:differs_from_current_history] && record.id == history_effective_record&.id
        return "entered_after_payroll"
      end
    elsif record.id == effective_record&.id
      return "active"
    end

    return "upcoming" if record.effective_on > as_of_pay_date
    return "signed_after_pay_date" if record.w4_signed_on.present? && record.w4_signed_on > as_of_pay_date

    "superseded"
  end

  def resolve_attribution(record, change_requests_by_id:, verification_items_by_election_id:)
    if record.source == "client_approved"
      match = CHANGE_REQUEST_REASON_PATTERN.match(record.reason.to_s.strip)
      change_request = match ? change_requests_by_id[match[1].to_i] : nil
      entered_user = change_request&.requested_by
      approved_user = change_request&.reviewed_by || record.created_by
      return {
        entered_by_name: client_audience? ? client_owner_label(entered_user, fallback_source: "client_approved") : (entered_user&.name || record.created_by&.name),
        approved_by_name: format_actor_name(approved_user, fallback_source: "staff"),
        approved_at: (change_request&.reviewed_at || record.created_at)&.iso8601,
        approval_status: "approved"
      }
    end

    verification = verification_items_by_election_id[record.id]
    if verification
      entered_user = verification.source_actor || record.created_by
      approved_user = verification.status == "verified" ? verification.verified_by : nil
      return {
        entered_by_name: format_actor_name(entered_user, fallback_source: record.source),
        approved_by_name: approved_user ? format_actor_name(approved_user, fallback_source: "staff") : nil,
        approved_at: verification.status == "verified" ? verification.verified_at&.iso8601 : nil,
        approval_status: verification.status
      }
    end

    case record.source
    when "client_direct"
      {
        entered_by_name: format_actor_name(record.created_by, fallback_source: "client_direct"),
        approved_by_name: nil,
        approved_at: nil,
        approval_status: "pending_verification"
      }
    when "paper"
      if record.created_by&.client?
        {
          entered_by_name: format_actor_name(record.created_by, fallback_source: "client_direct"),
          approved_by_name: nil,
          approved_at: nil,
          approval_status: "pending_verification"
        }
      else
        {
          entered_by_name: format_actor_name(record.created_by, fallback_source: "paper"),
          approved_by_name: format_actor_name(record.created_by, fallback_source: "staff"),
          approved_at: record.created_at.iso8601,
          approval_status: "staff_recorded"
        }
      end
    when "employee_esigned"
      {
        entered_by_name: client_audience? ? "Employee (electronic)" : "Employee (e-signed)",
        approved_by_name: format_actor_name(record.created_by, fallback_source: "staff"),
        approved_at: record.created_at.iso8601,
        approval_status: "employee_esigned"
      }
    when "agency_lock_in"
      {
        entered_by_name: format_actor_name(record.created_by, fallback_source: "agency_lock_in"),
        approved_by_name: format_actor_name(record.created_by, fallback_source: "agency_lock_in"),
        approved_at: record.created_at.iso8601,
        approval_status: "agency_lock_in"
      }
    when "agency_release"
      {
        entered_by_name: format_actor_name(record.created_by, fallback_source: "agency_release"),
        approved_by_name: format_actor_name(record.created_by, fallback_source: "agency_release"),
        approved_at: record.created_at.iso8601,
        approval_status: "agency_release"
      }
    when "system_exempt_lapse"
      {
        entered_by_name: client_audience? ? "System" : "System (exempt lapse)",
        approved_by_name: nil,
        approved_at: record.created_at.iso8601,
        approval_status: "system_exempt_lapse"
      }
    when "staff", "employee_creation"
      {
        entered_by_name: format_actor_name(record.created_by, fallback_source: record.source),
        approved_by_name: format_actor_name(record.created_by, fallback_source: record.source),
        approved_at: record.created_at.iso8601,
        approval_status: "staff_recorded"
      }
    when "default_withholding"
      {
        entered_by_name: format_actor_name(record.created_by, fallback_source: "default_withholding"),
        approved_by_name: format_actor_name(record.created_by, fallback_source: "default_withholding"),
        approved_at: record.created_at.iso8601,
        approval_status: "default_withholding"
      }
    else
      {
        entered_by_name: format_actor_name(record.created_by, fallback_source: record.source),
        approved_by_name: nil,
        approved_at: nil,
        approval_status: "imported"
      }
    end
  end

  # Election id => the pay date chosen when a reviewed W-4 was applied, read
  # from its employee_w4#applied audit row: the pay_date it records, or for
  # an older row the earliest of the pay runs it names.
  def load_first_pay_dates(elections)
    ids = elections.select { |record| record.employee_change_request_id.present? }.map(&:id)
    return {} if ids.empty?

    logs = AuditLog.where(company_id: employee.company_id, action: "employee_w4#applied", record_type: "EmployeeW4Election",
      record_id: ids).pluck(:record_id, :metadata)
    run_ids = logs.flat_map { |_id, metadata| Array((metadata || {})["pay_period_ids"]) }.uniq
    run_dates = run_ids.empty? ? {} : PayPeriod.where(company_id: employee.company_id, id: run_ids).pluck(:id, :pay_date).to_h
    logs.each_with_object({}) do |(id, metadata), dates|
      metadata ||= {}
      recorded = begin
        metadata["pay_date"].present? ? Date.iso8601(metadata["pay_date"]) : nil
      rescue Date::Error
        nil
      end
      date = recorded || Array(metadata["pay_period_ids"]).filter_map { |run_id| run_dates[run_id.to_i] }.min
      dates[id.to_i] = date if date
    end
  end

  def signed_by_label_for(record)
    return nil if record.w4_signed_on.blank?
    return "Employee (assisted in person)" if record.receipt_method == "assisted_esign"
    return "Employee (electronic)" if record.source == "employee_esigned" || record.receipt_method == "employee_esign"

    "Employee (on paper)"
  end

  def exempt_renewal_due_on(exempt_year)
    W4FormEdition.for(exempt_year)&.exempt_renewal_deadline || Date.new(exempt_year + 1, 2, 15)
  end

  def format_notice_date(date)
    date.strftime("%b %-d, %Y")
  end

  def format_actor_name(user, fallback_source: nil)
    if client_audience?
      client_owner_label(user, fallback_source: fallback_source)
    else
      user&.name
    end
  end

  def election_tax_year(record)
    if record.w4_signed_on.present?
      signed_year = record.w4_signed_on.year
      return record.w4_form_version if record.w4_form_version == signed_year || record.w4_form_version == signed_year + 1
    end

    record.effective_on.year
  end

  def later_election?(candidate, record)
    return false if candidate.id == record.id
    return true if candidate.effective_on > record.effective_on
    return false if candidate.effective_on < record.effective_on

    created_cmp = candidate.created_at <=> record.created_at
    return created_cmp == 1 unless created_cmp.nil? || created_cmp.zero?

    candidate.id > record.id
  end

  def build_election_exempt_claim(record, all_elections:, exempt_election_ids:)
    unless exempt_election_ids.include?(record.id)
      return {
        claimed: false,
        recorded_exempt_flag: false,
        exempt_year: nil,
        renewal_year: nil,
        renewal_due_on: nil,
        renewal_status: "none",
        notice: nil
      }
    end

    exempt_year = record.withholding_exempt? && record.exempt_tax_year.present? ? record.exempt_tax_year : election_tax_year(record)
    renewal_year = exempt_year + 1
    renewal_due_on = exempt_renewal_due_on(exempt_year)
    formatted_due = format_notice_date(renewal_due_on)

    renewed_by_later_year = all_elections.any? do |candidate|
      next false if candidate.source.in?(%w[default_withholding system_exempt_lapse])
      next false unless later_election?(candidate, record)
      next false unless candidate.effective_on <= as_of_pay_date &&
        (candidate.w4_signed_on.nil? || candidate.w4_signed_on <= as_of_pay_date)

      candidate_year = candidate.withholding_exempt? && candidate.exempt_tax_year.present? ? candidate.exempt_tax_year : election_tax_year(candidate)
      candidate_year >= renewal_year
    end

    lapsed_by_system = !renewed_by_later_year && all_elections.any? do |candidate|
      candidate.source == "system_exempt_lapse" &&
        later_election?(candidate, record) &&
        candidate.effective_on > renewal_due_on &&
        candidate.effective_on <= as_of_pay_date
    end

    cleared_by_same_year_non_exempt = !renewed_by_later_year && !lapsed_by_system && all_elections.any? do |candidate|
      next false if candidate.source.in?(%w[default_withholding system_exempt_lapse])
      next false if exempt_election_ids.include?(candidate.id)
      next false unless later_election?(candidate, record)

      election_tax_year(candidate) == exempt_year
    end

    status = if renewed_by_later_year
      "renewed"
    elsif lapsed_by_system
      "lapsed"
    elsif cleared_by_same_year_non_exempt
      "superseded"
    elsif as_of_pay_date > renewal_due_on
      "overdue"
    else
      "renewal_required"
    end

    notice = case status
    when "renewed"
      "#{exempt_year} exempt election was followed by a #{renewal_year} Form W-4 election."
    when "lapsed"
      "#{exempt_year} exempt status lapsed after #{formatted_due}. Withholding defaulted to Single with no adjustments."
    when "superseded"
      "#{exempt_year} exempt election was replaced by a later non-exempt Form W-4 election."
    when "overdue"
      "#{exempt_year} exempt status expired after #{formatted_due}. Collect a new signed paper Form W-4 (#{renewal_year} exempt renewals stay on paper)."
    else
      "#{exempt_year} exempt election requires a new signed paper Form W-4 by #{formatted_due}. #{renewal_year} exempt renewals stay on paper."
    end

    {
      claimed: true,
      recorded_exempt_flag: record.withholding_exempt,
      exempt_year: exempt_year,
      renewal_year: renewal_year,
      renewal_due_on: renewal_due_on.iso8601,
      renewal_status: status,
      notice: notice
    }
  end

  def detect_possible_exempt_signal(elections:, exempt_election_ids:)
    override_years = [ 2026, as_of_pay_date.year ].select { |year| year >= 2026 }.uniq
    other_registered_years = W4FormEdition.years.select { |year| year != 2026 && year <= as_of_pay_date.year }
    years = override_years | other_registered_years
    pay_date_scope = years.map do |year|
      PayPeriod.where(pay_date: Date.new(year, 1, 1)..Date.new(year, 12, 31))
    end.reduce(&:or)

    rows = PayrollItem
      .financially_reportable
      .not_voided
      .joins(:pay_period)
      .where(
        company_id: employee.company_id,
        employee_id: employee.id,
        correction_for_payroll_item_id: nil,
        pay_period_id: eligible_pay_periods_scope.merge(pay_date_scope).select(:id)
      )
      .where.not(employment_type: "contractor")
      .pluck(
        :id,
        :withholding_tax_override,
        :fit_taxable_wages,
        :gross_pay,
        :non_taxable_pay,
        :withholding_tax,
        :additional_withholding,
        PayPeriod.arel_table[:pay_date]
      )

    valid_exemptions = {}
    flagged_rows = rows.filter_map do |id, override, fit_wages, gross_pay, non_taxable_pay, withholding_tax, additional_withholding, raw_pay_date|
      pay_date = raw_pay_date.to_date
      year = pay_date.year
      other_registered_year = other_registered_years.include?(year)
      # Overrides on later-year pay dates count only once the paycheck is on or before the as-of date.
      zero_override = override_years.include?(year) && (year == 2026 || pay_date <= as_of_pay_date) &&
        override.present? && override.to_d.zero?
      taxable_wages = fit_wages.nil? ? (gross_pay.to_d - non_taxable_pay.to_d) : fit_wages.to_d
      zero_fit = (year == 2026 || (other_registered_year && pay_date <= as_of_pay_date)) &&
        taxable_wages.positive? &&
        withholding_tax.to_d.zero? &&
        additional_withholding.to_d.zero?
      next unless zero_override || zero_fit

      if other_registered_year
        valid_exemption = valid_exemptions.fetch(pay_date) do
          valid_exemptions[pay_date] = valid_exemption_on?(pay_date, exempt_election_ids: exempt_election_ids)
        end
        next if valid_exemption
      end

      {
        id: id,
        pay_date: pay_date,
        zero_override: zero_override
      }
    end
    return { detected: false } if flagged_rows.empty?

    latest_row = flagged_rows.max_by { |row| [ row[:pay_date], row[:id] ] }
    signal_pay_date = latest_row[:pay_date]
    signal_year = signal_pay_date.year
    renewal_year = signal_year + 1

    cleared_by_later_election = elections.any? do |candidate|
      next false if candidate.source == "default_withholding"
      next false if candidate.effective_on <= signal_pay_date
      # From 2027, a later election clears the signal only once it is in force and signed as of
      # the summary date, as for recorded claims. The 2026 rule is unchanged.
      next false if signal_year != 2026 && (candidate.effective_on > as_of_pay_date ||
        (candidate.w4_signed_on.present? && candidate.w4_signed_on > as_of_pay_date))
      next true if candidate.source == "system_exempt_lapse"

      election_tax_year(candidate) >= renewal_year ||
        (election_tax_year(candidate) == signal_year && !exempt_election_ids.include?(candidate.id))
    end
    return { detected: false } if cleared_by_later_election

    has_zero_override = flagged_rows.any? { |row| row[:pay_date].year == signal_year && row[:zero_override] }
    {
      detected: true,
      year: signal_year,
      renewal_year: renewal_year,
      renewal_due_on: exempt_renewal_due_on(signal_year).iso8601,
      zero_override: has_zero_override,
      pay_date: signal_pay_date.iso8601
    }
  end

  def valid_exemption_on?(pay_date, exempt_election_ids:)
    election = employee.w4_election_on(pay_date)
    return false unless election && exempt_election_ids.include?(election.id)

    # A prior year's claim can still cover January and February paychecks.
    exempt_year = election.exempt_tax_year || election_tax_year(election)
    exempt_year <= pay_date.year && pay_date <= exempt_renewal_due_on(exempt_year)
  end

  def build_possible_exempt_notice(signal)
    formatted_due = format_notice_date(Date.iso8601(signal[:renewal_due_on]))
    if client_audience?
      return "A #{signal[:year]} W-2 paycheck had $0.00 federal income tax withheld. Please confirm against the employee's signed paper Form W-4 whether exempt status was claimed for #{signal[:year]}. If so, collect a new signed paper Form W-4 by #{formatted_due} (#{signal[:renewal_year]} exempt renewals stay on paper)."
    end

    reason = if signal[:zero_override]
      "A #{signal[:year]} W-2 paycheck has a $0.00 federal withholding override."
    else
      "A #{signal[:year]} W-2 paycheck has federal taxable wages with $0.00 federal withholding."
    end

    "Possible exempt, confirm against the signed paper Form W-4. #{reason} If the employee claimed exempt for #{signal[:year]}, collect a new signed paper Form W-4 by #{formatted_due} (#{signal[:renewal_year]} exempt renewals stay on paper)."
  end

  def standard_step3_amount?(amount, child_amount:)
    return false if amount.negative? || (amount % 100).nonzero?

    max_children = amount / child_amount
    (0..max_children).any? { |children| ((amount - (children * child_amount)) % 500).zero? }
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

    if record.source == "system_exempt_lapse"
      hints << {
        code: "system_exempt_lapse_active",
        severity: "info",
        message: "Prior exempt status expired and automatically lapsed to Single with no adjustments."
      }
      return hints
    end

    unsigned_source = record.source.in?(EmployeeW4Election::UNSIGNED_SOURCES)
    if record.w4_signed_on.blank?
      unless unsigned_source
        hints << {
          code: "missing_signed_date",
          severity: "warning",
          message: "Signed date is not recorded. Confirm the signature date on the paper Form W-4."
        }
      end
    else
      if record.w4_form_version > record.w4_signed_on.year
        december_next_year = record.w4_signed_on.month == 12 && record.w4_form_version == record.w4_signed_on.year + 1
        message = if december_next_year
          "Form edition (#{record.w4_form_version}) was signed in December #{record.w4_signed_on.year} for the #{record.w4_form_version} tax year."
        else
          "Form edition (#{record.w4_form_version}) is later than the signing year (#{record.w4_signed_on.year}). Verify the edition printed on the paper W-4."
        end
        hints << {
          code: "edition_after_signed_year",
          severity: december_next_year ? "info" : "warning",
          message: message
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

    if !client_audience? && !unsigned_source && record.w4_signed_on.blank? && record.w4_source_reference.blank?
      hints << {
        code: "missing_source_evidence",
        severity: "warning",
        message: "Neither a signed date nor a source reference is recorded for this election."
      }
    end

    step3 = record.w4_dependent_credit.to_d
    edition = W4FormEdition.for(record.w4_form_version)
    if step3.positive?
      if (step3 % 1).nonzero?
        hints << {
          code: "step3_not_whole_dollars",
          severity: "warning",
          message: "Step 3 dependent credit ($#{format('%.2f', step3)}) includes cents. Form W-4 Step 3 is entered in whole dollars; verify against the paper form."
        }
      elsif record.w4_form_version.between?(2020, 2025) && (step3.to_i % 500).nonzero?
        hints << {
          code: "step3_non_standard_increment",
          severity: "info",
          message: "Step 3 dependent credit ($#{step3.to_i}) is not a multiple of $500 (2020–2025 Form W-4 uses $2,000 per qualifying child and $500 per other dependent). Confirm whether other tax credits are included on the paper W-4."
        }
      elsif edition && !standard_step3_amount?(step3.to_i, child_amount: edition.step3_child_amount.to_i)
        child_amount = ActiveSupport::NumberHelper.number_to_delimited(edition.step3_child_amount.to_i)
        hints << {
          code: "step3_non_standard_increment",
          severity: "info",
          message: "Step 3 dependent credit ($#{step3.to_i}) does not match standard #{edition.year} Form W-4 increments ($#{child_amount} per qualifying child and $500 per other dependent). Confirm whether other tax credits are included on the paper W-4."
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

      unless record.withholding_exempt?
        hints << {
          code: "exempt_paper_verification",
          severity: "info",
          message: "This summary flags exempt notes for review and does not change payroll withholding calculation."
        }
      end
    end

    if record.nonresident_alien?
      hints << {
        code: "nonresident_alien_manual_withholding",
        severity: "info",
        message: "Nonresident alien status is recorded. Payroll holds approval until Cornerstone enters the Pub 15-T manual withholding override."
      }
    end

    hints
  end

  def build_exempt_renewal_summary(serialized_elections, effective_serialized, possible_exempt_signal: { detected: false })
    candidate = if effective_serialized&.dig(:exempt_claim, :claimed) &&
        effective_serialized.dig(:exempt_claim, :renewal_status).in?(%w[renewal_required overdue])
      effective_serialized
    else
      serialized_elections.find do |item|
        item.dig(:exempt_claim, :claimed) && item.dig(:exempt_claim, :renewal_status).in?(%w[renewal_required overdue])
      end || (effective_serialized&.dig(:source) == "system_exempt_lapse" && serialized_elections.find do |item|
        item.dig(:exempt_claim, :claimed) && item.dig(:exempt_claim, :renewal_status) == "lapsed"
      end)
    end

    # A newer year's signal replaces an older claim only after that claim has lapsed. While the
    # older claim is still awaiting renewal or overdue, it stays the item staff must act on.
    newer_signal = candidate && possible_exempt_signal[:detected] &&
      candidate.dig(:exempt_claim, :renewal_status) == "lapsed" &&
      possible_exempt_signal[:year] != 2026 &&
      possible_exempt_signal[:year] > candidate.dig(:exempt_claim, :exempt_year) &&
      W4FormEdition.for(possible_exempt_signal[:year])
    if candidate && !newer_signal
      claim = candidate[:exempt_claim]
      return {
        flagged: true,
        possible_exempt: false,
        election_id: candidate[:id],
        exempt_year: claim[:exempt_year],
        renewal_year: claim[:renewal_year],
        renewal_due_on: claim[:renewal_due_on],
        status: claim[:renewal_status],
        paper_only: true,
        notice: claim[:notice]
      }
    end

    if possible_exempt_signal[:detected]
      return {
        flagged: true,
        possible_exempt: true,
        election_id: effective_serialized&.dig(:id),
        exempt_year: possible_exempt_signal[:year],
        renewal_year: possible_exempt_signal[:renewal_year],
        renewal_due_on: possible_exempt_signal[:renewal_due_on],
        status: "possible_exempt",
        paper_only: true,
        notice: build_possible_exempt_notice(possible_exempt_signal)
      }
    end

    empty_exempt_renewal
  end

  def empty_exempt_renewal
    {
      flagged: false,
      possible_exempt: false,
      election_id: nil,
      exempt_year: nil,
      renewal_year: nil,
      renewal_due_on: nil,
      status: "none",
      paper_only: true,
      notice: nil
    }
  end

  def top_level_completeness_hints(effective_serialized, serialized_elections, payroll_usage:, exempt_renewal:)
    hints = if effective_serialized
      effective_serialized[:completeness_hints].dup
    elsif payroll_usage[:has_payroll_item] && payroll_usage[:election_id_recorded]
      if payroll_usage[:used_election_id].present?
        []
      elsif payroll_usage[:pay_period_status] == "committed"
        [ {
          code: "payroll_used_default_withholding",
          severity: "warning",
          message: "Payroll used default withholding for pay date #{as_of_pay_date.iso8601} because no dated Form W-4 election was recorded when payroll ran."
        } ]
      else
        [ {
          code: "payroll_used_default_withholding",
          severity: "warning",
          message: "Calculated, not committed payroll has default withholding for pay date #{as_of_pay_date.iso8601} because no dated Form W-4 election was recorded when payroll was calculated."
        } ]
      end
    elsif serialized_elections.empty?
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

    if payroll_usage[:note].present?
      hints.unshift(
        code: "payroll_snapshot_missing_election_id",
        severity: "info",
        message: payroll_usage[:note]
      )
    end

    if payroll_usage[:other_runs_differ] && payroll_usage[:other_runs_note].present?
      hints.unshift(
        code: "multiple_runs_different_elections",
        severity: "warning",
        message: payroll_usage[:other_runs_note]
      )
    end

    if payroll_usage[:differs_from_current_history] && payroll_usage[:warning].present?
      hints.unshift(
        code: "payroll_used_different_election",
        severity: "warning",
        message: payroll_usage[:warning]
      )
    end

    if exempt_renewal[:status] == "possible_exempt" && exempt_renewal[:notice].present?
      hints << {
        code: "possible_exempt_confirm",
        severity: "warning",
        message: exempt_renewal[:notice]
      }
    end

    hints
  end

  def w4_document?(doc, requirement_doc:)
    return true if requirement_doc&.id == doc.id

    W4_DOCUMENT_PATTERN.match?(doc.title.to_s) || W4_DOCUMENT_PATTERN.match?(doc.file_name.to_s)
  end

  def load_linked_documents(requirement)
    docs = ClientDocument
      .where(company_id: employee.company_id, employee_id: employee.id, category: "employee_onboarding")
      .includes(:uploaded_by)
      .recent_first
    docs = client_audience? ? document_access.scope(docs.active) : docs.active

    requirement_doc = requirement&.client_document
    doc_list = docs.to_a.select { |doc| w4_document?(doc, requirement_doc: requirement_doc) }.first(10)

    if requirement_doc &&
        requirement_doc.company_id == employee.company_id &&
        requirement_doc.employee_id == employee.id &&
        (!client_audience? || (document_access.visible?(requirement_doc) && !requirement_doc.archived?)) &&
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
        uploaded_by_name: format_actor_name(doc.uploaded_by),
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
    doc_visible = doc.present? && (!client_audience? || (document_access.visible?(doc) && !doc.archived?))
    {
      id: requirement.id,
      status: requirement.status,
      label: requirement.label,
      reviewed_at: requirement.reviewed_at&.iso8601,
      reviewed_by_name: requirement.reviewed_by ? format_actor_name(requirement.reviewed_by, fallback_source: "staff") : nil,
      client_document_id: doc_visible ? doc.id : nil,
      document_title: doc_visible ? doc.title : nil
    }
  end
end
