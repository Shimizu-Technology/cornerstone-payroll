# frozen_string_literal: true

require "digest"

module Form941x
  # Staff writes for Form 941-X corrections. Every write takes the canonical
  # lock order Organization -> Company -> CompanyModuleSwitch ->
  # Form941xCorrection -> ClientDocument, so it serializes with
  # ClientDocument#archive_or_destroy! (which locks the company first) in
  # either order.
  class CorrectionService
    class Error < StandardError; end
    class ValidationError < Error; end
    class Conflict < Error; end
    class StaleBaseline < Conflict; end
    class NotFound < Error; end

    SWITCH_OFF_MESSAGE = "Corrected filings, notices & commit receipts is turned off for this company. " \
      "Recorded Form 941-X corrections stay readable."
    QUARTER_HOLD_MESSAGE = "Another Form 941-X correction is already pending IRS disposition for this quarter. " \
      "Record its IRS outcome, or void it if it was never filed, before starting another."
    STALE_BASELINE_MESSAGE = "Another Form 941-X for this quarter settled with the IRS after Column 2 was verified. " \
      "Verify Column 2 again against the updated IRS baseline."
    SOURCE_CHANGED_MESSAGE = "Column 2 was verified against a different original return. Verify Column 2 again."
    EDITABLE_ATTRIBUTES = %i[
      process_type includes_us_fit_withholding irc_3509_applicable overreporting_recovery_kind
      unpaid_assessment_reference prior_claim_for_same_overpayment prior_claim_reference overpayment_category_key
      irs_adjustment_impermissible_notice irs_impermissible_notice_reference original_filing_record_id
      discovery_date part4_explanation distinct_overpayment_note
    ].freeze
    BOOLEAN_ATTRIBUTES = %i[
      includes_us_fit_withholding irc_3509_applicable prior_claim_for_same_overpayment irs_adjustment_impermissible_notice
    ].freeze
    TEXT_LIMITS = {
      unpaid_assessment_reference: 255,
      prior_claim_reference: 255,
      overpayment_category_key: 100,
      irs_impermissible_notice_reference: 255,
      part4_explanation: 5_000,
      distinct_overpayment_note: 2_000
    }.freeze
    LINE_INPUT_KEYS = %w[
      corrected previously_reported share_split employee_share_wage_delta employer_share_wage_delta
      withholding_error_kind additional_medicare_wage_only
    ].freeze
    EXTERNAL_REFERENCE_KEYS = %w[original_filed_on original_form_variant confirmation_number provider_label].freeze
    DISPOSITION_REFERENCE_MESSAGES = {
      "partially_allowed" => "Add the IRS notice or transcript reference for the partial allowance.",
      "withdrawn_or_resolved" => "Add the IRS withdrawal or resolution proof reference.",
      "abandoned_unfiled" => "Add the MeF rejection ID or other reference showing the form was never filed."
    }.freeze
    DEFAULT_DISPOSITION_REFERENCE_MESSAGE = "Add the IRS notice, transcript, or letter reference that verifies this outcome."

    # The calculator reads PayrollBusinessClock.today on every call, so a
    # correction saved in December is judged as prior-year in January.
    def self.calculator_for(correction, line_inputs: nil)
      Calculator.new(
        tax_year: correction.tax_year,
        process_type: correction.process_type,
        line_values: line_inputs || correction.line_values,
        includes_us_fit_withholding: correction.includes_us_fit_withholding,
        irc_3509_applicable: correction.irc_3509_applicable,
        overreporting_recovery_kind: correction.overreporting_recovery_kind,
        unpaid_assessment_reference: correction.unpaid_assessment_reference
      )
    end

    # Adjustment bars from 26 CFR 31.6413(a)-2(d)(3)-(4). A Claim already
    # made for the same overpayment, in-app or externally verified, bars the
    # Adjustment; a distinct overpayment in the same quarter does not.
    def self.adjustment_bar_errors(correction)
      return [] unless correction.process_type == "overreported_adjustment"

      errors = []
      if correction.prior_claim_for_same_overpayment?
        errors << "A Claim was already filed for this same overpayment, so the Adjustment process is not available."
      end
      if correction.irs_adjustment_impermissible_notice?
        errors << "The IRS gave notice that the Adjustment process is not permitted for this overpayment."
      end

      overlapping, = partition_prior_claims(correction)
      if overlapping.any?
        labels = overlapping.map(&:label).join(", ")
        errors << "#{labels} already claims an overpayment in this quarter. Use an Adjustment only for a distinct " \
          "overpayment, and give both forms different overpayment categories."
      end
      errors
    end

    # A different category alone does not prove a distinct overpayment;
    # staff document why before review.
    def self.distinct_overpayment_blockers(correction)
      return [] unless correction.process_type == "overreported_adjustment"
      return [] if correction.distinct_overpayment_note.present?

      _, distinct = partition_prior_claims(correction)
      return [] if distinct.empty?

      [ "#{distinct.map(&:label).join(', ')} already claims a different overpayment category in this quarter. " \
        "Explain why this Adjustment's overpayment is distinct before review." ]
    end

    # Splits the quarter's non-abandoned Claims into those that may cover the
    # same overpayment (bar the Adjustment) and those with a different
    # normalized category.
    def self.partition_prior_claims(correction)
      prior_claims = Form941xCorrection
        .where(company_id: correction.company_id, tax_year: correction.tax_year, quarter: correction.quarter,
          process_type: "overreported_claim")
        .where.not(irs_disposition: "abandoned_unfiled")
      prior_claims = prior_claims.where.not(id: correction.id) if correction.persisted?
      key = Form941xCorrection.normalize_category_key(correction.overpayment_category_key)
      prior_claims.to_a.partition do |claim|
        claim_key = Form941xCorrection.normalize_category_key(claim.overpayment_category_key)
        key.nil? || claim_key.nil? || claim_key == key
      end
    end

    def self.readiness(correction)
      result = calculator_for(correction).call
      blockers = result.errors + result.readiness_blockers + adjustment_bar_errors(correction) +
        distinct_overpayment_blockers(correction)
      blockers << "Verify Column 2 against the filed return before review." if correction.baseline_verified_at.blank?
      blockers << SOURCE_CHANGED_MESSAGE if baseline_source_changed?(correction)
      blockers << "Link the accepted Form 941 original or attach the external original return." unless original_source_present?(correction)
      blockers << "Explain each correction in Part 4." if correction.part4_explanation.blank?
      { result: result, blockers: blockers.uniq }
    end

    def self.baseline_source_changed?(correction)
      return false if correction.baseline_verified_at.blank?

      snapshot = BaselineResolver.snapshot_of(correction)
      snapshot.nil? || snapshot["source"] != correction.original_source_fingerprint
    end

    def self.original_source_present?(correction)
      return true if correction.original_filing_record_id.present? || correction.external_original_document_id.present?

      Form941xCorrection.where(company_id: correction.company_id, tax_year: correction.tax_year, quarter: correction.quarter)
        .baseline_seeding
        .where("original_filing_record_id IS NOT NULL OR external_original_document_id IS NOT NULL")
        .exists?
    end

    # Accepted in-app Form 941 originals a correction may link as its source.
    def self.eligible_original_filing_records(company)
      PayrollFilingRecord.active_originals
        .where(company_id: company.id, filing_type: "federal_941", status: PayrollFilingRecord::AMENDABLE_STATUSES)
        .order(tax_year: :desc, quarter: :desc, id: :desc)
        .to_a
    end

    def self.downloadable_document_for(correction:, document_id:)
      raw = document_id.to_s
      return nil unless raw.match?(/\A[1-9]\d{0,18}\z/)

      doc_id = raw.to_i
      current = [ correction.external_original_document_id, correction.statute_extension_document_id ].include?(doc_id)
      historical = evidence_history(correction).any? do |entry|
        [ entry["previous_document_id"], entry["new_document_id"] ].include?(doc_id)
      end
      return nil unless current || historical

      ClientDocument.find_by(id: doc_id, company_id: correction.company_id)
    end

    def self.evidence_history(correction)
      AuditLog.where(company_id: correction.company_id, action: Form941xCorrection::EVIDENCE_AUDIT_ACTION,
        record_type: "form_941x_corrections", record_id: correction.id)
        .oldest_first
        .map do |log|
          metadata = log.metadata.to_h
          {
            "field" => metadata["field"],
            "previous_document_id" => metadata["previous_document_id"],
            "new_document_id" => metadata["new_document_id"],
            "linked_at" => log.created_at&.iso8601,
            "actor_name" => log.actor_name
          }
        end
    end

    def initialize(actor:, ip_address: nil, user_agent: nil, expected_organization_id: nil, today: PayrollBusinessClock.today)
      @actor = actor
      @ip_address = ip_address
      @user_agent = user_agent
      @expected_organization_id = expected_organization_id
      @today = today
    end

    def preview(company:, attributes:)
      ensure_company_eligible!(company)
      correction = Form941xCorrection.new(company: company)
      assign_identity!(correction, attributes)
      assign_attributes!(correction, attributes)
      baseline = BaselineResolver.new(correction).call
      lines = apply_baseline(normalize_line_inputs(attributes[:line_values]), baseline)
      result = self.class.calculator_for(correction, line_inputs: lines).call
      {
        result: result,
        adjustment_bar_errors: self.class.adjustment_bar_errors(correction),
        baseline: baseline
      }
    end

    def suggest_corrected(company:, tax_year:, quarter:)
      ensure_company_eligible!(company)
      report = Form941GuAggregator.new(company, tax_year, quarter).generate
      lines = report.fetch(:lines)
      {
        "line_8_ss_wages" => lines[:line5a_ss_wages],
        "line_11_ss_tips" => lines[:line5b_ss_tips],
        "line_12_medicare_wages_tips" => lines[:line5c_medicare_wages],
        "line_13_additional_medicare_wages" => lines[:line5d_add_medicare_wages]
      }.compact.transform_values { |value| Calculator.format_money(Calculator.money(value)) }
    rescue Form941GuAggregator::MissingWageBase, ReportValidationError, KeyError => e
      raise ValidationError, "Payroll totals for this quarter are not available: #{e.message}"
    end

    def create!(company:, attributes:, &revalidate)
      attrs = attributes.to_h.symbolize_keys
      ensure_company_eligible!(company)
      translate_hold_errors do
        with_write_locks(company) do |locked_company|
          revalidate&.call(locked_company)
          correction = Form941xCorrection.new(company: locked_company, prepared_by: @actor, status: "draft",
            irs_disposition: "pending")
          assign_identity!(correction, attrs)
          correction.sequence_number = next_sequence_number(correction)
          assign_attributes!(correction, attrs)
          apply_calculation!(correction, attrs[:line_values])
          correction.save!
          audit!(correction, "form_941x_corrections#create", process_type: correction.process_type,
            total_tax_correction: Calculator.format_money(correction.total_tax_correction))
          correction
        end
      end
    end

    def update!(correction:, attributes:, &revalidate)
      attrs = attributes.to_h.symbolize_keys
      translate_hold_errors do
        with_locked_correction(correction, attrs[:lock_version], revalidate) do |fresh|
          raise ValidationError, "Only unfiled Form 941-X corrections can be edited." unless fresh.editable?

          assign_attributes!(fresh, attrs)
          unlinked_document_id = switch_to_in_app_original!(fresh)
          invalidate_baseline_if_source_changed!(fresh)
          line_inputs = attrs.key?(:line_values) ? attrs[:line_values] : fresh.line_values
          apply_calculation!(fresh, line_inputs)
          reset_review!(fresh)
          fresh.save!
          audit_evidence_link!(fresh, "external_original", unlinked_document_id, nil) if unlinked_document_id
          audit!(fresh, "form_941x_corrections#update", total_tax_correction: Calculator.format_money(fresh.total_tax_correction))
          fresh
        end
      end
    end

    def verify_baseline!(correction:, lock_version:, &revalidate)
      with_locked_correction(correction, lock_version, revalidate) do |fresh|
        raise ValidationError, "Only unfiled Form 941-X corrections can be verified." unless fresh.editable?
        if fresh.line_values.to_h.slice(*Calculator::LINE_KEYS).empty?
          raise ValidationError, "Enter the corrected lines before verifying Column 2."
        end
        unless self.class.original_source_present?(fresh)
          raise ValidationError, "Link the accepted Form 941 original or attach the external original return before verifying Column 2."
        end

        baseline = BaselineResolver.new(fresh).call(include_own_entries: true)
        fresh.baseline_verified_at = Time.current
        fresh.baseline_verified_by = @actor
        apply_calculation!(fresh, fresh.line_values, baseline: baseline)
        reset_review!(fresh)
        fresh.save!
        audit!(fresh, "form_941x_corrections#verify_baseline", applied_correction_ids: baseline.applied.keys)
        fresh
      end
    end

    def review!(correction:, lock_version:, &revalidate)
      with_locked_correction(correction, lock_version, revalidate) do |fresh|
        raise ValidationError, "Only draft corrections can be reviewed." unless fresh.status == "draft" && fresh.editable?

        sync_cpa_review!(fresh, ensure_ready_inputs!(fresh))
        fresh.status = "reviewed"
        fresh.reviewed_by = @actor
        fresh.reviewed_at = Time.current
        fresh.save!
        audit!(fresh, "form_941x_corrections#review")
        fresh
      end
    end

    # CPA review is recomputed live: a correction reviewed in December can
    # need manual review in January once its year becomes a prior year. The
    # refreshed flags are saved before refusing so the workspace shows why.
    def mark_ready!(correction:, lock_version:, &revalidate)
      refusal = nil
      ready = with_locked_correction(correction, lock_version, revalidate) do |fresh|
        raise ValidationError, "Review this correction before marking it ready to file." unless fresh.status == "reviewed" && fresh.editable?

        sync_cpa_review!(fresh, ensure_ready_inputs!(fresh))
        if fresh.manual_cpa_review_required?
          refusal = "Manual CPA review is required: #{fresh.manual_cpa_review_reasons.join(' ')}"
          fresh.save! if fresh.changed?
          next fresh
        end

        fresh.status = "ready_to_file"
        fresh.save!
        audit!(fresh, "form_941x_corrections#mark_ready")
        fresh
      end
      raise ValidationError, refusal if refusal

      ready
    end

    def void!(correction:, lock_version:, reason:, &revalidate)
      reason_text = reason.to_s.strip
      raise ValidationError, "Say why this correction is being voided." if reason_text.empty?

      with_locked_correction(correction, lock_version, revalidate) do |fresh|
        unless fresh.locally_voidable?
          raise ValidationError, "This Form 941-X was filed or submitted, so it cannot be voided here. " \
            "Record the verified IRS disposition to release the quarter."
        end

        now = Time.current
        fresh.status = "voided"
        fresh.irs_disposition = "abandoned_unfiled"
        fresh.verified_applied_deltas = {}
        fresh.irs_disposition_recorded_at = now
        fresh.irs_disposition_recorded_by = @actor
        fresh.irs_disposition_metadata = { "source" => "local_void", "reason" => reason_text.first(1_000), "never_submitted" => true }
        fresh.save!
        audit!(fresh, "form_941x_corrections#void", reason: reason_text.first(1_000))
        fresh
      end
    end

    # Agency outcomes on recorded corrections stay recordable after switch-off
    # so a filed correction can still release its quarter hold.
    # Every outcome needs proof: the IRS (or MeF) reference plus the notice
    # date or a note on how staff verified it.
    def record_disposition!(correction:, lock_version:, disposition:, verified_applied_deltas: nil, reference: nil,
      note: nil, disposition_date: nil, unfiled_confirmation: false, &revalidate)
      with_locked_correction(correction, lock_version, revalidate, require_switch: false) do |fresh|
        unless fresh.disposition_recordable?
          raise ValidationError, "Record an IRS disposition only for a filed Form 941-X that is still pending."
        end

        reference_text = reference.to_s.strip.first(255).presence
        note_text = note.to_s.strip.first(2_000).presence
        date = verify_disposition_proof!(disposition.to_s, reference_text, note_text, disposition_date)
        deltas = disposition_deltas!(fresh, disposition.to_s, verified_applied_deltas, note_text,
          ActiveModel::Type::Boolean.new.cast(unfiled_confirmation) == true)

        fresh.irs_disposition = disposition.to_s
        fresh.verified_applied_deltas = deltas
        fresh.irs_disposition_recorded_at = Time.current
        fresh.irs_disposition_recorded_by = @actor
        fresh.irs_disposition_metadata = {
          "reference" => reference_text,
          "note" => note_text,
          "disposition_date" => date&.iso8601,
          "unfiled_confirmation" => disposition.to_s == "abandoned_unfiled" ? true : nil
        }.compact
        fresh.save!
        audit!(fresh, "form_941x_corrections#record_disposition", irs_disposition: fresh.irs_disposition,
          verified_applied_deltas: deltas, reference: reference_text)
        fresh
      end
    end

    # Requires the loaded lock_version so a concurrent upload or edit returns
    # a conflict instead of silently replacing proof staff never saw.
    def attach_evidence!(correction:, field:, lock_version:, file: nil, client_document_id: nil, title: nil,
      external_original_reference: nil, statute_extension_authority: nil, &revalidate)
      field = field.to_s
      column = Form941xCorrection::EVIDENCE_FIELDS[field]
      raise ValidationError, "Choose external original or statute extension proof." unless column

      parse_lock_version!(lock_version)

      reference = field == "external_original" ? normalize_external_reference!(external_original_reference) : nil
      if file.present? == client_document_id.present?
        raise ValidationError, "Choose a file to upload or one existing client document to link."
      end
      raise ModuleSwitch::Off, SWITCH_OFF_MESSAGE unless ModuleSwitch.on?(correction.company, Form941xCorrection::SWITCH_KEY)

      upload = file.present? ? upload_file!(correction, file) : nil
      committed = false
      begin
        result = with_locked_correction(correction, lock_version, revalidate) do |fresh|
          raise ValidationError, "Evidence can change only before the correction is filed." unless fresh.editable?

          document = if upload
            create_uploaded_document!(fresh, upload, title, field)
          else
            ClientDocument.find_by(id: client_document_id.to_s.to_i, company_id: fresh.company_id)
          end
          raise NotFound, "Document not found" unless document

          document.with_lock do
            raise ValidationError, "Archived files cannot be used as Form 941-X proof." if document.archived?

            document.ensure_usable_for!(:download, staff_read: false)
            document.retain_as_evidence!
          end

          previous_id = fresh.public_send(column)
          fresh.public_send(:"#{column}=", document.id)
          if field == "external_original"
            # One source at a time: external proof replaces an in-app link.
            fresh.external_original_reference = reference
            fresh.original_filing_record_id = nil
          end
          fresh.statute_extension_authority = statute_extension_authority.to_s.strip.first(1_000).presence if field == "statute_extension" && statute_extension_authority
          fresh.has_statute_consent_agreement = true if field == "statute_extension"
          invalidate_baseline_if_source_changed!(fresh)
          reset_review!(fresh)
          fresh.save!
          audit_evidence_link!(fresh, field, previous_id, document.id)
          fresh
        end
        committed = true
        result
      ensure
        cleanup_upload!(upload) if upload && !committed
      end
    end

    private

    def ensure_company_eligible!(company)
      raise NotFound, "Company not found" unless company
      return unless company.practice_copy? || company.legacy_demo?

      raise ValidationError, "Form 941-X corrections are not available in practice companies."
    end

    def with_write_locks(company, require_switch: true)
      ModuleSwitch.with_open_locks(company, [ Form941xCorrection::SWITCH_KEY ],
        expected_organization_id: @expected_organization_id || company.organization_id) do |locked|
        locked_company = locked.fetch(:company)
        ensure_company_eligible!(locked_company)
        if require_switch && locked.fetch(:activations)[Form941xCorrection::SWITCH_KEY].blank?
          raise ModuleSwitch::Off, SWITCH_OFF_MESSAGE
        end

        yield locked_company
      end
    end

    def with_locked_correction(correction, lock_version, revalidate, require_switch: true)
      with_write_locks(correction.company, require_switch: require_switch) do |locked_company|
        revalidate&.call(locked_company)
        fresh = Form941xCorrection.lock.find_by(id: correction.id, company_id: locked_company.id)
        raise NotFound, "Form 941-X correction not found" unless fresh

        fresh.company = locked_company
        expected = parse_lock_version!(lock_version)
        raise ActiveRecord::StaleObjectError.new(fresh, "update") if fresh.lock_version != expected
        yield fresh
      end
    end

    def translate_hold_errors
      yield
    rescue ActiveRecord::RecordNotUnique => e
      raise Conflict, QUARTER_HOLD_MESSAGE if e.message.include?("idx_form_941x_corrections_pending_quarter_track")
      raise Conflict, "Another correction took this sequence number. Reload and try again." if e.message.include?("idx_form_941x_corrections_quarter_sequence")

      raise
    rescue ActiveRecord::StatementInvalid => e
      raise Conflict, QUARTER_HOLD_MESSAGE if e.message.include?("already pending IRS disposition for this quarter")

      raise
    end

    def assign_identity!(correction, attrs)
      tax_year = parse_integer(attrs[:tax_year])
      quarter = parse_integer(attrs[:quarter])
      raise ValidationError, "Choose a tax year." unless tax_year&.between?(2000, @today.year)
      raise ValidationError, "Choose a quarter from 1 to 4." unless quarter&.between?(1, 4)
      if tax_year == @today.year && quarter > ((@today.month - 1) / 3) + 1
        raise ValidationError, "A Form 941-X can only correct a quarter that has already ended or is in progress."
      end

      correction.tax_year = tax_year
      correction.quarter = quarter
    end

    def assign_attributes!(correction, attrs)
      EDITABLE_ATTRIBUTES.each do |name|
        next unless attrs.key?(name)

        value = attrs[name]
        value = ActiveModel::Type::Boolean.new.cast(value) == true if BOOLEAN_ATTRIBUTES.include?(name)
        if TEXT_LIMITS.key?(name)
          value = value.to_s.strip.presence
          raise ValidationError, "#{name.to_s.humanize} is too long." if value && value.length > TEXT_LIMITS[name]
        end
        value = Form941xCorrection.normalize_category_key(value) if name == :overpayment_category_key
        value = value.presence if name.in?(%i[overreporting_recovery_kind original_filing_record_id discovery_date])
        correction.public_send(:"#{name}=", value)
      end

      unless Form941xCorrection::PROCESS_TYPES.include?(correction.process_type)
        raise ValidationError, "Choose underreported, overreported Adjustment, or overreported Claim."
      end
      correction.amendment_track = Form941xCorrection.track_for(correction.process_type)
      correction.overreporting_recovery_kind = nil if correction.process_type == "underreported"
      if correction.discovery_date.present? && correction.discovery_date > @today
        raise ValidationError, "Discovery date cannot be in the future."
      end
    end

    # A verified Column 2 stays frozen (so a later IRS settlement surfaces as
    # a stale baseline at review); adding a line the frozen baseline never
    # verified sends the form back for verification.
    def apply_calculation!(correction, raw_line_inputs, baseline: nil)
      inputs = normalize_line_inputs(raw_line_inputs)
      baseline ||= BaselineResolver.frozen(correction)
      if baseline && correction.baseline_verified_at.present? && !(inputs.keys - baseline.known_keys).empty?
        correction.baseline_verified_at = nil
        correction.baseline_verified_by = nil
        baseline = nil
      end
      baseline ||= BaselineResolver.new(correction).call
      lines = apply_baseline(inputs, baseline)
      result = self.class.calculator_for(correction, line_inputs: lines).call
      raise ValidationError, result.errors.join(" ") unless result.valid?

      bars = self.class.adjustment_bar_errors(correction)
      raise ValidationError, bars.join(" ") if bars.any?

      line_values = result.line_values
      if correction.baseline_verified_at.present?
        line_values["baseline"] = baseline.snapshot.merge("source" => correction.original_source_fingerprint)
      end
      correction.line_values = line_values
      correction.total_tax_correction = result.total_tax_correction
      correction.manual_cpa_review_reasons = result.cpa_review_reasons
      correction.manual_cpa_review_required = result.cpa_review_reasons.any?
      correction.inputs_fingerprint = Digest::SHA256.hexdigest(fingerprint_payload(correction, lines).to_json)
      result
    end

    # Column 2 comes from the shared quarter baseline for every line it
    # knows; staff enter (and then verify) only lines no earlier correction
    # verified against the filed return.
    def apply_baseline(line_inputs, baseline)
      previously_reported = baseline.previously_reported
      line_inputs.to_h do |key, line|
        known = previously_reported[key]
        [ key, known ? line.merge("previously_reported" => known) : line ]
      end
    end

    def normalize_line_inputs(raw)
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      hash.stringify_keys.slice(*Calculator::LINE_KEYS).each_with_object({}) do |(key, line), acc|
        line_hash = line.respond_to?(:to_unsafe_h) ? line.to_unsafe_h : line
        raise ValidationError, "Line values must be objects." unless line_hash.is_a?(Hash)

        acc[key] = line_hash.stringify_keys.slice(*LINE_INPUT_KEYS)
      end
    end

    def ensure_ready_inputs!(correction)
      raise StaleBaseline, STALE_BASELINE_MESSAGE if BaselineResolver.new(correction).stale?

      readiness = self.class.readiness(correction)
      raise ValidationError, readiness[:blockers].join(" ") if readiness[:blockers].any?

      readiness.fetch(:result)
    end

    def sync_cpa_review!(correction, result)
      correction.manual_cpa_review_reasons = result.cpa_review_reasons
      correction.manual_cpa_review_required = result.cpa_review_reasons.any?
    end

    # Column 2 frozen against one original return must be verified again once
    # the source changes, so revised entries are not overwritten by a stale
    # snapshot.
    def invalidate_baseline_if_source_changed!(correction)
      return unless self.class.baseline_source_changed?(correction)

      correction.baseline_verified_at = nil
      correction.baseline_verified_by = nil
      correction.line_values = correction.line_values.to_h.except("baseline")
      reset_review!(correction)
    end

    # Linking the accepted in-app original replaces the external proof as the
    # source. The replaced file stays retained and downloadable from history.
    def switch_to_in_app_original!(correction)
      return nil unless correction.will_save_change_to_original_filing_record_id? && correction.original_filing_record_id.present?

      previous_id = correction.external_original_document_id
      correction.external_original_document_id = nil
      correction.external_original_reference = nil
      previous_id
    end

    def audit_evidence_link!(correction, field, previous_id, new_id)
      AuditLog.record!(
        user: @actor,
        company_id: correction.company_id,
        organization_id: correction.company.organization_id,
        action: Form941xCorrection::EVIDENCE_AUDIT_ACTION,
        record_type: "form_941x_corrections",
        record_id: correction.id,
        subject_name: correction.label,
        metadata: { field: field, previous_document_id: previous_id, new_document_id: new_id },
        ip_address: @ip_address,
        user_agent: @user_agent
      )
    end

    def reset_review!(correction)
      return if correction.status == "draft"

      correction.status = "draft"
      correction.reviewed_by = nil
      correction.reviewed_at = nil
    end

    def next_sequence_number(correction)
      Form941xCorrection.where(company_id: correction.company_id, tax_year: correction.tax_year, quarter: correction.quarter)
        .maximum(:sequence_number).to_i + 1
    end

    def verify_disposition_proof!(disposition, reference, note, raw_date)
      raise ValidationError, "Choose a verified IRS disposition." unless Form941xCorrection::TERMINAL_IRS_DISPOSITIONS.include?(disposition)
      raise ValidationError, DISPOSITION_REFERENCE_MESSAGES.fetch(disposition, DEFAULT_DISPOSITION_REFERENCE_MESSAGE) unless reference

      date = nil
      if raw_date.present?
        date = begin
          Date.iso8601(raw_date.to_s)
        rescue Date::Error
          raise ValidationError, "Enter the IRS notice date as a valid date."
        end
        raise ValidationError, "The IRS notice date cannot be in the future (Guam time)." if date > PayrollBusinessClock.today
      end
      unless date || note
        raise ValidationError, "Add the IRS notice or transcript date, or explain how you verified this outcome."
      end

      date
    end

    def disposition_deltas!(correction, disposition, raw_deltas, note, unfiled_confirmation)
      case disposition
      when "applied_as_filed"
        correction.line_values.to_h.slice(*Calculator::LINE_KEYS).each_with_object({}) do |(key, line), acc|
          difference = Calculator.money(line.to_h["difference"])
          acc[key] = Calculator.format_money(difference) unless difference.zero?
        end
      when "partially_allowed"
        verified_partial_deltas!(correction, raw_deltas)
      when "denied", "withdrawn_or_resolved"
        {}
      when "abandoned_unfiled"
        unless unfiled_confirmation && note
          raise ValidationError, "Confirm the form was never filed (or was rejected by MeF as unfiled) and explain how you verified it."
        end

        {}
      else
        raise ValidationError, "Choose a verified IRS disposition."
      end
    end

    def verified_partial_deltas!(correction, raw)
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      lines = correction.line_values.to_h
      deltas = hash.stringify_keys.each_with_object({}) do |(key, value), acc|
        raise ValidationError, "Unknown Form 941-X line #{key}." unless Calculator::LINE_KEYS.include?(key) && lines.key?(key)

        amount = begin
          Calculator.money(value)
        rescue ArgumentError, TypeError
          raise ValidationError, "Verified deltas #{Calculator::MONEY_FORMAT_MESSAGE}."
        end
        difference = Calculator.money(lines[key].to_h["difference"])
        if amount.nonzero? && (difference.zero? || amount.positive? != difference.positive? || amount.abs > difference.abs)
          raise ValidationError, "Line #{Calculator::LINE_DEFINITIONS.fetch(key)[:number]}: the IRS-allowed delta must " \
            "move in the same direction as Column 3 and cannot exceed it."
        end
        acc[key] = Calculator.format_money(amount) unless amount.zero?
      end
      raise ValidationError, "Enter the IRS-allowed delta for at least one line." if deltas.empty?

      deltas
    end

    def normalize_external_reference!(raw)
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      reference = hash.stringify_keys.slice(*EXTERNAL_REFERENCE_KEYS).transform_values { |value| value.to_s.strip.presence }.compact
      filed_on = begin
        Date.iso8601(reference["original_filed_on"].to_s)
      rescue Date::Error
        nil
      end
      raise ValidationError, "Enter the date the original return was filed." unless filed_on
      raise ValidationError, "The original filing date cannot be in the future (Guam time)." if filed_on > @today
      unless Form941xCorrection::ORIGINAL_FORM_VARIANTS.include?(reference["original_form_variant"])
        raise ValidationError, "Choose Form 941 or Form 941-SS for the original return."
      end
      %w[confirmation_number provider_label].each do |key|
        raise ValidationError, "#{key.humanize} is too long." if reference[key].to_s.length > 100
      end

      reference.merge("original_filed_on" => filed_on.iso8601)
    end

    def upload_file!(correction, file)
      unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename) && file.respond_to?(:content_type)
        raise ValidationError, "Please choose a file from your device and try again."
      end

      content_type = begin
        ClientDocumentFileValidator.new(file).validate!
      rescue ClientDocumentFileValidator::InvalidFile => e
        raise ValidationError, "#{file.original_filename}: #{e.message}"
      end
      sanitized = File.basename(file.original_filename.to_s).gsub(/[^A-Za-z0-9.\-_]/, "_")
      key = StagingStoragePolicy.new_key(
        "client_documents/company_#{correction.company_id}/#{Time.current.strftime('%Y/%m')}/#{SecureRandom.uuid}_#{sanitized}"
      )
      storage = R2StorageService.new
      storage.upload(key, file.tempfile || file, content_type: content_type)
      { storage: storage, key: key, file: file, content_type: content_type }
    end

    def create_uploaded_document!(correction, upload, title, field)
      file = upload.fetch(:file)
      label = field == "external_original" ? "Original Form 941" : "Statute extension proof"
      ClientDocument.create!(
        company: correction.company,
        uploaded_by: @actor,
        title: title.to_s.strip.presence&.first(255) || "#{correction.label} — #{label}",
        category: "filing_evidence",
        file_name: file.original_filename,
        file_key: upload.fetch(:key),
        content_type: upload.fetch(:content_type),
        file_size: file.size,
        scan_status: ClientDocumentScanner.adapter.initial_status,
        preview_status: ClientDocument.initial_preview_status_for(file),
        visible_to_client: false,
        shared_by_staff: true,
        evidence_retained: true
      )
    end

    def cleanup_upload!(upload)
      return if ClientDocument.where(file_key: upload.fetch(:key)).exists?

      upload.fetch(:storage).delete(upload.fetch(:key))
    rescue StandardError => e
      Rails.logger.error("Unable to clean failed Form 941-X upload: #{e.class}: #{e.message}")
    end

    def parse_integer(raw)
      return raw if raw.is_a?(Integer)

      Integer(raw.to_s, 10) if raw.to_s.match?(/\A\d{1,4}\z/)
    end

    def parse_lock_version!(raw)
      return raw if raw.is_a?(Integer) && !raw.negative?
      return Integer(raw, 10) if raw.is_a?(String) && raw.match?(/\A(?:0|[1-9]\d*)\z/)

      raise ValidationError, "lock_version is required. Reload the correction and try again."
    end

    def fingerprint_payload(correction, lines)
      {
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        process_type: correction.process_type,
        includes_us_fit_withholding: correction.includes_us_fit_withholding,
        irc_3509_applicable: correction.irc_3509_applicable,
        lines: lines.sort.to_h
      }
    end

    def audit!(correction, action, metadata = {})
      AuditLog.record!(
        user: @actor,
        company_id: correction.company_id,
        organization_id: correction.company.organization_id,
        action: action,
        record_type: "form_941x_corrections",
        record_id: correction.id,
        subject_name: correction.label,
        metadata: metadata.compact,
        ip_address: @ip_address,
        user_agent: @user_agent
      )
    end
  end
end
