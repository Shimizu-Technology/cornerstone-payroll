# frozen_string_literal: true

class PayrollFilingEvidenceRecorder
  class Error < StandardError; end
  class Conflict < Error; end

  OUTCOME_EVENTS = %w[accepted accepted_with_errors rejected].freeze
  AMENDMENT_SUBMISSION_EVENTS = %w[submitted resubmitted].freeze

  def initialize(company:, actor:, attributes:, evidence_document: nil, evidence_document_builder: nil, uploaded_file_digest: nil)
    @company = company
    @actor = actor
    @attributes = attributes.to_h.with_indifferent_access
    @evidence_document = evidence_document
    @evidence_document_builder = evidence_document_builder
    @built_evidence = nil
    @uploaded_file_digest = uploaded_file_digest.presence || evidence_document_binding_digest(evidence_document)
    @replayed = false
  end

  def replayed?
    @replayed
  end

  # Canonical lock order, shared with protect_payroll_filing_records_lineage()
  # and protect_payroll_filing_events_document():
  #   Organization (FOR KEY SHARE)
  #   -> Company (FOR NO KEY UPDATE / FOR KEY SHARE)
  #   -> CompanyModuleSwitch (FOR SHARE)
  #   -> W2cCorrectionBatch (id ASC, FOR NO KEY UPDATE)
  #   -> Form941xCorrection (id ASC, FOR NO KEY UPDATE) [when binding a Form 941-X amendment]
  #   -> PayrollFilingRecord (id ASC, FOR NO KEY UPDATE / FOR SHARE)
  #   -> advisory(company: payroll_filing_evidence)
  #   -> ClientDocument (id ASC, FOR NO KEY UPDATE / FOR SHARE)
  # No ClientDocument row is locked until retain_documents!, so a writer that
  # already holds advisory(company) never waits on a document this call holds.
  # A filing record committed after the row locks but before the advisory lock
  # is never inspected or updated unlocked: the call raises Conflict instead.
  def call
    validate_base_identity!

    ModuleSwitch.with_open_locks(
      company,
      ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS,
      company_lock: "FOR NO KEY UPDATE"
    ) do |locked|
      locked_company = locked.fetch(:company)
      switch_on = locked.fetch(:activations).key?(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)

      if attributes[:idempotency_key].present?
        existing_event = PayrollFilingEvent.find_by(
          company_id: locked_company.id,
          idempotency_key: attributes[:idempotency_key]
        )
        if existing_event
          if PayrollFilingEventRequestMatcher.same_request?(
            event: existing_event,
            identity: identity,
            attributes: attributes,
            uploaded_file_digest: uploaded_file_digest
          )
            @replayed = true
            return existing_event
          end
          raise Conflict, "This idempotency key was already used for different filing evidence"
        end
      end

      validate_identity!
      validate_event!
      prelock_w2c_batches!(locked_company: locked_company)

      @locked_form_941x_correction = lock_form_941x_correction(locked_company: locked_company)

      pre_2026_w2_split = filing_type == "w2_gu_w3_ss" && tax_year < YearEnd::Checklist::FIRST_TAX_YEAR && agency.in?(%w[ssa drt])
      agencies_to_lock = pre_2026_w2_split ? [ agency, "legacy" ] : [ agency ]
      locked_records = PayrollFilingRecord.where(
        company_id: locked_company.id,
        filing_type: filing_type,
        tax_year: tax_year,
        quarter: quarter,
        agency: agencies_to_lock
      ).order(:id).lock("FOR NO KEY UPDATE").to_a
      locked_record_ids = locked_records.to_set(&:id)
      acquire_filing_evidence_advisory_lock!(locked_company: locked_company)
      locked_records = PayrollFilingRecord.where(
        company_id: locked_company.id,
        filing_type: filing_type,
        tax_year: tax_year,
        quarter: quarter,
        agency: agencies_to_lock
      ).order(:id).to_a
      if locked_records.any? { |row| !locked_record_ids.include?(row.id) }
        raise Conflict, "Filing chain changed concurrently; please retry."
      end
      identity_records = locked_records.select { |row| row.agency == agency }
      legacy_originals = pre_2026_w2_split ? locked_records.select { |row| row.agency == "legacy" && row.original? } : []

      recorded = if amendment?
        call_amendment!(
          locked_company: locked_company,
          switch_on: switch_on,
          identity_records: identity_records,
          legacy_originals: legacy_originals
        )
      else
        call_original!(
          locked_company: locked_company,
          switch_on: switch_on,
          identity_records: identity_records
        )
      end
      # The uploaded evidence is linked now, so its scan can start.
      @built_evidence&.start_scan_after_link!
      recorded
    end
  rescue ActiveRecord::RecordInvalid => e
    raise Error, e.record.errors.full_messages.join(", ")
  rescue ActiveRecord::RecordNotUnique
    raise Conflict, "The filing changed while this evidence was being saved. Reload and try again."
  rescue ArgumentError, Date::Error => e
    raise Error, e.message
  end

  private

  attr_reader :company, :actor, :attributes, :evidence_document, :evidence_document_builder, :uploaded_file_digest

  # A caller that passes an existing document has no upload bytes to hash, so
  # the idempotency key is bound to that document: a different document under
  # the same key is a conflict, not a replay.
  def evidence_document_binding_digest(document)
    return nil if document.nil?

    Digest::SHA256.hexdigest("client_document:#{document.id}")
  end

  def filing_type
    attributes[:filing_type].to_s
  end

  def filing_kind
    (attributes[:filing_kind].presence || "original").to_s
  end

  def original?
    filing_kind == "original"
  end

  def amendment?
    filing_kind == "amendment"
  end

  def amendment_track
    attributes[:amendment_track].to_s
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
    return attributes[:agency].to_s if amendment?

    tax_year < YearEnd::Checklist::FIRST_TAX_YEAR ? "legacy" : attributes[:agency].presence || "legacy"
  end

  def call_original!(locked_company:, switch_on:, identity_records:)
    preserved_chain = preserved_chain?(switch_on: switch_on, identity_records: identity_records)
    record = resolve_target_record!(identity_records, preserved_chain: preserved_chain)
    if record.nil? && PayrollFilingRecord.original_filing_amended?(**identity)
      raise Error, "An amendment already exists for this filing. Record further corrections as a new amendment."
    end
    preserve_lineage = preserved_chain || record&.lineage_preserved? || false
    validate_transition!(record)
    validate_original_sequence!(record, identity_records, preserve_lineage: preserve_lineage)

    download = submission_download!
    source = source_for(record)
    occurred_at = parse_occurred_at!
    occurred_at = validate_chronology!(record, occurred_at)
    retained_document, = retain_documents!(
      locked_company: locked_company,
      external_original_document_id: nil
    )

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

  def call_amendment!(locked_company:, switch_on:, identity_records:, legacy_originals:)
    chain = PayrollFilingRecord.amendment_chain_state(
      records: identity_records,
      amendment_track: amendment_track,
      legacy_originals: legacy_originals
    )
    occurred_at = parse_occurred_at!

    if event_type == "submitted"
      record_new_amendment!(
        locked_company: locked_company,
        switch_on: switch_on,
        chain: chain,
        occurred_at: occurred_at
      )
    elsif event_type == "resubmitted"
      record_amendment_retry!(
        locked_company: locked_company,
        switch_on: switch_on,
        chain: chain,
        occurred_at: occurred_at
      )
    else
      record_amendment_outcome!(
        locked_company: locked_company,
        identity_records: identity_records,
        chain: chain,
        occurred_at: occurred_at
      )
    end
  end

  def record_new_amendment!(locked_company:, switch_on:, chain:, occurred_at:)
    unless switch_on
      raise Error, "Filing corrections and amendments require the filing corrections module to be enabled"
    end
    validate_specialized_amendment_readiness!(locked_company: locked_company, chain: chain, occurred_at: occurred_at)
    if requested_filing_record_id.present?
      raise Error, "Use expected_head_id and expected_effective_baseline_id instead of filing_record_id when starting a new amendment"
    end
    if chain[:in_flight_amendment]
      raise Conflict, "An amendment is already in flight for this filing. Record its agency outcome before starting another amendment."
    end
    if chain[:amendments].empty?
      if chain[:in_app_original].present? && chain[:amendable_original].nil?
        raise Error, "Wait for the original filing agency outcome before recording an amendment"
      end
      if chain[:amendable_original].nil? && (chain[:originals].any? || chain[:legacy_originals].any?)
        raise Error, "An accepted original filing is required before recording an amendment; resubmit a rejected original instead"
      end
    end

    verify_expected_chain_state!(chain)

    head = chain[:chain_head]
    baseline = chain[:effective_baseline]
    if head&.amendment? && head.status == "rejected"
      raise Error, "Retry the rejected amendment with event_type 'resubmitted' instead of starting a new amendment"
    end

    next_sequence = chain[:amendments].map(&:sequence_number).max.to_i + 1
    if requested_sequence_number.present? && requested_sequence_number != next_sequence
      raise Conflict, "Expected amendment sequence ##{requested_sequence_number}, but the next amendment sequence is ##{next_sequence}."
    end

    ext_ref, ext_doc_id = resolve_amendment_external_origin!(head: head, retrying: false)
    occurred_at = validate_chronology!(head, occurred_at)
    retained_evidence, retained_ext_doc = retain_documents!(
      locked_company: locked_company,
      external_original_document_id: ext_doc_id
    )
    source = PayrollFilingSourceSnapshot.new(company: locked_company, tax_year: tax_year, quarter: quarter).call

    effective_group_id = if @locked_form_941x_correction.present?
      @locked_form_941x_correction.correction_group_id
    else
      normalized_optional_text(:correction_group_id)
    end

    record = PayrollFilingRecord.create!(
      **identity,
      filing_kind: "amendment",
      sequence_number: next_sequence,
      amendment_track: amendment_track,
      lineage_preserved: true,
      superseded_at: nil,
      supersedes_filing_record_id: head&.id,
      effective_baseline_filing_record_id: baseline&.id,
      correction_group_id: effective_group_id,
      external_original_reference: ext_ref,
      external_original_document_id: retained_ext_doc&.id,
      status: "submitted",
      submitted_at: occurred_at,
      confirmation_number: attributes[:reference_number].to_s.strip,
      source_fingerprint: source.fingerprint,
      source_snapshot: source.snapshot
    )

    event = create_event!(
      record: record,
      locked_company: locked_company,
      from_status: nil,
      source: source,
      occurred_at: occurred_at,
      download: nil,
      file_digest: @w2c_efw2c_download_audit&.metadata&.fetch("file_digest", nil),
      retained_document: retained_evidence
    )
    bind_form_941x_correction!(record)
    bind_locked_w2c_batch!(record: record, occurred_at: occurred_at)
    event
  end

  def record_amendment_retry!(locked_company:, switch_on:, chain:, occurred_at:)
    unless switch_on
      raise Error, "Filing corrections and amendments require the filing corrections module to be enabled"
    end
    validate_specialized_amendment_readiness!(locked_company: locked_company, chain: chain, occurred_at: occurred_at)
    if chain[:in_flight_amendment]
      raise Conflict, "An amendment is already in flight for this filing. Record its agency outcome before retrying."
    end

    head = chain[:chain_head]
    raise Conflict, "No amendment exists to resubmit. Reload and try again." unless head&.amendment?

    if requested_filing_record_id.present? && requested_filing_record_id != head.id
      raise Conflict, "This amendment attempt is no longer the current chain head. Reload and try again."
    end

    verify_expected_chain_state!(chain)

    unless head.status == "rejected"
      raise Error, "Only a rejected amendment can be resubmitted. Start a new amendment instead."
    end

    requested_group_id = normalized_optional_text(:correction_group_id)
    if requested_group_id.present? && requested_group_id != head.correction_group_id
      raise Conflict, "Correction group cannot change when retrying a rejected amendment"
    end

    next_sequence = chain[:amendments].map(&:sequence_number).max.to_i + 1
    if requested_sequence_number.present? && requested_sequence_number != next_sequence
      raise Conflict, "Expected amendment sequence ##{requested_sequence_number}, but the next amendment sequence is ##{next_sequence}."
    end

    ext_ref, ext_doc_id = resolve_amendment_external_origin!(head: head, retrying: true)
    occurred_at = validate_chronology!(head, occurred_at)
    retained_evidence, retained_ext_doc = retain_documents!(
      locked_company: locked_company,
      external_original_document_id: ext_doc_id
    )
    source = PayrollFilingSourceSnapshot.new(company: locked_company, tax_year: tax_year, quarter: quarter).call

    record = PayrollFilingRecord.create!(
      **identity,
      filing_kind: "amendment",
      sequence_number: next_sequence,
      amendment_track: amendment_track,
      lineage_preserved: true,
      superseded_at: nil,
      supersedes_filing_record_id: head.id,
      effective_baseline_filing_record_id: head.effective_baseline_filing_record_id,
      correction_group_id: head.correction_group_id,
      external_original_reference: ext_ref,
      external_original_document_id: retained_ext_doc&.id,
      status: "submitted",
      submitted_at: occurred_at,
      confirmation_number: attributes[:reference_number].to_s.strip,
      source_fingerprint: source.fingerprint,
      source_snapshot: source.snapshot
    )

    event = create_event!(
      record: record,
      locked_company: locked_company,
      from_status: "rejected",
      source: source,
      occurred_at: occurred_at,
      download: nil,
      file_digest: @w2c_efw2c_download_audit&.metadata&.fetch("file_digest", nil),
      retained_document: retained_evidence
    )
    bind_form_941x_correction!(record)
    bind_locked_w2c_batch!(record: record, occurred_at: occurred_at)
    event
  end

  def record_amendment_outcome!(locked_company:, identity_records:, chain:, occurred_at:)
    target_id = requested_filing_record_id
    raise Conflict, "Specify filing_record_id when updating an amendment filing." if target_id.nil?

    if attributes[:external_original_reference].present? || attributes[:external_original_document_id].present?
      raise Error, "External original reference and document cannot be changed on an outcome event"
    end

    record = chain[:amendments].find { |candidate| candidate.id == target_id }
    unless record
      other = identity_records.find { |candidate| candidate.id == target_id }
      raise Error, "Filing record does not match the requested amendment track or filing kind" if other
      raise Conflict, "This amendment attempt is no longer the current amendment head. Reload and try again." if chain[:amendments].any?

      raise Error, "Filing record not found"
    end

    if chain[:chain_head]&.id != record.id
      raise Conflict, "Only the current amendment head can be updated. Reload and try again."
    end
    if requested_expected_head_id.present? && requested_expected_head_id != record.id
      raise Conflict, "The amendment chain changed before this outcome was saved. Reload and try again."
    end
    if requested_expected_effective_baseline_id.present? && requested_expected_effective_baseline_id != chain[:effective_baseline]&.id
      raise Conflict, "The amendment baseline changed before this outcome was saved. Reload and try again."
    end
    if requested_sequence_number.present? && requested_sequence_number != record.sequence_number
      raise Conflict, "Expected amendment sequence ##{requested_sequence_number}, but target amendment is ##{record.sequence_number}."
    end

    allowed = {
      "submitted" => OUTCOME_EVENTS,
      "accepted" => %w[correction_needed],
      "accepted_with_errors" => %w[correction_needed],
      "rejected" => [],
      "needs_correction" => []
    }.fetch(record.status)
    unless event_type.in?(allowed)
      raise Error, "#{record.display_name} amendment cannot move from #{record.status.humanize.downcase} to #{event_type.humanize.downcase}"
    end

    if event_type == "correction_needed" && record.has_amendment_children?
      raise Error, "#{record.display_name} already has an amendment filed against it. Further corrections must proceed as a new amendment."
    end

    occurred_at = validate_chronology!(record, occurred_at)
    mef_rejection = normalized_mef_rejection!(occurred_at: occurred_at, record: record)
    retained_evidence, = retain_documents!(
      locked_company: locked_company,
      external_original_document_id: nil
    )
    event_snapshot = if mef_rejection.present?
      record.source_snapshot.to_h.merge("mef_rejection" => mef_rejection)
    else
      record.source_snapshot
    end
    source = PayrollFilingSourceSnapshot::Result.new(snapshot: event_snapshot, fingerprint: record.source_fingerprint)

    event = record_preserved_outcome!(
      locked_company: locked_company,
      record: record,
      source: source,
      occurred_at: occurred_at,
      download: nil,
      retained_document: retained_evidence
    )
    sync_drt_sibling_outcome!(locked_company: locked_company, record: record)
    event
  end

  def verify_expected_chain_state!(chain)
    actual_head_id = chain[:chain_head]&.id
    actual_baseline_id = chain[:effective_baseline]&.id
    return if requested_expected_head_id == actual_head_id && requested_expected_effective_baseline_id == actual_baseline_id

    raise Conflict, "The amendment chain changed before this submission was saved. Reload and try again."
  end

  def resolve_amendment_external_origin!(head:, retrying:)
    provided_ref = normalized_request_external_original_reference
    provided_doc_id = requested_external_original_document_id

    if @locked_form_941x_correction.present?
      derived_ref, derived_doc_id = derived_form_941x_external_origin(@locked_form_941x_correction)
      if derived_ref.present?
        if provided_ref.present? && provided_ref != derived_ref
          raise Error, "External original reference does not match the Form 941-X correction's verified external original"
        end
        if provided_doc_id.present? && provided_doc_id != derived_doc_id
          raise Error, "External original document does not match the Form 941-X correction's verified external original document"
        end
      elsif provided_ref.present? || provided_doc_id.present?
        if @locked_form_941x_correction.original_filing_record_id.present?
          raise Error, "External original reference and document cannot be supplied for a Form 941-X linked to an in-app original return"
        end
        raise Error, "Form 941-X correction does not have a complete verified external original reference"
      end
    end

    if head.nil?
      if @locked_form_941x_correction.present?
        derived_ref, derived_doc_id = derived_form_941x_external_origin(@locked_form_941x_correction)
        return [ derived_ref, derived_doc_id ] if derived_ref.present?
      end
      raise Error, "External original reference is required when no in-app original exists" if provided_ref.blank?

      return [ provided_ref, provided_doc_id ]
    end

    if head.external_original_reference.present?
      if provided_ref.present? && provided_ref != head.external_original_reference
        message = retrying ? "External original reference cannot change when retrying a rejected amendment" : "External original reference cannot change on an existing amendment chain"
        raise Error, message
      end
      if retrying
        if provided_doc_id.present? && provided_doc_id != head.external_original_document_id
          raise Error, "External original document cannot change when retrying a rejected amendment"
        end
        return [ head.external_original_reference, head.external_original_document_id ]
      end
      [ head.external_original_reference, provided_doc_id || head.external_original_document_id ]
    else
      if provided_ref.present? || provided_doc_id.present?
        raise Error, "External original references are only allowed when no in-app original exists for this filing"
      end
      [ nil, nil ]
    end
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
      raise Error, "Use filing_kind 'amendment' for amendment filings" if record.amendment?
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
    return @requested_filing_record_id if defined?(@requested_filing_record_id)

    parsed = PayrollFilingEventRequestMatcher.parse_optional_positive_integer(attributes[:filing_record_id].presence)
    raise Error, "Filing record not found" if parsed == :invalid

    @requested_filing_record_id = parsed
  end

  def requested_expected_head_id
    return @requested_expected_head_id if defined?(@requested_expected_head_id)

    parsed = PayrollFilingEventRequestMatcher.parse_optional_positive_integer(attributes[:expected_head_id])
    raise Error, "expected_head_id must be a positive integer" if parsed == :invalid

    @requested_expected_head_id = parsed
  end

  def requested_expected_effective_baseline_id
    return @requested_expected_effective_baseline_id if defined?(@requested_expected_effective_baseline_id)

    parsed = PayrollFilingEventRequestMatcher.parse_optional_positive_integer(attributes[:expected_effective_baseline_id])
    raise Error, "expected_effective_baseline_id must be a positive integer" if parsed == :invalid

    @requested_expected_effective_baseline_id = parsed
  end

  def requested_sequence_number
    return @requested_sequence_number if defined?(@requested_sequence_number)

    parsed = PayrollFilingEventRequestMatcher.parse_requested_sequence_number(attributes)
    raise Error, "Sequence number must be a positive integer" if parsed == :invalid

    @requested_sequence_number = parsed
  end

  def requested_correction_record_type
    attributes[:correction_record_type].to_s.strip.presence
  end

  def requested_correction_record_id
    return @requested_correction_record_id if defined?(@requested_correction_record_id)

    parsed = PayrollFilingEventRequestMatcher.parse_optional_positive_integer(attributes[:correction_record_id])
    raise Error, "correction_record_id must be a positive integer" if parsed == :invalid

    @requested_correction_record_id = parsed
  end

  def requested_external_original_document_id
    return @requested_external_original_document_id if defined?(@requested_external_original_document_id)

    parsed = PayrollFilingEventRequestMatcher.parse_optional_positive_integer(attributes[:external_original_document_id])
    raise Error, "External original document not found" if parsed == :invalid

    @requested_external_original_document_id = parsed
  end

  def normalized_request_external_original_reference
    return @normalized_request_external_original_reference if defined?(@normalized_request_external_original_reference)

    @normalized_request_external_original_reference = PayrollFilingEventRequestMatcher.normalize_external_original_reference(
      attributes[:external_original_reference],
      strict: true
    )
  end

  def preserved_chain?(switch_on:, identity_records:)
    return true if switch_on

    identity_records.size > 1 || identity_records.any? do |row|
      row.lineage_preserved? || row.amendment? || row.sequence_number > 1 || row.superseded? || row.has_amendment_children?
    end
  end

  def validate_original_sequence!(record, identity_records, preserve_lineage:)
    return if requested_sequence_number.nil?

    expected = if record.nil?
      1
    elsif preserve_lineage && event_type == "resubmitted"
      identity_records.select(&:original?).map(&:sequence_number).max.to_i + 1
    else
      record.sequence_number
    end
    return if requested_sequence_number == expected

    raise Conflict, "Expected filing sequence ##{requested_sequence_number}, but current sequence is ##{expected}."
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

  def create_event!(record:, locked_company:, from_status:, source:, occurred_at:, download:, retained_document:, file_digest: nil)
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
      file_digest: file_digest || download&.metadata&.fetch("file_digest", nil),
      request_target_record_id: requested_filing_record_id,
      request_target_omitted: requested_filing_record_id.nil?,
      request_filing_kind: filing_kind,
      request_amendment_track: amendment_track,
      request_expected_head_id: requested_expected_head_id,
      request_expected_effective_baseline_id: requested_expected_effective_baseline_id,
      request_sequence_number: requested_sequence_number,
      correction_record_type: requested_correction_record_type,
      correction_record_id: requested_correction_record_id,
      request_external_original_reference: normalized_request_external_original_reference,
      request_external_original_document_id: requested_external_original_document_id,
      request_occurred_at_omitted: attributes[:occurred_at].blank?,
      request_correction_group_id: normalized_optional_text(:correction_group_id),
      request_evidence_digest: uploaded_file_digest,
      idempotency_key: attributes[:idempotency_key].presence || SecureRandom.uuid
    )
  end

  def submission_download!
    return unless original? && quarter.nil? && tax_year >= YearEnd::Checklist::FIRST_TAX_YEAR && event_type.in?(%w[submitted resubmitted])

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

  def validate_base_identity!
    raise Error, "Unsupported filing type" unless filing_type.in?(PayrollFilingRecord::FILING_TYPES)
    raise Error, "Unsupported filing kind" unless filing_kind.in?(PayrollFilingRecord::FILING_KINDS)
    raise Error, "tax_year must be a valid tax year" unless tax_year.in?(2000..2200)
    raise Error, "quarter must be 1, 2, 3, or 4" if quarter.present? && !quarter.in?(1..4)
    raise Error, Company::DEMO_UNAVAILABLE_MESSAGE if company.legacy_demo?
    raise Error, "Test workspaces cannot record filings" if company.practice_copy?
  end

  def validate_identity!
    validate_amendment_track!
    validate_w2_amendment_agency!
    validate_correction_record_binding!
    requested_expected_head_id
    requested_expected_effective_baseline_id
    requested_sequence_number
    validate_correction_group_id!
    validate_mef_rejection_scope!
    validate_external_original_inputs!

    return if original? && evidence_document.nil? && evidence_document_builder.nil? && quarter.nil? && tax_year >= YearEnd::Checklist::FIRST_TAX_YEAR

    raise Error, "Choose the agency receipt or response file" if amendment? && evidence_document.nil? && evidence_document_builder.nil?
    return if evidence_document.nil? && evidence_document_builder.present?

    raise Error, "Evidence must belong to this company" unless evidence_document&.company_id == company.id
    raise Error, "Choose a filing-evidence document" unless evidence_document.category == "filing_evidence"
    raise Error, "Filing evidence must be retained as an internal document" if evidence_document.visible_to_client?
  end

  def validate_amendment_track!
    if original?
      raise Error, "Amendment track is only valid for Federal Form 941 amendments" if amendment_track.present?
    elsif filing_type == "federal_941"
      unless amendment_track.in?(PayrollFilingRecord::AMENDMENT_TRACKS)
        raise Error, "Choose an amendment track (adjustment or claim) for Form 941-X"
      end
    elsif amendment_track.present?
      raise Error, "Amendment track is only valid for Federal Form 941 amendments"
    end
  end

  def validate_w2_amendment_agency!
    return unless amendment? && filing_type == "w2_gu_w3_ss"
    return if agency.in?(%w[ssa drt])

    raise Error, "Choose Social Security (BSO) or Guam DRT (GuamTax) for W-2 amendments"
  end

  def validate_correction_record_binding!
    type = requested_correction_record_type
    record_id = requested_correction_record_id
    return if type.nil? && record_id.nil?

    raise Error, "Correction record type and ID must be provided together" unless type.present? && record_id.present?
    raise Error, "Correction record links are only valid for amendments" unless amendment?
    unless event_type.in?(AMENDMENT_SUBMISSION_EVENTS)
      raise Error, "Correction record links can only be set when submitting or resubmitting an amendment"
    end
    unless type.in?(PayrollFilingEvent::CORRECTION_RECORD_TYPES)
      raise Error, "Unsupported correction record type"
    end
    if type == "W2cCorrectionBatch" && !(filing_type == "w2_gu_w3_ss" && agency.in?(%w[ssa drt]))
      raise Error, "W2cCorrectionBatch can only be linked to SSA or Guam DRT W-2GU / W-3SS amendments"
    end
    if type == "Form941xCorrection" && filing_type != "federal_941"
      raise Error, "Form941xCorrection can only be linked to Federal Form 941 amendments"
    end
  end

  def lock_form_941x_correction(locked_company:)
    return nil unless amendment? && event_type.in?(AMENDMENT_SUBMISSION_EVENTS)
    return nil unless requested_correction_record_type == "Form941xCorrection" && requested_correction_record_id.present?

    Form941xCorrection.where(company_id: locked_company.id, id: requested_correction_record_id)
      .order(:id)
      .lock("FOR NO KEY UPDATE")
      .first
  end

  def bind_form_941x_correction!(record)
    return unless @locked_form_941x_correction

    @locked_form_941x_correction.update!(
      amendment_filing_record_id: record.id,
      status: "filed"
    )
  end

  def derived_form_941x_external_origin(correction)
    source = correction.original_source_fingerprint ? correction : Form941x::BaselineResolver.new(correction).inherited_source
    return [ nil, nil ] unless source&.external_original_reference.present?

    ref = source.external_original_reference.to_h
    filed_on = ref["original_filed_on"].to_s.strip.presence
    return [ nil, nil ] unless filed_on

    variant_label = ref["original_form_variant"] == "941_ss" ? "941-SS" : "941"
    derived = {
      "confirmation_number" => ref["confirmation_number"].to_s.strip.presence || "External Form #{variant_label}",
      "original_filed_on" => filed_on,
      "provider_label" => ref["provider_label"].to_s.strip.presence || "External prior provider"
    }
    [ derived, source.external_original_document_id ]
  end

  def validate_specialized_amendment_readiness!(locked_company:, chain:, occurred_at: nil)
    if filing_type == "w2_gu_w3_ss" && (agency == "ssa" || requested_correction_record_type == "W2cCorrectionBatch")
      lock_and_verify_w2c_batch!(locked_company: locked_company, occurred_at: occurred_at)
    elsif filing_type == "federal_941"
      validate_form_941x_amendment_readiness!(
        locked_company: locked_company,
        chain: chain,
        occurred_at: occurred_at
      )
    end
  end

  def validate_form_941x_amendment_readiness!(locked_company:, chain:, occurred_at:)
    error_message = "Form 941-X amendments require a ready Form 941-X correction record"
    unless requested_correction_record_type == "Form941xCorrection" && requested_correction_record_id.present?
      raise Error, error_message
    end

    correction = @locked_form_941x_correction
    unless correction && correction.company_id == locked_company.id &&
        correction.tax_year == tax_year && correction.quarter == quarter &&
        correction.amendment_track == amendment_track
      raise Error, error_message
    end

    unless correction.pending_irs_disposition?
      raise Conflict, "This Form 941-X correction already has a recorded IRS disposition and cannot be filed."
    end

    requested_group_id = normalized_optional_text(:correction_group_id)
    if correction.correction_group_id.present?
      if requested_group_id.present? && requested_group_id != correction.correction_group_id
        raise Error, "correction_group_id does not match the Form 941-X correction's correction group"
      end
    elsif requested_group_id.present?
      raise Error, "correction_group_id cannot be supplied for an unpaired Form 941-X correction"
    end

    linked_filing = if correction.amendment_filing_record_id.present?
      chain[:amendments].find { |row| row.id == correction.amendment_filing_record_id } || correction.amendment_filing_record
    end

    if event_type == "submitted"
      if linked_filing.present?
        if linked_filing.status == "rejected"
          raise Error, "Retry the rejected Form 941-X amendment with event_type 'resubmitted' instead of starting a new submission"
        end
        raise Conflict, "This Form 941-X correction already has an active amendment filing record."
      end
      if correction.status == "filed"
        raise Conflict, "This Form 941-X correction is already marked as filed."
      end
      raise Error, error_message unless correction.status == "ready_to_file"
    elsif event_type == "resubmitted"
      raise Error, error_message unless correction.status.in?(%w[ready_to_file filed])
      if linked_filing.nil?
        raise Error, "Only a Form 941-X correction with a rejected amendment filing can be resubmitted"
      end
      unless linked_filing.status == "rejected"
        raise Conflict, "Only a rejected Form 941-X amendment filing can be resubmitted."
      end
      unless chain[:chain_head]&.id == linked_filing.id
        raise Conflict, "This Form 941-X amendment attempt is no longer the current chain head. Reload and try again."
      end
    end

    if correction.manual_cpa_review_required?
      raise Error, "Form 941-X correction requires manual CPA review before filing."
    end
    if correction.baseline_verified_at.blank?
      raise Error, "Verify Column 2 against the filed return before recording Form 941-X filing."
    end
    if correction.linked_w2c_batch_id.present?
      batch = W2cCorrectionBatch.find_by(id: correction.linked_w2c_batch_id, company_id: locked_company.id)
      if batch.nil? || batch.status == "voided" || batch.tax_year != correction.tax_year || !batch.targets?("ssa")
        raise Conflict, "The linked W-2c correction batch was voided or is no longer eligible. Update the Form 941-X and mark it ready again."
      end
    end
    if correction.inputs_fingerprint.blank? || correction.compute_inputs_fingerprint != correction.inputs_fingerprint
      raise Conflict, "Form 941-X inputs changed after readiness was verified. Review and mark it ready again before recording filing."
    end

    unless Form941xCorrection.ready_for_filing_amendment?(
      correction,
      filing_type: filing_type,
      tax_year: tax_year,
      quarter: quarter,
      agency: agency,
      amendment_track: amendment_track
    )
      raise Error, error_message
    end

    if Form941x::BaselineResolver.new(correction).stale?
      raise Conflict, Form941x::CorrectionService::STALE_BASELINE_MESSAGE
    end
    if Form941x::CorrectionService.baseline_source_changed?(correction)
      raise Conflict, Form941x::CorrectionService::SOURCE_CHANGED_MESSAGE
    end
    unless Form941x::CorrectionService.source_original_current?(correction)
      raise Conflict, Form941x::CorrectionService::LINKED_ORIGINAL_MESSAGE
    end

    submission_date = PayrollBusinessClock.date_for(occurred_at)
    readiness = Form941x::CorrectionService.readiness(
      correction,
      today: submission_date,
      actual_filing_date: submission_date
    )
    if readiness[:blockers].any?
      raise Error, "Form 941-X cannot be filed on #{submission_date.iso8601}: #{readiness[:blockers].join(' ')}"
    end

    live_cpa = Form941x::CorrectionService.cpa_review_reasons(
      readiness.fetch(:result),
      readiness.fetch(:statute),
      readiness.fetch(:schedule_b)
    )
    if live_cpa.any?
      raise Error, "Form 941-X requires manual CPA review on #{submission_date.iso8601}: #{live_cpa.join(' ')}"
    end
  end

  def prelock_w2c_batches!(locked_company:)
    @prelocked_w2c_batch = nil
    @prelocked_drt_outcome_batches = []
    return unless amendment? && filing_type == "w2_gu_w3_ss"

    if event_type.in?(AMENDMENT_SUBMISSION_EVENTS)
      return unless requested_correction_record_type == "W2cCorrectionBatch" && requested_correction_record_id.present?

      @prelocked_w2c_batch = W2cCorrectionBatch.where(
        id: requested_correction_record_id,
        company_id: locked_company.id
      ).order(:id).lock("FOR NO KEY UPDATE").first
    elsif agency == "drt" && event_type.in?(OUTCOME_EVENTS) && requested_filing_record_id.present?
      @prelocked_drt_outcome_batches = W2cCorrectionBatch.where(
        company_id: locked_company.id,
        drt_filing_record_id: requested_filing_record_id
      ).order(:id).lock("FOR NO KEY UPDATE").to_a
    end
  end

  def lock_and_verify_w2c_batch!(locked_company:, occurred_at:)
    default_error = "SSA W-2c amendments require a ready W-2c correction batch"
    unless requested_correction_record_type == "W2cCorrectionBatch" && requested_correction_record_id.present?
      raise Error, default_error
    end

    batch = @prelocked_w2c_batch
    raise Error, default_error unless batch

    ActiveRecord::Associations::Preloader.new(
      records: [ batch ],
      associations: %i[items ssa_original_filing_record drt_original_filing_record ssa_filing_record drt_filing_record]
    ).call
    raise Error, "W-2c batch tax year does not match this filing" unless batch.tax_year == tax_year
    raise Error, "W-2c batch does not target #{agency.upcase}" unless batch.targets?(agency)
    raise Error, "Mark the W-2c batch ready to file before recording filing evidence" unless batch.status.in?(%w[ready_to_file filed])
    raise Error, "W-2c batch baseline verification and inputs fingerprint are required before filing" if batch.inputs_fingerprint.blank? || batch.baseline_verified_at.blank?
    unless batch.inputs_fingerprint == batch.compute_inputs_fingerprint
      raise Conflict, "W-2c batch inputs changed after it was marked ready. Reload and verify before filing."
    end
    raise Error, "W-2c batch has no employee corrections" if batch.items.empty?

    linked = batch.agency_filing_record_for(agency)
    if event_type == "submitted" && linked.present?
      if linked.status == "rejected"
        raise Error, "This W-2c batch's previous #{agency.upcase} filing was rejected. Use event_type 'resubmitted' to retry it."
      end
      raise Conflict, "This W-2c batch already has an active #{agency.upcase} filing record (##{linked.id}, #{linked.status.humanize.downcase})."
    elsif event_type == "resubmitted"
      raise Error, "No rejected #{agency.upcase} filing is linked to this W-2c batch to retry." if linked.nil?
      unless linked.status == "rejected"
        raise Conflict, "This W-2c batch's linked #{agency.upcase} filing is #{linked.status.humanize.downcase}, not rejected."
      end
    end

    @w2c_efw2c_download_audit = nil
    if agency == "ssa"
      ssa_complete_errors = W2c::Readiness.ssa_complete_blockers(batch)
      raise Error, ssa_complete_errors.join(" ") if ssa_complete_errors.any?

      as_of_date = occurred_at ? PayrollBusinessClock.date_for(occurred_at) : PayrollBusinessClock.today
      eligibility = W2c::ChannelEligibility.evaluate(batch, as_of: as_of_date)
      raise Error, eligibility.blockers.join(" ") unless eligibility.eligible?
      unless eligibility.effective_channel.in?(W2c::ChannelEligibility::SSA_CHANNELS)
        raise Error, "This W-2c batch is not eligible for SSA submission"
      end

      if eligibility.effective_channel == "efw2c_upload"
        download_audit = batch.latest_efw2c_download_audit
        unless download_audit
          raise Error, "Download the current SSA EFW2C file for this ready batch before recording an EFW2C upload submission"
        end
        @w2c_efw2c_download_audit = download_audit
      elsif eligibility.effective_channel == "paper_ssa"
        raise Error, "Enter the paper W-2c filing date (occurred_at) before recording a Paper SSA submission" if attributes[:occurred_at].blank?
      end
    else
      drt_errors = W2c::Readiness.original_blockers(batch, "drt") + W2c::Readiness.drt_original_blockers(batch)
      raise Error, drt_errors.join(" ") if drt_errors.any?
    end

    resolver = W2c::CumulativeBaselineResolver.new(
      company_id: locked_company.id,
      tax_year: tax_year,
      excluding_batch_id: batch.id
    )
    items = batch.items.to_a
    if batch.combined? && batch.ssa_filing_record_id.nil? && batch.drt_filing_record_id.nil?
      divergent = items.select { |item| resolver.divergent_shared_leaves(item: item).any? }
      if divergent.any?
        raise Conflict, "SSA and Guam DRT baselines diverged after this combined W-2c batch was marked ready. Void it and file separate single-agency batches."
      end
    end
    stale = items.select { |item| resolver.mismatches(item: item, agency: agency).any? }
    if stale.any?
      raise Conflict, "Previously Reported values on this W-2c batch no longer match the verified cumulative #{agency.upcase} baseline. Void this batch and start a new batch."
    end

    @locked_w2c_batch = batch
  end

  def bind_locked_w2c_batch!(record:, occurred_at:)
    return unless @locked_w2c_batch

    batch = @locked_w2c_batch
    if agency == "ssa"
      batch.ssa_filing_record_id = record.id
    elsif agency == "drt"
      batch.drt_filing_record_id = record.id
      existing_tracking = (batch.drt_sibling_tracking || {}).deep_dup
      batch.drt_sibling_tracking = existing_tracking.merge(
        "status" => "submitted",
        "reference" => W2c::Fields.redact_ssn_text(record.confirmation_number.to_s).first(255),
        "submitted_on" => PayrollBusinessClock.date_for(occurred_at).iso8601,
        "updated_at" => Time.current.utc.iso8601,
        "updated_by_id" => actor&.id
      ).compact
    end
    batch.status = "filed"
    batch.save!
  end

  def sync_drt_sibling_outcome!(locked_company:, record:)
    return unless record.filing_type == "w2_gu_w3_ss" && record.agency == "drt" && record.amendment?
    return unless event_type.in?(OUTCOME_EVENTS)

    prelocked_ids = @prelocked_drt_outcome_batches.map(&:id)
    if W2cCorrectionBatch.where(company_id: locked_company.id, drt_filing_record_id: record.id).where.not(id: prelocked_ids).exists?
      raise Conflict, "W-2c batch link changed concurrently; please retry."
    end

    mapped_status = event_type == "rejected" ? "rejected" : "accepted"
    @prelocked_drt_outcome_batches.each do |batch|
      next unless batch.company_id == locked_company.id && batch.drt_filing_record_id == record.id

      existing_tracking = (batch.drt_sibling_tracking || {}).deep_dup
      batch.drt_sibling_tracking = existing_tracking.merge(
        "status" => mapped_status,
        "updated_at" => Time.current.utc.iso8601,
        "updated_by_id" => actor&.id
      ).compact
      batch.save!
    end
  end

  def verify_ready_correction_record!(locked_company:, expected_type:, error_message:)
    unless requested_correction_record_type == expected_type && requested_correction_record_id.present?
      raise Error, error_message
    end

    model_class = expected_type.safe_constantize
    unless model_class && model_class < ActiveRecord::Base && model_class.respond_to?(:ready_for_filing_amendment?)
      raise Error, error_message
    end

    correction = model_class.find_by(id: requested_correction_record_id, company_id: locked_company.id)
    unless correction && model_class.ready_for_filing_amendment?(
      correction,
      filing_type: filing_type,
      tax_year: tax_year,
      quarter: quarter,
      agency: agency,
      amendment_track: amendment_track
    )
      raise Error, error_message
    end
  end

  def validate_correction_group_id!
    group_id = normalized_optional_text(:correction_group_id)
    return if group_id.nil?

    raise Error, "correction_group_id is only valid for amendments" unless amendment?
    raise Error, "correction_group_id must be 36 characters or fewer" if group_id.length > 36
  end

  def mef_rejection_supplied?
    attributes[:mef_rejection].present? ||
      PayrollFilingEventRequestMatcher::MEF_REJECTION_KEYS.any? do |key|
        attributes.key?(key) && !attributes[key].nil? && attributes[key] != ""
      end
  end

  def validate_mef_rejection_scope!
    return unless mef_rejection_supplied?
    return if amendment? && filing_type == "federal_941" && event_type == "rejected"

    raise Error, "MeF processing rejection details can only be recorded on a rejected Federal Form 941 amendment outcome"
  end

  def normalized_mef_rejection!(occurred_at:, record:)
    return nil unless mef_rejection_supplied?

    normalized = PayrollFilingEventRequestMatcher.normalize_mef_rejection(
      attributes,
      strict: true,
      fallback_rejected_at: occurred_at
    )
    return nil if normalized.nil?

    normalized.merge("filing_record_id" => record.id)
  end

  def validate_external_original_inputs!
    if original? && (attributes[:external_original_reference].present? || attributes[:external_original_document_id].present?)
      raise Error, "External original references are only valid for amendments"
    end

    normalized_request_external_original_reference
    requested_external_original_document_id
  end

  def validate_event!
    raise Error, "Unsupported filing event" unless event_type.in?(PayrollFilingEvent::EVENT_TYPES)
    raise Error, "Reference or confirmation number is required" if attributes[:reference_number].blank?
    raise Error, "Preparer name is required" if attributes[:preparer_name].blank?
    raise Error, "Idempotency key is required" if attributes[:idempotency_key].blank?
    if amendment? && attributes[:download_audit_id].present?
      raise Error, "Original e-file downloads cannot be attached to amendments"
    end

    # From the first checklist year an annual original submission is bound to
    # the final e-file instead and needs no signer. Earlier years keep it.
    if original? && (quarter.present? || tax_year < YearEnd::Checklist::FIRST_TAX_YEAR) && return_filing? && event_type.in?(%w[submitted resubmitted]) && attributes[:signer_name].blank?
      raise Error, "Signer name is required for a tax return submission"
    end
    if amendment? && event_type.in?(AMENDMENT_SUBMISSION_EVENTS) && attributes[:notes].blank?
      raise Error, "Describe the amendment reason before saving"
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

    if event_type.in?(%w[correction_needed resubmitted]) && record.filing_amended?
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
      raise Error, "#{YearEnd::Checklist.firm_name(company)} does not file #{tax_year} 1099s for this client" unless state.cornerstone_files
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

    PayrollFilingEventRequestMatcher.parse_occurred_at(value) || raise(Error, "Event date and time is invalid")
  end

  def occurred_at_for_submission(record, occurred_at)
    event_type.in?(%w[submitted resubmitted]) ? occurred_at : record.submitted_at
  end

  def validate_chronology!(record, occurred_at)
    if occurred_at > Time.current + 5.minutes
      raise Error, "Filing date and time cannot be in the future"
    end

    previous_at = record&.events&.maximum(:occurred_at)
    return occurred_at if previous_at.blank?

    if PayrollFilingEventRequestMatcher.date_only?(attributes[:occurred_at])
      if PayrollBusinessClock.date_for(occurred_at) < PayrollBusinessClock.date_for(previous_at)
        raise Error, "Filing date cannot be before the previous filing event"
      end

      [ occurred_at, previous_at ].max
    elsif occurred_at < previous_at
      raise Error, "Event date and time cannot be before the previous filing event"
    else
      occurred_at
    end
  end

  def return_filing?
    filing_type != "form_500_payment"
  end

  def normalized_optional_text(key)
    attributes[key].to_s.strip.presence
  end

  # Must match the company advisory key in protect_payroll_filing_records_lineage()
  # and protect_payroll_filing_events_document() verbatim, so every filing
  # evidence writer in a company serializes before any ClientDocument lock.
  def acquire_filing_evidence_advisory_lock!(locked_company:)
    PayrollFilingRecord.connection.execute(
      ApplicationRecord.sanitize_sql_array([
        "SELECT pg_advisory_xact_lock(hashtext(?))",
        "payroll_filing_evidence:#{locked_company.id}"
      ])
    )
  end

  # Runs only after every conflict, sequence, external-origin and chronology
  # check has passed, so ClientDocument rows are always locked last (id ASC),
  # after PayrollFilingRecord rows and advisory(company), never before them.
  def retain_documents!(locked_company:, external_original_document_id:)
    doc_ids = [ evidence_document&.id, external_original_document_id ].compact.uniq.sort
    locked_docs_by_id = if doc_ids.any?
      ClientDocument.where(company_id: locked_company.id, id: doc_ids)
        .order(:id)
        .lock("FOR NO KEY UPDATE")
        .index_by(&:id)
    else
      {}
    end

    ext_doc = locked_docs_by_id[external_original_document_id] if external_original_document_id.present?
    raise Error, "External original document not found" if external_original_document_id.present? && ext_doc.nil?

    if evidence_document.nil? && evidence_document_builder.present?
      validate_external_original_document!(ext_doc, locked_company: locked_company) if ext_doc.present?

      @built_evidence = evidence_document_builder.call(locked_company)
      retained_evidence = retain_evidence_document!(@built_evidence, locked_company: locked_company)
      ext_doc.update!(evidence_retained: true) if ext_doc && !ext_doc.evidence_retained?
      return [ retained_evidence, ext_doc ]
    end

    retained_evidence = if evidence_document.present?
      locked_evidence = locked_docs_by_id[evidence_document.id]
      raise Error, "Evidence document is no longer available" unless locked_evidence

      retain_evidence_document!(locked_evidence, locked_company: locked_company)
    end

    if ext_doc.present?
      validate_external_original_document!(ext_doc, locked_company: locked_company)
      ext_doc.update!(evidence_retained: true) unless ext_doc.evidence_retained?
    end

    [ retained_evidence, ext_doc ]
  rescue ActiveRecord::RecordNotFound
    raise Error, "Evidence document is no longer available"
  rescue ClientDocumentScanner::Blocked => e
    raise Error, e.message
  end

  def validate_external_original_document!(ext, locked_company:)
    raise Error, "External original document must belong to this company" unless ext.company_id == locked_company.id
    raise Error, "External original document must be active and unarchived" if ext.archived?

    ext.ensure_usable_for!(:download, staff_read: false)
  end

  def retain_evidence_document!(ev, locked_company:)
    raise Error, "Evidence must belong to this company" unless ev&.company_id == locked_company.id
    raise Error, "Choose a filing-evidence document" unless ev.category == "filing_evidence"
    raise Error, "Filing evidence must be retained as an internal document" if ev.visible_to_client?

    ev.ensure_linkable!
    ev.update!(evidence_retained: true) unless ev.evidence_retained?
    ev
  end
end
