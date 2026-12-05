# frozen_string_literal: true

class PayrollFilingEvidenceRecorder
  class Error < StandardError; end
  class Conflict < Error; end

  OUTCOME_EVENTS = %w[accepted accepted_with_errors rejected].freeze

  def initialize(company:, actor:, attributes:, evidence_document:)
    @company = company
    @actor = actor
    @attributes = attributes.to_h.with_indifferent_access
    @evidence_document = evidence_document
  end

  def call
    validate_identity!
    validate_event!

    ModuleSwitch.with_open_locks(company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS) do |locked|
      locked_company = locked.fetch(:company)
      switch_on = locked.fetch(:activations).key?(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
      identity_records = PayrollFilingRecord.where(identity).order(:id).lock.to_a
      preserved_chain = preserved_chain?(switch_on: switch_on, identity_records: identity_records)
      record = resolve_target_record!(identity_records, preserved_chain: preserved_chain)
      preserve_lineage = preserved_chain || record&.lineage_preserved? || false
      validate_transition!(record)

      download = submission_download!
      source = source_for(record)
      occurred_at = parse_occurred_at!
      validate_chronology!(record, occurred_at)
      retained_document = retain_evidence_document!(locked_company) if evidence_document.present?

      if record.nil?
        create_initial_original!(
          locked_company: locked_company,
          source: source,
          occurred_at: occurred_at,
          download: download,
          retained_document: retained_document,
          lineage_preserved: preserve_lineage
        )
      elsif preserve_lineage && event_type == "resubmitted"
        create_replacement_original!(
          locked_company: locked_company,
          prior: record,
          identity_records: identity_records,
          source: source,
          occurred_at: occurred_at,
          download: download,
          retained_document: retained_document
        )
      elsif preserve_lineage
        record_preserved_outcome!(
          locked_company: locked_company,
          record: record,
          source: source,
          occurred_at: occurred_at,
          download: download,
          retained_document: retained_document
        )
      else
        record_legacy_in_place_event!(
          locked_company: locked_company,
          record: record,
          source: source,
          occurred_at: occurred_at,
          download: download,
          retained_document: retained_document
        )
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    raise Error, e.record.errors.full_messages.join(", ")
  rescue ArgumentError, Date::Error => e
    raise Error, e.message
  end

  private

  attr_reader :company, :actor, :attributes, :evidence_document

  def filing_type
    attributes[:filing_type].to_s
  end

  def tax_year
    @tax_year ||= Integer(attributes[:tax_year])
  end

  def quarter
    return if PayrollFilingRecord::ANNUAL_TYPES.include?(filing_type)

    @quarter ||= Integer(attributes[:quarter])
  end

  def event_type
    attributes[:event_type].to_s
  end

  def target_status
    return "submitted" if event_type == "resubmitted"
    return "needs_correction" if event_type == "correction_needed"

    event_type
  end

  def identity
    { company_id: company.id, filing_type: filing_type, tax_year: tax_year, quarter: quarter, agency: agency }
  end

  def agency
    return "" if quarter.present?
    return "drt" if filing_type == "form_1099_nec"

    tax_year < YearEnd::Checklist::FIRST_TAX_YEAR ? "legacy" : attributes[:agency].presence || "legacy"
  end

  def resolve_target_record!(identity_records, preserved_chain:)
    target_id = requested_filing_record_id
    if target_id
      record = identity_records.find { |candidate| candidate.id == target_id }
      unless record
        if preserved_chain && identity_records.any?
          raise Conflict, "This filing attempt is no longer the current filing attempt. Reload and try again."
        end
        raise Error, "Filing record not found"
      end
      raise Error, "Use the amendment workflow for amendment filings" if record.amendment?
      raise Conflict, "Superseded filing records cannot be updated" if record.superseded?

      if preserved_chain
        current_original = PayrollFilingRecord.preferred_original_from(identity_records)
        if current_original && current_original.id != record.id
          raise Conflict, "This filing attempt is no longer the current filing attempt. Reload and try again."
        end
      end

      return record
    end

    return nil if identity_records.empty?

    if preserved_chain && event_type != "submitted"
      raise Conflict, "Specify filing_record_id when updating a preserved filing lineage."
    end

    PayrollFilingRecord.preferred_original_from(identity_records)
  end

  def requested_filing_record_id
    return nil if attributes[:filing_record_id].blank?

    @requested_filing_record_id ||= Integer(attributes[:filing_record_id].to_s, 10)
  rescue ArgumentError
    raise Error, "Filing record not found"
  end

  def preserved_chain?(switch_on:, identity_records:)
    return true if switch_on

    identity_records.size > 1 || identity_records.any? do |row|
      row.lineage_preserved? || row.amendment? || row.sequence_number > 1 || row.superseded?
    end
  end

  def create_initial_original!(locked_company:, source:, occurred_at:, download:, retained_document:, lineage_preserved:)
    record = build_record(
      source: source,
      occurred_at: occurred_at,
      sequence_number: 1,
      lineage_preserved: lineage_preserved
    )
    create_event!(
      record: record,
      locked_company: locked_company,
      from_status: nil,
      source: source,
      occurred_at: occurred_at,
      download: download,
      retained_document: retained_document
    )
  end

  def create_replacement_original!(locked_company:, prior:, identity_records:, source:, occurred_at:, download:, retained_document:)
    prior.update!(
      superseded_at: occurred_at,
      lineage_preserved: true
    )

    next_sequence = identity_records.select(&:original?).map(&:sequence_number).max.to_i + 1
    replacement = build_record(
      source: source,
      occurred_at: occurred_at,
      sequence_number: next_sequence,
      lineage_preserved: true,
      supersedes_filing_record_id: prior.id
    )
    create_event!(
      record: replacement,
      locked_company: locked_company,
      from_status: prior.status,
      source: source,
      occurred_at: occurred_at,
      download: download,
      retained_document: retained_document
    )
  end

  def record_preserved_outcome!(locked_company:, record:, source:, occurred_at:, download:, retained_document:)
    event = create_event!(
      record: record,
      locked_company: locked_company,
      from_status: record.status,
      source: source,
      occurred_at: occurred_at,
      download: download,
      retained_document: retained_document
    )

    updates = { status: target_status, lineage_preserved: true }
    updates[:resolved_at] = occurred_at if OUTCOME_EVENTS.include?(event_type)
    record.update!(updates)
    event
  end

  def record_legacy_in_place_event!(locked_company:, record:, source:, occurred_at:, download:, retained_document:)
    event = create_event!(
      record: record,
      locked_company: locked_company,
      from_status: record.status,
      source: source,
      occurred_at: occurred_at,
      download: download,
      retained_document: retained_document
    )

    record.update!(
      status: target_status,
      submitted_at: occurred_at_for_submission(record, occurred_at),
      resolved_at: OUTCOME_EVENTS.include?(event_type) ? occurred_at : nil,
      confirmation_number: event.reference_number,
      source_fingerprint: source.fingerprint,
      source_snapshot: source.snapshot
    )
    event
  end

  def create_event!(record:, locked_company:, from_status:, source:, occurred_at:, download:, retained_document:)
    PayrollFilingEvent.create!(
      payroll_filing_record: record,
      company: locked_company,
      recorded_by: actor,
      evidence_document: retained_document,
      event_type: event_type,
      from_status: from_status,
      to_status: target_status,
      occurred_at: occurred_at,
      reference_number: attributes[:reference_number].to_s.strip,
      preparer_name: attributes[:preparer_name].to_s.strip,
      signer_name: normalized_optional_text(:signer_name),
      signer_title: normalized_optional_text(:signer_title),
      notes: attributes[:notes].presence,
      source_fingerprint: source.fingerprint,
      source_snapshot: source.snapshot,
      download_audit: download,
      file_digest: download&.metadata&.fetch("file_digest", nil),
      request_target_record_id: requested_filing_record_id,
      request_target_omitted: requested_filing_record_id.nil?,
      idempotency_key: attributes[:idempotency_key].presence || SecureRandom.uuid
    )
  end

  def submission_download!
    return unless quarter.nil? && tax_year >= YearEnd::Checklist::FIRST_TAX_YEAR && event_type.in?(%w[submitted resubmitted])

    raise Error, "Choose Social Security (BSO) or Guam DRT (GuamTax)" unless agency.in?(%w[ssa drt])
    downloads = AnnualFilingDownloads.new(company: company, year: tax_year, filing_type: filing_type)
    candidate = AuditLog.find_by(id: attributes[:download_audit_id], company_id: company.id)
    expected_action = filing_type == "w2_gu_w3_ss" ? "efw2#download" : "pub1220#download"
    if candidate && candidate.action != expected_action
      label = filing_type == "w2_gu_w3_ss" ? "W-2" : "1099"
      raise Error, "That download is not the #{label} e-file"
    end
    log = downloads.logs.find_by(id: attributes[:download_audit_id])
    raise Error, "Choose a final file downloaded for this client and year. Download the final e-file first." unless log && log.metadata["file_digest"].to_s.match?(/\A[0-9a-f]{64}\z/)
    unless log.metadata["readiness_fingerprint"] == downloads.fingerprint
      raise Error, "This file is out of date. Download the final file again"
    end
    log
  end

  def validate_identity!
    raise Error, "Unsupported filing type" unless filing_type.in?(PayrollFilingRecord::FILING_TYPES)
    raise Error, "tax_year must be a valid tax year" unless tax_year.in?(2000..2200)
    raise Error, "quarter must be 1, 2, 3, or 4" if quarter.present? && !quarter.in?(1..4)
    raise Error, Company::DEMO_UNAVAILABLE_MESSAGE if company.legacy_demo?
    raise Error, "Test workspaces cannot record filings" if company.practice_copy?
    return if evidence_document.nil? && quarter.nil? && tax_year >= YearEnd::Checklist::FIRST_TAX_YEAR

    raise Error, "Evidence must belong to this company" unless evidence_document&.company_id == company.id
    raise Error, "Choose a filing-evidence document" unless evidence_document.category == "filing_evidence"
    raise Error, "Filing evidence must be retained as an internal document" if evidence_document.visible_to_client?
  end

  def validate_event!
    raise Error, "Unsupported filing event" unless event_type.in?(PayrollFilingEvent::EVENT_TYPES)
    raise Error, "Reference or confirmation number is required" if attributes[:reference_number].blank?
    raise Error, "Preparer name is required" if attributes[:preparer_name].blank?
    raise Error, "Idempotency key is required" if attributes[:idempotency_key].blank?

    # From the first checklist year an annual submission is bound to the
    # final e-file instead and needs no signer. Earlier years keep it.
    if (quarter.present? || tax_year < YearEnd::Checklist::FIRST_TAX_YEAR) && return_filing? && event_type.in?(%w[submitted resubmitted]) && attributes[:signer_name].blank?
      raise Error, "Signer name is required for a tax return submission"
    end
    if event_type.in?(%w[accepted_with_errors rejected correction_needed]) && attributes[:notes].blank?
      raise Error, "Explain the agency errors or rejection before saving"
    end
  end

  def validate_transition!(record)
    if record.nil?
      raise Error, "The first event must record the submission" unless event_type == "submitted"
      validate_ready_to_submit!
      return
    end

    raise Conflict, "Superseded filing records cannot be updated" if record.superseded?

    allowed = {
      "submitted" => OUTCOME_EVENTS,
      "accepted_with_errors" => %w[resubmitted correction_needed],
      "rejected" => %w[resubmitted],
      "accepted" => %w[correction_needed],
      "needs_correction" => %w[resubmitted]
    }.fetch(record.status)
    raise Error, "#{record.display_name} cannot move from #{record.status.humanize.downcase} to #{event_type.humanize.downcase}" unless event_type.in?(allowed)

    if event_type.in?(%w[correction_needed resubmitted]) && record.has_amendment_children?
      raise Error, "#{record.display_name} already has an amendment filed against it. Further corrections must proceed as a new amendment."
    end

    validate_ready_to_submit! if event_type == "resubmitted"
  end

  def validate_ready_to_submit!
    if quarter.present?
      validate_quarterly_readiness!
    elsif filing_type == "w2_gu_w3_ss"
      validate_w2_readiness!
    else
      validate_1099_readiness!
    end
  end

  def validate_quarterly_readiness!
    packet = QuarterlyCompliancePacket.find_by(company_id: company.id, year: tax_year, quarter: quarter)
    raise Error, "Start the quarterly filing workflow before recording a submission" unless packet

    task_types = {
      "form_500_payment" => %w[form_500],
      "w1" => %w[w1],
      "swica" => %w[swica],
      "federal_941" => %w[federal_941]
    }.fetch(filing_type)
    tasks = packet.quarterly_compliance_tasks.where(task_type: task_types).index_by(&:task_type)
    primary_task = tasks[task_types.first]
    raise Error, "Mark #{task_types.first.humanize} ready before recording the submission" unless primary_task&.status == "ready_to_file"

    if filing_type == "federal_941"
      builder = QuarterlyCompliancePacketBuilder.new(company, tax_year, quarter)
      preparation = builder.federal_filing_preparation
      error = primary_task.federal_preparation_error(preparation)
      raise Error, error if error
      unless primary_task.federal_preparation_current?(preparation)
        raise Error, "The Form 941 preparation changed. Review it and mark it ready again."
      end
      if preparation[:line16_box] == 3
        schedule_b = packet.quarterly_compliance_tasks.find_by(task_type: "schedule_b")
        unless schedule_b&.status == "ready_to_file" && schedule_b.federal_preparation_current?(preparation)
          raise Error, "Mark Schedule B ready on the current liabilities before recording the submission"
        end
      end
      @federal_source = {
        determination: builder.federal_confirmation_snapshot,
        preparation: primary_task.federal_review_snapshot(preparation),
        worksheet: primary_task.data.slice(*QuarterlyComplianceTask::FEDERAL_WORKSHEET_FIELDS)
      }
    end

    filing_gate = PayrollFilingResponsibilityGate.new(
      company: company,
      tax_year: tax_year,
      quarter: quarter,
      filing_type: PayrollFilingResponsibilityGate::TASK_FILING_TYPES.fetch(task_types.first)
    ).payload
    raise Error, filing_gate[:blockers].first[:message] unless filing_gate.dig(:capabilities, :can_mark_filing_ready)
  end

  def validate_w2_readiness!
    readiness = W2FilingReadiness.find_by(company_id: company.id, year: tax_year)
    raise Error, "Run W-2GU preflight and mark the wage filing ready first" unless readiness&.status == "filing_ready"

    fingerprint = W2FilingInputsFingerprint.new(company: company.reload, year: tax_year).call
    unless readiness.current?(fingerprint)
      raise Error, "W-2GU readiness is stale. Run preflight, review the current report and mark it ready again."
    end
    preflight = W2GuPreflightValidator.new(company: company, year: tax_year).run
    raise Error, "Resolve current W-2GU preflight findings before recording submission" if preflight[:blocking_count].positive?

    gate = PayrollFilingResponsibilityGate.annual(company: company, tax_year: tax_year)
    raise Error, gate[:blockers].first[:message] unless gate.dig(:capabilities, :all_filing_ready_exports_allowed)
  end

  # From the first year-end checklist year, the 1099s must be marked ready on
  # the current inputs (the rule final copies and the e-file use). Earlier
  # years keep the report-only check.
  def validate_1099_readiness!
    if YearEnd::Checklist.applies_to?(tax_year)
      state = Form1099NecFilingState.call(company: company.reload, year: tax_year)
      raise Error, "Cornerstone does not file #{tax_year} 1099s for this client" unless state.cornerstone_files
      # Nothing is due: there is no sign-off to record and no file to submit.
      # The checklist's filing-evidence panel shows the same message.
      raise Error, "No 1099s to file for #{tax_year}" if state.report && state.payee_rows.empty?
      raise Error, "Mark the #{tax_year} 1099s ready in the year-end checklist first" unless state.readiness&.marked?
      raise Error, "The 1099s changed after they were marked ready. Review them and mark them ready again." unless state.final

      return
    end

    report = Form1099NecAggregator.new(company, tax_year).generate
    raise Error, "There are no reportable 1099-NEC contractors for this tax year" if report.dig(:meta, :reportable_count).to_i.zero?

    issues = report.fetch(:reportable_contractors).flat_map { |row| row.fetch(:compliance_issues) }
    raise Error, "Resolve all reportable contractor filing issues before recording the submission" if issues.any?
  end

  def source_for(record)
    return PayrollFilingSourceSnapshot::Result.new(snapshot: record.source_snapshot, fingerprint: record.source_fingerprint) if record && event_type != "resubmitted"

    source = PayrollFilingSourceSnapshot.new(company: company, tax_year: tax_year, quarter: quarter).call
    return source unless @federal_source

    PayrollFilingSourceSnapshot::Result.new(snapshot: source.snapshot.merge(federal_941: @federal_source), fingerprint: source.fingerprint)
  end

  def build_record(source:, occurred_at:, sequence_number:, lineage_preserved:, supersedes_filing_record_id: nil)
    PayrollFilingRecord.create!(
      **identity,
      filing_kind: "original",
      sequence_number: sequence_number,
      amendment_track: "",
      lineage_preserved: lineage_preserved,
      superseded_at: nil,
      supersedes_filing_record_id: supersedes_filing_record_id,
      status: "submitted",
      submitted_at: occurred_at,
      confirmation_number: attributes[:reference_number].to_s.strip,
      source_fingerprint: source.fingerprint,
      source_snapshot: source.snapshot
    )
  end

  def parse_occurred_at!
    value = attributes[:occurred_at].presence
    return Time.current unless value

    Time.zone.parse(value.to_s) || raise(ArgumentError)
  rescue ArgumentError
    raise Error, "Event date and time is invalid"
  end

  def occurred_at_for_submission(record, occurred_at)
    event_type.in?(%w[submitted resubmitted]) ? occurred_at : record.submitted_at
  end

  def validate_chronology!(record, occurred_at)
    previous_at = record&.events&.maximum(:occurred_at)
    return if previous_at.blank? || occurred_at >= previous_at

    raise Error, "Event date and time cannot be before the previous filing event"
  end

  def return_filing?
    filing_type != "form_500_payment"
  end

  def normalized_optional_text(key)
    attributes[key].to_s.strip.presence
  end

  def retain_evidence_document!(locked_company)
    evidence_document.with_lock do
      raise Error, "Evidence must belong to this company" unless evidence_document.company_id == locked_company.id
      raise Error, "Choose a filing-evidence document" unless evidence_document.category == "filing_evidence"
      raise Error, "Filing evidence must be retained as an internal document" if evidence_document.visible_to_client?

      evidence_document.retain_as_evidence!
    end
  rescue ActiveRecord::RecordNotFound
    raise Error, "Evidence document is no longer available"
  rescue ClientDocumentScanner::Blocked => e
    raise Error, e.message
  end
end
