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
    BASELINE_CHANGED_MESSAGE = "The quarter's Column 2 baseline changed after you loaded this Form 941-X. Reload it, " \
      "check Column 2, then verify again."
    LINKED_ORIGINAL_MESSAGE = "The linked Form 941 original is no longer this quarter's current accepted original " \
      "(it was replaced or its status changed). Link the replacement original and verify Column 2 again."
    EDITABLE_ATTRIBUTES = %i[
      process_type includes_us_fit_withholding irc_3509_applicable overreporting_recovery_kind
      unpaid_assessment_reference prior_claim_for_same_overpayment prior_claim_reference overpayment_category_key
      irs_adjustment_impermissible_notice irs_impermissible_notice_reference original_filing_record_id
      linked_w2c_batch_id amended_schedule_b part2_certifications cawr_w2_certification
      discovery_date part4_explanation distinct_overpayment_note
      expected_filing_date overpayment_paid_on lookback_eligible_payment_total underpayment_paid_on
      underpayment_payment_reference interest_free_exclusion_reason qualifying_postmark_proof
      has_statute_consent_agreement consent_executed_on consent_assessment_expires_on consent_refund_expires_on
      statute_extension_authority statute_extension_recoverable_cap
    ].freeze
    BOOLEAN_ATTRIBUTES = %i[
      includes_us_fit_withholding irc_3509_applicable prior_claim_for_same_overpayment irs_adjustment_impermissible_notice
      has_statute_consent_agreement
    ].freeze
    STATUTE_DATE_LABELS = {
      expected_filing_date: "Expected filing date",
      overpayment_paid_on: "Overpaid tax payment date",
      underpayment_paid_on: "Underreported tax payment date",
      consent_executed_on: "Consent execution date",
      consent_assessment_expires_on: "Consent assessment expiration",
      consent_refund_expires_on: "Consent refund claim expiration"
    }.freeze
    # Facts that already happened cannot carry a future (ChST) date.
    PAST_STATUTE_DATES = %i[overpayment_paid_on underpayment_paid_on consent_executed_on].freeze
    STATUTE_MONEY_LABELS = {
      lookback_eligible_payment_total: "Lookback-eligible payment total",
      statute_extension_recoverable_cap: "Recoverable cap under the consent"
    }.freeze
    TEXT_LIMITS = {
      unpaid_assessment_reference: 255,
      prior_claim_reference: 255,
      overpayment_category_key: 100,
      irs_impermissible_notice_reference: 255,
      part4_explanation: 5_000,
      distinct_overpayment_note: 2_000,
      underpayment_payment_reference: 255,
      statute_extension_authority: 1_000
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
    FORM_941SS_DISCONTINUED_MESSAGE = "Form 941-SS was discontinued after 2023. Quarters in 2024 and later use Form 941; " \
      "choose Form 941 for the original return."

    # The calculator reads PayrollBusinessClock.today on every call, so a
    # correction saved in December is judged as prior-year in January.
    def self.calculator_for(correction, line_inputs: nil, today: PayrollBusinessClock.today)
      Calculator.new(
        tax_year: correction.tax_year,
        quarter: correction.quarter,
        process_type: correction.process_type,
        line_values: line_inputs || correction.line_values,
        includes_us_fit_withholding: correction.includes_us_fit_withholding,
        irc_3509_applicable: correction.irc_3509_applicable,
        overreporting_recovery_kind: correction.overreporting_recovery_kind,
        unpaid_assessment_reference: correction.unpaid_assessment_reference,
        original_form_variant: original_form_variant(correction),
        today: today
      )
    end

    # A correction without a source of its own files against the original
    # return an earlier quarter correction verified, so that return's form
    # variant (Form 941 or 941-SS) still governs Lines 6-7.
    def self.original_form_variant(correction)
      own = correction.external_original_reference.to_h["original_form_variant"]
      return own if own || correction.original_source_fingerprint

      BaselineResolver.new(correction).inherited_source&.external_original_reference.to_h["original_form_variant"]
    end

    # The linked in-app original, own or inherited, must still be the
    # quarter's current accepted Form 941 original.
    def self.source_original_current?(correction)
      return false unless correction.linked_original_current?
      return true if correction.original_source_fingerprint

      BaselineResolver.new(correction).inherited_source&.linked_original_current? != false
    end

    # The Column 2 baseline Verify Column 2 would freeze right now.
    def self.baseline_fingerprint(correction)
      BaselineResolver.new(correction).call(include_own_entries: true).fingerprint
    end

    # Bars that rule a process out before staff pick it, keyed by process.
    def self.process_bars(correction, result, include_statute: true)
      current = correction.process_type
      correction.process_type = "overreported_adjustment"
      {
        "overreported_adjustment" => adjustment_bar_errors(correction, result, include_statute: include_statute),
        "overreported_claim" => result.claim_bar_errors
      }
    ensure
      correction.process_type = current
    end

    # Drafts whose statute clocks depend on proof attached after creation
    # (an external original whose filing date is not recorded yet, or a claimed
    # section 6511(c) consent without its verified agreement file) can still be
    # saved as drafts; review and mark_ready enforce all statute bars unconditionally.
    def self.statute_adjustment_bar_deferred_for_draft?(correction, statute)
      statute.original_filed_on.nil? ||
        (correction.has_statute_consent_agreement? && (!statute.consent_verified || correction.statute_extension_document_id.blank?))
    end

    # Adjustment bars from 26 CFR 31.6413(a)-2(d)(2)-(4). A Claim already
    # made for the same overpayment, in-app or externally verified, bars the
    # Adjustment; a distinct overpayment in the same quarter does not. Paid
    # tax within 90 days of the controlling refund statute (or past it) also
    # rules the Adjustment out. result is the calculation being saved or
    # previewed; without it the stored total applies.
    def self.adjustment_bar_errors(correction, result = nil, statute: nil, include_statute: true)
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
      return errors unless include_statute

      errors + (statute || statute_for(correction, result)).adjustment_blocking_reasons
    end

    # Statute clocks, refund cap, and interest-free checks as of today (ChST).
    def self.statute_for(correction, result = nil, today: PayrollBusinessClock.today, actual_filing_date: nil)
      StatuteEngine.for(correction,
        total_tax_correction: result ? result.total_tax_correction : correction.total_tax_correction,
        claim_bar_errors: result ? result.claim_bar_errors : [],
        today: today,
        actual_filing_date: actual_filing_date).call
    end

    def self.schedule_b_for(correction, result: nil, statute: nil)
      ScheduleBEngine.for(correction, result: result, statute: statute).call
    end

    def self.certifications_for(correction, result: nil, statute: nil, today: PayrollBusinessClock.today)
      CertificationsValidator.for(correction, result: result, statute: statute, today: today).call
    end

    def self.cpa_review_reasons(result, statute, schedule_b = nil)
      (result.cpa_review_reasons + statute.manual_cpa_review_reasons + (schedule_b ? schedule_b.manual_cpa_review_reasons : [])).uniq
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

    def self.bound_filing_date(correction)
      return nil unless correction.status == "filed"

      submitted = correction.amendment_filing_record&.submitted_at
      submitted && PayrollBusinessClock.date_for(submitted)
    end

    def self.readiness(correction, today: PayrollBusinessClock.today, actual_filing_date: nil)
      actual_filing_date ||= bound_filing_date(correction)
      result = calculator_for(correction, today: today).call
      statute = statute_for(correction, result, today: today, actual_filing_date: actual_filing_date)
      schedule_b = schedule_b_for(correction, result: result, statute: statute)
      certifications = certifications_for(correction, result: result, statute: statute, today: today)
      blockers = result.errors + result.readiness_blockers + adjustment_bar_errors(correction, result, statute: statute) +
        distinct_overpayment_blockers(correction) + statute.blocking_reasons +
        schedule_b.errors + schedule_b.readiness_blockers +
        certifications.errors + certifications.readiness_blockers
      blockers << "Verify Column 2 against the filed return before review." if correction.baseline_verified_at.blank?
      blockers << SOURCE_CHANGED_MESSAGE if baseline_source_changed?(correction)
      blockers << LINKED_ORIGINAL_MESSAGE unless source_original_current?(correction)
      blockers << "Link the accepted Form 941 original or attach the external original return." unless original_source_present?(correction)
      blockers << "Explain each correction in Part 4." if correction.part4_explanation.blank?
      { result: result, statute: statute, schedule_b: schedule_b, certifications: certifications, blockers: blockers.uniq }
    end

    def self.baseline_source_changed?(correction)
      return false if correction.baseline_verified_at.blank?

      snapshot = BaselineResolver.snapshot_of(correction)
      snapshot.nil? || snapshot["source"] != correction.original_source_fingerprint
    end

    def self.original_source_present?(correction)
      return true if correction.original_filing_record_id.present? || correction.external_original_document_id.present?

      BaselineResolver.new(correction).inherited_source.present?
    end

    # Accepted in-app Form 941 originals a correction may link as its source.
    def self.eligible_original_filing_records(company)
      PayrollFilingRecord.active_originals
        .where(company_id: company.id, filing_type: "federal_941", status: PayrollFilingRecord::AMENDABLE_STATUSES)
        .order(tax_year: :desc, quarter: :desc, id: :desc)
        .to_a
    end

    # Non-void same-company SSA W-2c batches eligible for Part 2 Line 3 CAWR linkage.
    def self.eligible_w2c_batches(company)
      W2cCorrectionBatch.where(company_id: company.id)
        .not_voided
        .for_agency("ssa")
        .includes(:items)
        .order(tax_year: :desc, sequence_number: :desc, id: :desc)
        .to_a
    end

    # Confirmed federal deposit schedules by tax year for operator guidance.
    def self.depositor_schedules_by_year(company)
      FederalDepositScheduleDetermination.where(company_id: company.id)
        .where.not(reviewed_by_id: nil, reviewed_at: nil, schedule: nil)
        .order(:tax_year)
        .each_with_object({}) do |det, acc|
          acc[det.tax_year.to_s] = det.schedule if det.confirmed?
        end
    end

    def self.downloadable_document_for(correction:, document_id:)
      raw = document_id.to_s
      return nil unless raw.match?(/\A[1-9]\d{0,18}\z/)

      doc_id = raw.to_i
      current = [ correction.external_original_document_id, correction.statute_extension_document_id ].include?(doc_id)
      historical = evidence_history(correction).any? do |entry|
        [ entry["previous_document_id"], entry["new_document_id"] ].include?(doc_id)
      end
      attempt_proof = false
      unless current || historical
        attempt_record_ids = SubmissionAttempts.for(correction).map(&:id)
        attempt_record_ids << correction.amendment_filing_record_id if correction.amendment_filing_record_id.present?
        attempt_proof = attempt_record_ids.any? && PayrollFilingEvent.where(
          company_id: correction.company_id,
          payroll_filing_record_id: attempt_record_ids.uniq,
          evidence_document_id: doc_id
        ).exists?
      end
      return nil unless current || historical || attempt_proof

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

    def initialize(actor:, ip_address: nil, user_agent: nil, expected_organization_id: nil, today: nil)
      @actor = actor
      @ip_address = ip_address
      @user_agent = user_agent
      @expected_organization_id = expected_organization_id
      @explicit_today = today
    end

    # With correction_id, previews an edit under the same Column 2 rules as
    # update!: the draft's frozen baseline while its source and verified
    # lines are unchanged, otherwise the live quarter baseline. Nothing is
    # saved.
    def preview(company:, attributes:, correction_id: nil)
      ensure_company_eligible!(company)
      attrs = attributes.to_h.symbolize_keys
      correction = if correction_id.present?
        raw_id = correction_id.to_s
        found = Form941xCorrection.find_by(id: raw_id.to_i, company_id: company.id) if raw_id.match?(/\A[1-9]\d{0,18}\z/)
        found || raise(NotFound, "Form 941-X correction not found")
      else
        Form941xCorrection.new(company: company).tap { |draft| assign_identity!(draft, attrs) }
      end
      assign_attributes!(correction, attrs)
      if correction.persisted?
        switch_to_in_app_original!(correction)
        invalidate_baseline_if_source_changed!(correction)
      end
      lines, baseline = resolve_lines(correction, attrs.key?(:line_values) ? attrs[:line_values] : correction.line_values)
      result = self.class.calculator_for(correction, line_inputs: lines, today: current_today).call
      statute = self.class.statute_for(correction, result, today: current_today)
      schedule_b = self.class.schedule_b_for(correction, result: result, statute: statute)
      certifications = self.class.certifications_for(correction, result: result, statute: statute, today: current_today)
      include_statute = !self.class.statute_adjustment_bar_deferred_for_draft?(correction, statute)
      {
        result: result,
        statute: statute,
        schedule_b: schedule_b,
        certifications: certifications,
        adjustment_bar_errors: self.class.adjustment_bar_errors(correction, result, statute: statute, include_statute: include_statute),
        process_bars: self.class.process_bars(correction, result, include_statute: include_statute),
        baseline: baseline,
        baseline_verified: correction.baseline_verified_at.present?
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
          apply_calculation!(
            correction,
            attrs[:line_values],
            cawr_explicitly_submitted: attrs.key?(:cawr_w2_certification),
            snapshot_explicitly_submitted: cawr_snapshot_explicitly_submitted?(attrs)
          )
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
          raise ValidationError, "Only unfiled Form 941-X corrections (or rejected filings reopened for repair) can be edited." unless fresh.editable?
          if fresh.amendment_filing_record_id.present? && attrs.key?(:process_type) && attrs[:process_type].to_s != fresh.process_type
            raise ValidationError, "Process type cannot be changed after a Form 941-X submission attempt."
          end
          if fresh.paired_941x_correction_id.present? && attrs.key?(:process_type) && attrs[:process_type].to_s != fresh.process_type
            raise ValidationError, "Process type cannot be changed while this Form 941-X is paired in a correction group."
          end

          assign_attributes!(fresh, attrs)
          unlinked_document_id = switch_to_in_app_original!(fresh)
          invalidate_baseline_if_source_changed!(fresh)
          line_inputs = attrs.key?(:line_values) ? attrs[:line_values] : fresh.line_values
          apply_calculation!(
            fresh,
            line_inputs,
            cawr_explicitly_submitted: attrs.key?(:cawr_w2_certification),
            snapshot_explicitly_submitted: cawr_snapshot_explicitly_submitted?(attrs)
          )
          reset_review!(fresh)
          fresh.save!
          audit_evidence_link!(fresh, "external_original", unlinked_document_id, nil) if unlinked_document_id
          audit!(fresh, "form_941x_corrections#update", total_tax_correction: Calculator.format_money(fresh.total_tax_correction))
          fresh
        end
      end
    end

    # expected_baseline_fingerprint is the baseline_fingerprint staff loaded;
    # if another correction settled since, the verification is refused
    # instead of freezing a Column 2 staff never saw.
    def verify_baseline!(correction:, lock_version:, expected_baseline_fingerprint:, &revalidate)
      expected = expected_baseline_fingerprint.is_a?(String) ? expected_baseline_fingerprint.strip : ""
      raise ValidationError, "expected_baseline_fingerprint is required. Reload the correction and try again." if expected.empty?

      with_locked_correction(correction, lock_version, revalidate) do |fresh|
        raise ValidationError, "Only unfiled Form 941-X corrections can be verified." unless fresh.editable?
        if fresh.line_values.to_h.slice(*Calculator::LINE_KEYS).empty?
          raise ValidationError, "Enter the corrected lines before verifying Column 2."
        end
        unless self.class.original_source_present?(fresh)
          raise ValidationError, "Link the accepted Form 941 original or attach the external original return before verifying Column 2."
        end
        raise ValidationError, LINKED_ORIGINAL_MESSAGE unless self.class.source_original_current?(fresh)
        ensure_proof_usable!(fresh)

        baseline = BaselineResolver.new(fresh).call(include_own_entries: true)
        raise StaleBaseline, BASELINE_CHANGED_MESSAGE unless baseline.fingerprint == expected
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

        sync_statute_and_cpa_review!(fresh, ensure_ready_inputs!(fresh))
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
        ensure_proof_usable!(fresh)

        sync_statute_and_cpa_review!(fresh, ensure_ready_inputs!(fresh))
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

    def reopen_after_rejection!(correction:, lock_version:, &revalidate)
      with_locked_correction(correction, lock_version, revalidate) do |fresh|
        unless fresh.reopenable_after_rejection?
          raise ValidationError, "Only a filed Form 941-X with a rejected amendment filing and pending IRS " \
            "disposition can be reopened for repair."
        end

        rejected_filing_id = fresh.amendment_filing_record_id
        fresh.status = "draft"
        fresh.reviewed_by = nil
        fresh.reviewed_at = nil
        fresh.inputs_fingerprint = nil
        result = self.class.calculator_for(fresh, today: current_today).call
        statute = self.class.statute_for(fresh, result, today: current_today)
        schedule_b = self.class.schedule_b_for(fresh, result: result, statute: statute)
        fresh.schedule_b_mode = schedule_b.mode
        apply_statute_and_cpa_review!(fresh, result, statute, schedule_b)
        fresh.save!
        audit!(fresh, "form_941x_corrections#reopen_after_rejection",
          rejected_amendment_filing_record_id: rejected_filing_id)
        fresh
      end
    end

    def void!(correction:, lock_version:, reason:, &revalidate)
      reason_text = reason.to_s.strip
      raise ValidationError, "Say why this correction is being voided." if reason_text.empty?

      with_write_locks(correction.company) do |locked_company|
        revalidate&.call(locked_company)

        target_ids = [ correction.id ]
        current_partner_id = Form941xCorrection.where(id: correction.id, company_id: locked_company.id)
          .pick(:paired_941x_correction_id)
        target_ids << current_partner_id if current_partner_id.present?
        locked_rows = Form941xCorrection.where(id: target_ids.uniq, company_id: locked_company.id)
          .order(:id)
          .lock
          .index_by(&:id)

        fresh = locked_rows[correction.id]
        raise NotFound, "Form 941-X correction not found" unless fresh

        fresh.company = locked_company
        expected = parse_lock_version!(lock_version)
        raise ActiveRecord::StaleObjectError.new(fresh, "update") if fresh.lock_version != expected

        unless fresh.locally_voidable?
          raise ValidationError, "This Form 941-X was filed or submitted, so it cannot be voided here. " \
            "Record the verified IRS disposition to release the quarter."
        end

        partner_id = fresh.paired_941x_correction_id
        partner = partner_id.present? ? (locked_rows[partner_id] || Form941xCorrection.lock.find_by(id: partner_id, company_id: locked_company.id)) : nil
        group_id = fresh.correction_group_id

        now = Time.current
        fresh.status = "voided"
        fresh.irs_disposition = "abandoned_unfiled"
        fresh.verified_applied_deltas = {}
        fresh.irs_disposition_recorded_at = now
        fresh.irs_disposition_recorded_by = @actor
        fresh.paired_941x_correction_id = nil
        fresh.irs_disposition_metadata = {
          "source" => "local_void",
          "reason" => reason_text.first(1_000),
          "never_submitted" => true,
          "correction_group_id" => group_id,
          "former_paired_941x_correction_id" => partner_id
        }.compact
        fresh.save!

        if partner && partner.paired_941x_correction_id == fresh.id
          partner.company = locked_company
          partner.update!(paired_941x_correction_id: nil)
        end

        audit!(fresh, "form_941x_corrections#void",
          reason: reason_text.first(1_000),
          correction_group_id: group_id,
          former_paired_941x_correction_id: partner_id)
        fresh
      end
    end

    # Agency outcomes on recorded corrections stay recordable after switch-off
    # so a filed correction can still release its quarter hold.
    # Every outcome needs proof: the IRS (or MeF) reference plus the notice
    # date or a note on how staff verified it.
    # Proof fields must be strings; abandoned_unfiled needs an explicit true
    # confirmation (true or "true"), never a loosely cast value.
    def record_disposition!(correction:, lock_version:, disposition:, verified_applied_deltas: nil, reference: nil,
      note: nil, disposition_date: nil, unfiled_confirmation: false, &revalidate)
      reference_text = proof_text!(reference, 255, "reference")
      note_text = proof_text!(note, 2_000, "verification note")
      confirmed = unfiled_confirmation == true || unfiled_confirmation.to_s == "true"

      with_locked_correction(correction, lock_version, revalidate, require_switch: false) do |fresh|
        unless fresh.disposition_recordable?
          raise ValidationError, "Record an IRS disposition only for a filed Form 941-X that is still pending."
        end

        date = verify_disposition_proof!(disposition.to_s, reference_text, note_text, disposition_date)
        deltas = disposition_deltas!(fresh, disposition.to_s, verified_applied_deltas, note_text, confirmed)
        mef_attempt_metadata = if disposition.to_s == "abandoned_unfiled"
          verify_attempt_bound_mef_rejections!(fresh)
        else
          {}
        end

        fresh.irs_disposition = disposition.to_s
        fresh.verified_applied_deltas = deltas
        fresh.irs_disposition_recorded_at = Time.current
        fresh.irs_disposition_recorded_by = @actor
        fresh.irs_disposition_metadata = {
          "reference" => reference_text,
          "note" => note_text,
          "notice_date" => date&.iso8601,
          "unfiled_confirmation" => disposition.to_s == "abandoned_unfiled" ? true : nil
        }.merge(mef_attempt_metadata).compact
        fresh.save!
        audit!(fresh, "form_941x_corrections#record_disposition", irs_disposition: fresh.irs_disposition,
          verified_applied_deltas: deltas, reference: reference_text,
          attempt_ids: mef_attempt_metadata["attempt_ids"],
          mef_submission_ids: mef_attempt_metadata["mef_submission_ids"])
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

      reference = field == "external_original" ? normalize_external_reference!(external_original_reference, correction.tax_year) : nil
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
            raw_doc_id = client_document_id.to_s
            ClientDocument.find_by(id: raw_doc_id.to_i, company_id: fresh.company_id) if raw_doc_id.match?(/\A[1-9]\d{0,18}\z/)
          end
          raise NotFound, "Document not found" unless document

          document.with_lock do
            raise ValidationError, "Archived files cannot be used as Form 941-X proof." if document.archived?

            document.ensure_linkable!
            document.retain_as_evidence!
          end

          previous_id = fresh.public_send(column)
          fresh.public_send(:"#{column}=", document.id)
          if field == "external_original"
            if reference["original_form_variant"] == "941_ss" && fresh.includes_us_fit_withholding
              raise ValidationError, Calculator::FORM_941SS_FIT_MESSAGE
            end

            # One source at a time: external proof replaces an in-app link.
            fresh.external_original_reference = reference
            fresh.original_filing_record_id = nil
          end
          fresh.statute_extension_authority = statute_extension_authority.to_s.strip.first(1_000).presence if field == "statute_extension" && statute_extension_authority
          fresh.has_statute_consent_agreement = true if field == "statute_extension"
          invalidate_baseline_if_source_changed!(fresh)
          # A new original filing date or consent proof moves the statute clocks.
          result = self.class.calculator_for(fresh, today: current_today).call
          statute = self.class.statute_for(fresh, result, today: current_today)
          schedule_b = self.class.schedule_b_for(fresh, result: result, statute: statute)
          fresh.schedule_b_mode = schedule_b.mode
          apply_statute_and_cpa_review!(fresh, result, statute, schedule_b)
          fresh.inputs_fingerprint = fresh.compute_inputs_fingerprint
          reset_review!(fresh)
          fresh.save!
          document.start_scan_after_link!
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

    # Proof still being scanned, or that failed its scan, cannot back a
    # verified Column 2 or a correction marked ready to file.
    def ensure_proof_usable!(correction)
      [ correction.external_original_document, correction.statute_extension_document ].compact.each do |document|
        document.ensure_usable_for!(:download, staff_read: false)
      end
    end

    def current_today
      @explicit_today || PayrollBusinessClock.today
    end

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
      raise ValidationError, "Choose a tax year." unless tax_year&.between?(2000, current_today.year)
      raise ValidationError, "Choose a quarter from 1 to 4." unless quarter&.between?(1, 4)
      if tax_year == current_today.year && quarter > ((current_today.month - 1) / 3) + 1
        raise ValidationError, "A Form 941-X can only correct a quarter that has already ended or is in progress."
      end

      correction.tax_year = tax_year
      correction.quarter = quarter
    end

    def assign_attributes!(correction, attrs)
      previous_process_type = correction.process_type
      previous_linked_w2c_batch_id = correction.linked_w2c_batch_id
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
        value = resolve_linked_w2c_batch_id!(correction, value) if name == :linked_w2c_batch_id
        value = statute_date!(name, value) if STATUTE_DATE_LABELS.key?(name)
        value = statute_money!(name, value) if STATUTE_MONEY_LABELS.key?(name)
        value = interest_free_exclusion!(value) if name == :interest_free_exclusion_reason
        value = postmark_proof!(value) if name == :qualifying_postmark_proof
        if name.in?(%i[part2_certifications cawr_w2_certification])
          value = value.nil? ? {} : (value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value)
        elsif name == :amended_schedule_b
          value = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value
        end
        correction.public_send(:"#{name}=", value)
      end

      unless Form941xCorrection::PROCESS_TYPES.include?(correction.process_type)
        raise ValidationError, "Choose underreported, overreported Adjustment, or overreported Claim."
      end
      if previous_process_type.present? && previous_process_type != correction.process_type && !attrs.key?(:part2_certifications)
        correction.part2_certifications = {}
      end
      if previous_linked_w2c_batch_id.present? && correction.linked_w2c_batch_id.nil? && !attrs.key?(:cawr_w2_certification)
        cleaned_cawr = correction.cawr_w2_certification.to_h.dup
        cleaned_cawr.delete("w2_status") if cleaned_cawr["w2_status"] == "w2c_linked"
        cleaned_cawr.delete("reviewed_discrepancy_snapshot")
        correction.cawr_w2_certification = cleaned_cawr
      end
      correction.amendment_track = Form941xCorrection.track_for(correction.process_type)
      correction.overreporting_recovery_kind = nil if correction.process_type == "underreported"
      if correction.discovery_date.present? && correction.discovery_date > current_today
        raise ValidationError, "Discovery date cannot be in the future."
      end
      if correction.paired_with_claim? &&
          StatuteEngine.paired_claim_credit_reference?(correction.underpayment_payment_reference)
        raise ValidationError, StatuteEngine::PAIRED_CLAIM_CREDIT_PROHIBITED_NOTICE
      end
      validate_consent_dates!(correction)
    end

    # Non-enumerating 422 on nonexistent, cross-company, wrong-year, or non-SSA IDs.
    def resolve_linked_w2c_batch_id!(correction, raw)
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

      text = raw.to_s.strip
      unless text.match?(/\A[1-9]\d{0,18}\z/)
        raise ValidationError, "Choose an eligible non-void SSA W-2c correction batch for this company and tax year."
      end

      batch = W2cCorrectionBatch.find_by(id: text.to_i, company_id: correction.company_id)
      unless batch && batch.tax_year == correction.tax_year && batch.targets?("ssa")
        raise ValidationError, "Choose an eligible non-void SSA W-2c correction batch for this company and tax year."
      end
      if batch.status == "voided"
        raise ValidationError, "A voided W-2c correction batch cannot be linked to Form 941-X."
      end

      batch.id
    end

    def statute_date!(name, value)
      return nil if value.blank?

      date = StatuteEngine.parse_date(value)
      raise ValidationError, "#{STATUTE_DATE_LABELS.fetch(name)} must be a valid date." unless date
      if PAST_STATUTE_DATES.include?(name) && date > current_today
        raise ValidationError, "#{STATUTE_DATE_LABELS.fetch(name)} cannot be in the future (Guam time)."
      end

      date
    end

    def statute_money!(name, value)
      return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)

      amount = Calculator.money(value, strict: true)
      raise ArgumentError, "negative" if amount.negative?

      amount
    rescue ArgumentError, TypeError
      raise ValidationError, "#{STATUTE_MONEY_LABELS.fetch(name)} #{Calculator::MONEY_FORMAT_MESSAGE}, and cannot be negative."
    end

    def interest_free_exclusion!(value)
      value = value.to_s.strip.presence
      return nil unless value
      return value if StatuteEngine::INTEREST_FREE_EXCLUSIONS.key?(value)

      raise ValidationError, "Choose IRS notice and demand, IRS examination, knowing underreporting, or IRC section 7436 " \
        "worker classification as the interest-free exclusion."
    end

    # Stored with only the known keys; a blank proof clears the column.
    def postmark_proof!(value)
      return nil if value.blank?

      hash = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value
      raise ValidationError, "Section 7502 proof must be an object." unless hash.is_a?(Hash)

      proof = StatuteEngine.normalize_postmark_proof(hash)
      if proof["proof_type"] && !StatuteEngine::POSTMARK_PROOF_TYPES.include?(proof["proof_type"])
        raise ValidationError, "Choose USPS postmark, certified or registered mail, IRS-designated private delivery " \
          "service, or electronic submission timestamp as the section 7502 proof type."
      end
      if proof["postmark_date"]
        date = StatuteEngine.parse_date(proof["postmark_date"])
        raise ValidationError, "The postmark or submission date must be a valid date." unless date
        raise ValidationError, "The postmark or submission date cannot be in the future (Guam time)." if date > current_today

        proof["postmark_date"] = date.iso8601
      end
      %w[carrier_or_channel tracking_or_receipt_reference].each do |key|
        raise ValidationError, "#{key.humanize} is too long." if proof[key].to_s.length > 255
      end
      proof.presence
    end

    def validate_consent_dates!(correction)
      executed = correction.consent_executed_on
      assessment = correction.consent_assessment_expires_on
      refund = correction.consent_refund_expires_on
      if executed && assessment && executed > assessment
        raise ValidationError, "The consent must be executed on or before its agreed assessment expiration date."
      end
      return unless assessment && refund && refund < assessment

      raise ValidationError, "The consent's refund claim expiration cannot be earlier than its assessment expiration."
    end

    # A verified Column 2 stays frozen (so a later IRS settlement surfaces as
    # a stale baseline at review); adding a line the frozen baseline never
    # verified, or editing once the frozen baseline went stale, sends the
    # form back for verification and calculates against the live baseline.
    # Edit previews share this rule through resolve_lines.
    def resolve_lines(correction, raw_line_inputs, baseline: nil)
      inputs = normalize_line_inputs(raw_line_inputs, correction)
      frozen = baseline.nil?
      baseline ||= BaselineResolver.frozen(correction)
      if baseline && correction.baseline_verified_at.present? &&
          (!(inputs.keys - baseline.known_keys).empty? || (frozen && BaselineResolver.new(correction).stale?))
        correction.baseline_verified_at = nil
        correction.baseline_verified_by = nil
        baseline = nil
      end
      baseline ||= BaselineResolver.new(correction).call
      [ apply_baseline(inputs, baseline), baseline ]
    end

    def apply_calculation!(correction, raw_line_inputs, baseline: nil, cawr_explicitly_submitted: false,
      snapshot_explicitly_submitted: false)
      lines, baseline = resolve_lines(correction, raw_line_inputs, baseline: baseline)
      result = self.class.calculator_for(correction, line_inputs: lines, today: current_today).call
      raise ValidationError, result.errors.join(" ") unless result.valid?

      if Calculator.recovery_not_applicable?(correction.process_type, result.total_tax_correction)
        correction.overreporting_recovery_kind = nil
      end
      statute = self.class.statute_for(correction, result, today: current_today)
      include_statute = !self.class.statute_adjustment_bar_deferred_for_draft?(correction, statute)
      bars = self.class.adjustment_bar_errors(correction, result, statute: statute, include_statute: include_statute)
      raise ValidationError, bars.join(" ") if bars.any?

      schedule_b = self.class.schedule_b_for(correction, result: result, statute: statute)
      raise ValidationError, schedule_b.errors.join(" ") unless schedule_b.valid?

      certifications = self.class.certifications_for(correction, result: result, statute: statute, today: current_today)
      raise ValidationError, certifications.errors.join(" ") unless certifications.valid?

      cawr_payload = certifications.cawr_w2_certification
      if cawr_explicitly_submitted && !snapshot_explicitly_submitted &&
          certifications.cawr_comparison && !certifications.cawr_comparison[:aligned] &&
          cawr_payload["discrepancy_explanation"].present?
        cawr_payload = cawr_payload.merge(
          "reviewed_discrepancy_snapshot" => certifications.cawr_comparison[:discrepancy_snapshot]
        )
      end

      line_values = result.line_values
      if correction.baseline_verified_at.present?
        line_values["baseline"] = baseline.snapshot.merge("source" => correction.original_source_fingerprint)
      end
      correction.line_values = line_values
      correction.total_tax_correction = result.total_tax_correction
      correction.schedule_b_mode = schedule_b.mode
      correction.amended_schedule_b = schedule_b.persisted_payload
      correction.part2_certifications = certifications.part2_certifications
      correction.cawr_w2_certification = cawr_payload
      apply_statute_and_cpa_review!(correction, result, statute, schedule_b)
      correction.inputs_fingerprint = correction.compute_inputs_fingerprint
      result
    end

    def cawr_snapshot_explicitly_submitted?(attrs)
      return false unless attrs.key?(:cawr_w2_certification)

      raw = attrs[:cawr_w2_certification]
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      return false unless hash.is_a?(Hash)

      hash.key?("reviewed_discrepancy_snapshot") || hash.key?(:reviewed_discrepancy_snapshot)
    end

    # Column 2 comes from the shared quarter baseline for every line it
    # knows; staff enter (and then verify) only lines no earlier correction
    # verified against the filed return. A malformed staff-supplied Column 2
    # is kept so the calculator rejects it instead of the baseline hiding it.
    def apply_baseline(line_inputs, baseline)
      previously_reported = baseline.previously_reported
      line_inputs.to_h do |key, line|
        known = previously_reported[key]
        [ key, known && column2_replaceable?(line["previously_reported"]) ? line.merge("previously_reported" => known) : line ]
      end
    end

    def column2_replaceable?(value)
      return true if value.nil? || (value.is_a?(String) && value.strip.empty?)

      Calculator.money(value, strict: true)
      true
    rescue ArgumentError, TypeError
      false
    end

    def normalize_line_inputs(raw, correction)
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      lines = hash.stringify_keys.slice(*Calculator::LINE_KEYS).each_with_object({}) do |(key, line), acc|
        line_hash = line.respond_to?(:to_unsafe_h) ? line.to_unsafe_h : line
        raise ValidationError, "Line values must be objects." unless line_hash.is_a?(Hash)

        acc[key] = line_hash.stringify_keys.slice(*LINE_INPUT_KEYS)
      end
      Calculator.without_fit_placeholders(lines, correction.includes_us_fit_withholding)
    end

    def ensure_ready_inputs!(correction)
      raise StaleBaseline, STALE_BASELINE_MESSAGE if BaselineResolver.new(correction).stale?

      readiness = self.class.readiness(correction, today: current_today)
      raise ValidationError, readiness[:blockers].join(" ") if readiness[:blockers].any?

      readiness
    end

    def sync_statute_and_cpa_review!(correction, readiness)
      schedule_b = readiness.fetch(:schedule_b)
      correction.schedule_b_mode = schedule_b.mode
      apply_statute_and_cpa_review!(correction, readiness.fetch(:result), readiness.fetch(:statute), schedule_b)
      correction.inputs_fingerprint = correction.compute_inputs_fingerprint
    end

    # Statute dates are stored as of each save, Column 2 verification,
    # review, and ready-to-file check, and CPA review covers line math,
    # statute checks, and Schedule B mode routing.
    def apply_statute_and_cpa_review!(correction, result, statute, schedule_b = nil)
      correction.assign_attributes(statute.persisted_dates)
      reasons = self.class.cpa_review_reasons(result, statute, schedule_b)
      correction.manual_cpa_review_reasons = reasons
      correction.manual_cpa_review_required = reasons.any?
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

    def proof_text!(value, limit, label)
      return nil if value.nil?
      raise ValidationError, "The IRS outcome #{label} must be text." unless value.is_a?(String)

      value.gsub(/\A[[:space:]]+|[[:space:]]+\z/, "").first(limit).presence
    end

    def verify_disposition_proof!(disposition, reference, note, raw_date)
      raise ValidationError, "Choose a verified IRS disposition." unless Form941xCorrection::TERMINAL_IRS_DISPOSITIONS.include?(disposition)
      raise ValidationError, DISPOSITION_REFERENCE_MESSAGES.fetch(disposition, DEFAULT_DISPOSITION_REFERENCE_MESSAGE) unless reference
      raise ValidationError, "Enter the IRS notice date as a valid date." unless raw_date.nil? || raw_date.is_a?(String)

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
      unless raw.nil? || raw.is_a?(Hash) || raw.is_a?(ActionController::Parameters)
        raise ValidationError, "verified_applied_deltas must be an object."
      end
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      lines = correction.line_values.to_h
      deltas = hash.stringify_keys.each_with_object({}) do |(key, value), acc|
        raise ValidationError, "Unknown Form 941-X line #{key}." unless Calculator::LINE_KEYS.include?(key) && lines.key?(key)

        amount = begin
          Calculator.money(value, strict: true)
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

    def verify_attempt_bound_mef_rejections!(correction)
      attempts = SubmissionAttempts.for(correction)
      eligibility = SubmissionAttempts.abandoned_unfiled_eligibility(correction, attempts: attempts)
      raise ValidationError, eligibility.fetch(:reason) unless eligibility.fetch(:eligible)

      {
        "attempt_ids" => attempts.map(&:id),
        "mef_submission_ids" => attempts.map { |attempt| attempt.mef_rejection_metadata["mef_submission_id"] },
        "reject_codes" => attempts.flat_map { |attempt| Array(attempt.mef_rejection_metadata["reject_codes"]) }.uniq,
        "attempt_rejections" => attempts.map do |attempt|
          meta = attempt.mef_rejection_metadata
          {
            "attempt_id" => attempt.id,
            "sequence_number" => attempt.sequence_number,
            "mef_submission_id" => meta["mef_submission_id"],
            "rejected_at" => meta["rejected_at"],
            "reject_codes" => Array(meta["reject_codes"])
          }
        end
      }
    end

    def normalize_external_reference!(raw, tax_year)
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      reference = hash.stringify_keys.slice(*EXTERNAL_REFERENCE_KEYS).transform_values { |value| value.to_s.strip.presence }.compact
      filed_on = begin
        Date.iso8601(reference["original_filed_on"].to_s)
      rescue Date::Error
        nil
      end
      raise ValidationError, "Enter the date the original return was filed." unless filed_on
      raise ValidationError, "The original filing date cannot be in the future (Guam time)." if filed_on > current_today
      unless Form941xCorrection::ORIGINAL_FORM_VARIANTS.include?(reference["original_form_variant"])
        raise ValidationError, "Choose Form 941 or Form 941-SS for the original return."
      end
      raise ValidationError, FORM_941SS_DISCONTINUED_MESSAGE if reference["original_form_variant"] == "941_ss" && tax_year.to_i > Form941xCorrection::FORM_941SS_LAST_TAX_YEAR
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
      ClientDocument.create_for_link!(
        company: correction.company,
        uploaded_by: @actor,
        title: title.to_s.strip.presence&.first(255) || "#{correction.label} — #{label}",
        category: "filing_evidence",
        file_name: file.original_filename,
        file_key: upload.fetch(:key),
        content_type: upload.fetch(:content_type),
        file_size: file.size,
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
