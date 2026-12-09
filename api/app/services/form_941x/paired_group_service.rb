# frozen_string_literal: true

module Form941x
  # Creates and splits paired mixed-error Form 941-X correction groups
  # (Adjustment `underreported` on track `adjustment` + Claim `overreported_claim`
  # on track `claim`) atomically under the canonical Company lock order and
  # database quarter-hold trigger.
  class PairedGroupService < CorrectionService
    SHARED_GROUP_ATTRIBUTES = %i[
      includes_us_fit_withholding irc_3509_applicable original_filing_record_id
      discovery_date expected_filing_date qualifying_postmark_proof
      has_statute_consent_agreement consent_executed_on consent_assessment_expires_on
      consent_refund_expires_on statute_extension_authority statute_extension_recoverable_cap
      amended_schedule_b cawr_w2_certification linked_w2c_batch_id part4_explanation
    ].freeze

    ADJUSTMENT_ONLY_ATTRIBUTES = %i[
      underpayment_paid_on underpayment_payment_reference interest_free_exclusion_reason
    ].freeze

    CLAIM_ONLY_ATTRIBUTES = %i[
      overreporting_recovery_kind unpaid_assessment_reference
      prior_claim_for_same_overpayment prior_claim_reference
      overpayment_category_key distinct_overpayment_note
      irs_adjustment_impermissible_notice irs_impermissible_notice_reference
      overpayment_paid_on lookback_eligible_payment_total part2_certifications
    ].freeze

    CARRYOVER_PROOF_ATTRIBUTES = %i[
      original_filing_record_id external_original_reference external_original_document_id
      statute_extension_document_id statute_extension_authority statute_extension_recoverable_cap
      has_statute_consent_agreement consent_executed_on consent_assessment_expires_on
      consent_refund_expires_on
    ].freeze

    def create_paired_group!(company:, attributes:, &revalidate)
      attrs = attributes.to_h.symbolize_keys
      ensure_company_eligible!(company)

      translate_hold_errors do
        with_write_locks(company) do |locked_company|
          revalidate&.call(locked_company)

          probe = Form941xCorrection.new(company: locked_company)
          assign_identity!(probe, attrs)
          raw_orig = attrs[:original_filing_record_id].to_s.strip
          probe.original_filing_record_id = raw_orig.to_i if raw_orig.match?(/\A[1-9]\d{0,18}\z/)

          external_ref, external_doc = resolve_optional_external_origin!(locked_company, probe.tax_year, attrs)
          external_doc_id = external_doc&.id
          adj_attrs, claim_attrs = build_sibling_attribute_sets!(
            base_attrs: attrs,
            probe: probe,
            external_ref: external_ref,
            external_doc_id: external_doc_id
          )

          group_id = SecureRandom.uuid
          base_seq = Form941xCorrection.where(
            company_id: locked_company.id,
            tax_year: probe.tax_year,
            quarter: probe.quarter
          ).maximum(:sequence_number).to_i

          adjustment = build_sibling(
            company: locked_company,
            tax_year: probe.tax_year,
            quarter: probe.quarter,
            sequence_number: base_seq + 1,
            correction_group_id: group_id,
            process_type: "underreported",
            amendment_track: "adjustment",
            attrs: adj_attrs,
            external_ref: external_ref,
            external_doc_id: external_doc_id,
            paired_with_claim: true
          )
          apply_sibling_calculation!(adjustment, adj_attrs)
          adjustment.save!

          claim = build_sibling(
            company: locked_company,
            tax_year: probe.tax_year,
            quarter: probe.quarter,
            sequence_number: base_seq + 2,
            correction_group_id: group_id,
            process_type: "overreported_claim",
            amendment_track: "claim",
            paired_941x_correction_id: adjustment.id,
            attrs: claim_attrs,
            external_ref: external_ref,
            external_doc_id: external_doc_id
          )
          apply_sibling_calculation!(claim, claim_attrs)
          claim.save!

          adjustment.update!(paired_941x_correction_id: claim.id)
          retain_external_document!(external_doc) if external_doc

          audit_paired_action!(
            action: "form_941x_corrections#create_paired_group",
            group_id: group_id,
            adjustment: adjustment,
            claim: claim
          )

          { correction_group_id: group_id, adjustment: adjustment, claim: claim }
        end
      end
    end

    def split_into_paired_group!(correction:, lock_version:, attributes: {}, &revalidate)
      attrs = attributes.to_h.symbolize_keys

      translate_hold_errors do
        with_locked_correction(correction, lock_version, revalidate) do |fresh|
          unless fresh.status == "draft" && !fresh.submitted_to_irs? && fresh.pending_irs_disposition?
            raise ValidationError, "Only a never-submitted draft Form 941-X can be split into a paired Adjustment + Claim group."
          end
          if fresh.paired_941x_correction_id.present? || fresh.correction_group_id.present?
            raise ValidationError, "This Form 941-X is already part of a paired correction group."
          end

          raw_adj_attrs = extract_sub_hash!(attrs[:adjustment_attributes], "adjustment_attributes")
          raw_claim_attrs = extract_sub_hash!(attrs[:claim_attributes], "claim_attributes")
          fresh_role = determine_existing_draft_role(fresh, attrs, raw_claim_attrs)

          existing_shared = carryover_attributes_for(fresh)
          merged_base = existing_shared.merge(attrs.except(:lock_version, :adjustment_attributes, :claim_attributes))

          # Supply the existing draft's lines as default for its own side if the
          # caller only passed the partner's lines (or pass mixed line_values).
          if attrs[:line_values].blank?
            existing_lines = existing_line_inputs(fresh)
            if fresh_role == :adjustment && raw_adj_attrs[:line_values].blank?
              raw_adj_attrs = raw_adj_attrs.merge(line_values: existing_lines)
            elsif fresh_role == :claim && raw_claim_attrs[:line_values].blank?
              raw_claim_attrs = raw_claim_attrs.merge(line_values: existing_lines)
            end
          end

          adj_attrs, claim_attrs = build_sibling_attribute_sets!(
            base_attrs: merged_base.merge(adjustment_attributes: raw_adj_attrs, claim_attributes: raw_claim_attrs),
            probe: fresh,
            external_ref: fresh.external_original_reference,
            external_doc_id: fresh.external_original_document_id
          )

          group_id = SecureRandom.uuid
          partner_seq = next_sequence_number(fresh)

          if fresh_role == :adjustment
            update_existing_as_sibling!(
              fresh,
              group_id: group_id,
              process_type: "underreported",
              attrs: adj_attrs,
              paired_with_claim: true
            )
            partner = create_partner_from_draft!(
              fresh: fresh,
              group_id: group_id,
              sequence_number: partner_seq,
              process_type: "overreported_claim",
              amendment_track: "claim",
              attrs: claim_attrs,
              paired_with_claim: false
            )
            fresh.update!(paired_941x_correction_id: partner.id)
            adjustment = fresh
            claim = partner
          else
            update_existing_as_sibling!(
              fresh,
              group_id: group_id,
              process_type: "overreported_claim",
              attrs: claim_attrs,
              paired_with_claim: false
            )
            partner = create_partner_from_draft!(
              fresh: fresh,
              group_id: group_id,
              sequence_number: partner_seq,
              process_type: "underreported",
              amendment_track: "adjustment",
              attrs: adj_attrs,
              paired_with_claim: true
            )
            fresh.update!(paired_941x_correction_id: partner.id)
            adjustment = partner
            claim = fresh
          end

          audit_paired_action!(
            action: "form_941x_corrections#split_into_paired_group",
            group_id: group_id,
            adjustment: adjustment,
            claim: claim,
            extra: { source_correction_id: fresh.id }
          )

          { correction_group_id: group_id, adjustment: adjustment, claim: claim }
        end
      end
    end

    private

    def determine_existing_draft_role(fresh, attrs, raw_claim_attrs)
      return :claim if fresh.process_type == "overreported_claim"
      if fresh.process_type == "overreported_adjustment" && attrs[:line_values].blank? && raw_claim_attrs[:line_values].blank?
        return :claim
      end

      :adjustment
    end

    def extract_sub_hash!(raw, label)
      return {} if raw.nil? || raw == ""
      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      raise ValidationError, "#{label} must be an object." unless hash.is_a?(Hash)

      hash.symbolize_keys
    end

    def resolve_optional_external_origin!(locked_company, tax_year, attrs)
      raw_ref = attrs[:external_original_reference]
      raw_doc_id = attrs[:external_original_document_id]

      if attrs[:original_filing_record_id].present? && (raw_ref.present? || raw_doc_id.present?)
        raise ValidationError, "Choose either an in-app accepted Form 941 original or an external original return, not both."
      end

      ref = raw_ref.present? ? normalize_external_reference!(raw_ref, tax_year) : nil
      doc = nil
      if raw_doc_id.present?
        text = raw_doc_id.to_s.strip
        doc = ClientDocument.find_by(id: text.to_i, company_id: locked_company.id) if text.match?(/\A[1-9]\d{0,18}\z/)
        raise NotFound, "Document not found" unless doc
        raise ValidationError, "External original reference is required when attaching an external original document." if ref.blank?
        raise ValidationError, "Archived files cannot be used as Form 941-X proof." if doc.archived?

        doc.ensure_usable_for!(:download, staff_read: false)
      end

      [ ref, doc ]
    end

    # Locked AFTER Form941xCorrection writes to preserve canonical lock order
    # (Organization -> Company -> CompanyModuleSwitch -> Form941xCorrection -> ClientDocument).
    def retain_external_document!(doc)
      doc.with_lock do
        raise ValidationError, "Archived files cannot be used as Form 941-X proof." if doc.archived?

        doc.ensure_usable_for!(:download, staff_read: false)
        doc.retain_as_evidence!
      end
    end

    def build_sibling_attribute_sets!(base_attrs:, probe:, external_ref:, external_doc_id:)
      raw_adj = extract_sub_hash!(base_attrs[:adjustment_attributes], "adjustment_attributes")
      raw_claim = extract_sub_hash!(base_attrs[:claim_attributes], "claim_attributes")

      if raw_adj[:process_type].present? && raw_adj[:process_type].to_s != "underreported"
        raise ValidationError, "The Adjustment sibling in a paired group must use process_type 'underreported'."
      end
      if raw_claim[:process_type].present? && raw_claim[:process_type].to_s != "overreported_claim"
        raise ValidationError, "The Claim sibling in a paired group must use process_type 'overreported_claim'."
      end

      shared = base_attrs.slice(*SHARED_GROUP_ATTRIBUTES)
      adj_defaults = base_attrs.slice(*ADJUSTMENT_ONLY_ATTRIBUTES)
      claim_defaults = base_attrs.slice(*CLAIM_ONLY_ATTRIBUTES)

      adj_attrs = shared.merge(adj_defaults).merge(raw_adj.except(:line_values)).merge(process_type: "underreported")
      claim_attrs = shared.merge(claim_defaults).merge(raw_claim.except(:line_values)).merge(process_type: "overreported_claim")

      split_adj_lines, split_claim_lines = partition_combined_lines!(
        raw_lines: base_attrs[:line_values],
        probe: probe,
        includes_us_fit_withholding: ActiveModel::Type::Boolean.new.cast(base_attrs[:includes_us_fit_withholding]) == true,
        external_ref: external_ref,
        external_doc_id: external_doc_id
      )

      explicit_adj_lines = raw_adj.key?(:line_values) ? normalize_raw_line_hash!(raw_adj[:line_values]) : {}
      explicit_claim_lines = raw_claim.key?(:line_values) ? normalize_raw_line_hash!(raw_claim[:line_values]) : {}

      adj_lines = split_adj_lines.merge(explicit_adj_lines)
      claim_lines = split_claim_lines.merge(explicit_claim_lines)

      if adj_lines.empty?
        raise ValidationError, "A paired Form 941-X group requires at least one underreported (positive) line for the Adjustment sibling."
      end
      if claim_lines.empty?
        raise ValidationError, "A paired Form 941-X group requires at least one overreported (negative) line for the Claim sibling."
      end

      [ adj_attrs.merge(line_values: adj_lines), claim_attrs.merge(line_values: claim_lines) ]
    end

    def partition_combined_lines!(raw_lines:, probe:, includes_us_fit_withholding:, external_ref:, external_doc_id:)
      return [ {}, {} ] if raw_lines.nil? || (raw_lines.respond_to?(:empty?) && raw_lines.empty?)

      normalized = normalize_raw_line_hash!(raw_lines)
      filtered = Calculator.without_fit_placeholders(normalized, includes_us_fit_withholding)

      baseline_probe = Form941xCorrection.new(
        company: probe.company,
        tax_year: probe.tax_year,
        quarter: probe.quarter,
        original_filing_record_id: probe.original_filing_record_id,
        external_original_reference: external_ref,
        external_original_document_id: external_doc_id
      )
      baseline = BaselineResolver.new(baseline_probe).call
      resolved = apply_baseline(filtered, baseline)

      adj_lines = {}
      claim_lines = {}

      resolved.each do |key, line_hash|
        definition = Calculator::LINE_DEFINITIONS.fetch(key)
        if line_hash["corrected"].nil? || line_hash["corrected"].to_s.strip.empty?
          raise ValidationError, "Line #{definition[:number]}: enter Column 1 (Corrected). Enter 0.00 if the corrected amount is zero."
        end
        if line_hash["previously_reported"].nil? || line_hash["previously_reported"].to_s.strip.empty?
          raise ValidationError, "Line #{definition[:number]}: enter Column 2 (Previously reported) from the filed return. " \
            "Enter 0.00 if the filed return left this line blank."
        end

        corrected = parse_split_money!(line_hash["corrected"], definition[:number], "Column 1")
        previously_reported = parse_split_money!(line_hash["previously_reported"], definition[:number], "Column 2")
        if corrected.negative? || previously_reported.negative?
          raise ValidationError, "Line #{definition[:number]}: amounts cannot be negative."
        end

        diff = corrected - previously_reported
        if diff.positive?
          adj_lines[key] = line_hash
        elsif diff.negative?
          claim_lines[key] = line_hash
        end
      end

      [ adj_lines, claim_lines ]
    end

    def parse_split_money!(raw, line_number, column_label)
      Calculator.money(raw, strict: true)
    rescue ArgumentError, TypeError
      raise ValidationError, "Line #{line_number}: #{column_label} #{Calculator::MONEY_FORMAT_MESSAGE}."
    end

    def normalize_raw_line_hash!(raw)
      return {} if raw.nil?

      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      raise ValidationError, "Line values must be objects." unless hash.is_a?(Hash)

      hash.stringify_keys.slice(*Calculator::LINE_KEYS).each_with_object({}) do |(key, line), acc|
        line_hash = line.respond_to?(:to_unsafe_h) ? line.to_unsafe_h : line
        raise ValidationError, "Line values must be objects." unless line_hash.is_a?(Hash)

        acc[key] = line_hash.stringify_keys.slice(*LINE_INPUT_KEYS)
      end
    end

    def build_sibling(company:, tax_year:, quarter:, sequence_number:, correction_group_id:, process_type:, amendment_track:,
      attrs:, external_ref:, external_doc_id:, paired_941x_correction_id: nil, paired_with_claim: false)
      sibling = Form941xCorrection.new(
        company: company,
        prepared_by: @actor,
        status: "draft",
        irs_disposition: "pending",
        tax_year: tax_year,
        quarter: quarter,
        sequence_number: sequence_number,
        correction_group_id: correction_group_id,
        paired_941x_correction_id: paired_941x_correction_id,
        process_type: process_type,
        amendment_track: amendment_track
      )
      sibling.paired_with_claim_override = paired_with_claim
      if external_ref.present? && attrs[:original_filing_record_id].blank?
        sibling.external_original_reference = external_ref
        sibling.external_original_document_id = external_doc_id
      end
      assign_attributes!(sibling, attrs)
      sibling
    end

    def apply_sibling_calculation!(sibling, attrs)
      apply_calculation!(
        sibling,
        attrs[:line_values],
        cawr_explicitly_submitted: attrs.key?(:cawr_w2_certification),
        snapshot_explicitly_submitted: cawr_snapshot_explicitly_submitted?(attrs)
      )
    end

    def carryover_attributes_for(fresh)
      SHARED_GROUP_ATTRIBUTES.each_with_object({}) do |key, acc|
        value = fresh.public_send(key)
        acc[key] = value unless value.nil?
      end
    end

    def existing_line_inputs(fresh)
      fresh.line_values.to_h.slice(*Calculator::LINE_KEYS).transform_values do |line|
        line.to_h.slice(*LINE_INPUT_KEYS)
      end
    end

    def update_existing_as_sibling!(fresh, group_id:, process_type:, attrs:, paired_with_claim:)
      fresh.correction_group_id = group_id
      fresh.paired_with_claim_override = paired_with_claim
      assign_attributes!(fresh, attrs.merge(process_type: process_type))
      unlinked_document_id = switch_to_in_app_original!(fresh)
      fresh.baseline_verified_at = nil
      fresh.baseline_verified_by = nil
      fresh.line_values = fresh.line_values.to_h.except("baseline")
      apply_sibling_calculation!(fresh, attrs)
      reset_review!(fresh)
      fresh.save!
      audit_evidence_link!(fresh, "external_original", unlinked_document_id, nil) if unlinked_document_id
    end

    def create_partner_from_draft!(fresh:, group_id:, sequence_number:, process_type:, amendment_track:, attrs:, paired_with_claim:)
      partner = Form941xCorrection.new(
        company: fresh.company,
        prepared_by: @actor,
        status: "draft",
        irs_disposition: "pending",
        tax_year: fresh.tax_year,
        quarter: fresh.quarter,
        sequence_number: sequence_number,
        correction_group_id: group_id,
        paired_941x_correction_id: fresh.id,
        process_type: process_type,
        amendment_track: amendment_track
      )
      CARRYOVER_PROOF_ATTRIBUTES.each do |attr|
        partner.public_send(:"#{attr}=", fresh.public_send(attr))
      end
      partner.paired_with_claim_override = paired_with_claim
      assign_attributes!(partner, attrs)
      switch_to_in_app_original!(partner)
      apply_sibling_calculation!(partner, attrs)
      ensure_carried_proof_usable!(partner)
      partner.save!
      partner
    end

    # The partner row is a new link to the draft's proof, so the proof must be
    # usable now, as when it is picked by id. Its evidence trigger would refuse
    # a file still held by its scan.
    def ensure_carried_proof_usable!(partner)
      ids = [ partner.external_original_document_id, partner.statute_extension_document_id ].compact
      ClientDocument.where(company_id: partner.company_id, id: ids).order(:id).each do |document|
        document.ensure_usable_for!(:download, staff_read: false)
      end
    end

    def audit_paired_action!(action:, group_id:, adjustment:, claim:, extra: {})
      audit!(
        adjustment,
        action,
        extra.merge(
          correction_group_id: group_id,
          paired_941x_correction_id: claim.id,
          adjustment_id: adjustment.id,
          claim_id: claim.id,
          process_type: adjustment.process_type,
          total_tax_correction: Calculator.format_money(adjustment.total_tax_correction)
        )
      )
      audit!(
        claim,
        action,
        extra.merge(
          correction_group_id: group_id,
          paired_941x_correction_id: adjustment.id,
          adjustment_id: adjustment.id,
          claim_id: claim.id,
          process_type: claim.process_type,
          total_tax_correction: Calculator.format_money(claim.total_tax_correction)
        )
      )
    end
  end
end
