# frozen_string_literal: true

module W2c
  # Staff-readable blockers for the reviewed and ready-to-file transitions.
  # Baseline rechecks (which need the resolver) run in BatchService.
  module Readiness
    module_function

    def review_blockers(batch, eligibility: nil, efw2c_items: nil)
      blockers = []
      blockers << "Add at least one employee correction." if batch.items.empty?
      blockers << "Describe the reason for these corrections." if batch.reason_summary.blank?
      blockers << "Verify the Previously Reported values." if batch.baseline_verified_at.nil?
      batch.target_agencies.each { |agency| blockers.concat(original_blockers(batch, agency)) }
      if batch.targets?("ssa") && batch.items.any?
        resolved = eligibility || W2c::ChannelEligibility.evaluate(batch)
        # During review, surface channel/Guam-only blockers but allow batches
        # requiring manual SSA review to reach "reviewed" so a client admin can
        # record manual review sign-off before mark_ready.
        channel_blockers = resolved.blockers.reject { |msg| msg.start_with?("Manual SSA/CPA review sign-off") }
        blockers.concat(channel_blockers)
        blockers.concat(efw2c_items.nil? ? efw2c_item_problems(batch, eligibility: resolved) : efw2c_items)
      end
      blockers.uniq
    end

    def ready_blockers(batch, eligibility: nil, efw2c_all: nil)
      resolved = batch.targets?("ssa") ? (eligibility || W2c::ChannelEligibility.evaluate(batch)) : nil
      all_efw2c = efw2c_all.nil? ? efw2c_problems(batch, eligibility: resolved) : efw2c_all
      blockers = review_blockers(batch, eligibility: resolved, efw2c_items: [])
      blockers.concat(drt_original_blockers(batch)) if batch.targets?("drt")
      if batch.targets?("ssa")
        blockers.concat(ssa_complete_blockers(batch))
        blockers.concat(resolved.blockers)
        blockers.concat(all_efw2c)
      end
      blockers.uniq
    end

    def efw2c_applicable?(batch, eligibility: nil)
      return false unless batch.targets?("ssa") && batch.items.any?
      return false if batch.company.practice_copy?
      return false if batch.company.demo? && !LocalDeployment.local?

      resolved = eligibility || W2c::ChannelEligibility.evaluate(batch)
      resolved.effective_channel == "efw2c_upload"
    end

    def efw2c_item_problems(batch, eligibility: nil)
      return [] unless efw2c_applicable?(batch, eligibility: eligibility)

      Efw2cW2GuGenerator.new(batch: batch, submitter: nil).item_problems
    end

    def efw2c_problems(batch, eligibility: nil)
      return [] unless efw2c_applicable?(batch, eligibility: eligibility)

      submitter = FilingSubmitter.find_by(organization_id: batch.company.organization_id)
      Efw2cW2GuGenerator.new(batch: batch, submitter: submitter).problems
    end

    # The linked in-app Guam DRT original must still be the agency's active,
    # agency-resolved original.
    def drt_original_blockers(batch)
      original = batch.drt_original_filing_record
      return [] unless original

      label = W2cCorrectionBatch::AGENCY_LABELS.fetch("drt")
      if original.status.in?(W2cCorrectionBatch::SSA_COMPLETE_BLOCKED_STATUSES)
        return [ "#{label}: the linked original is #{original.status.humanize.downcase}. Link the accepted original before filing a W-2c." ]
      end
      return [ "#{label}: the linked original was replaced. Link the current original and verify again." ] unless current_original?(original, agency: "drt")

      []
    end

    # The original the batch links for an agency must be that agency's
    # active original for its company and tax year: not superseded, not
    # rejected, and not displaced by a newer active original. Before 2026 a
    # "legacy" original stands in only while the agency has no active
    # agency-specific original, matching PayrollFilingRecord's chain
    # precedence.
    def current_original?(original, agency:)
      return false if original.superseded_at.present? || original.status == "rejected"

      scope = PayrollFilingRecord.active_originals
        .where(company_id: original.company_id, filing_type: original.filing_type, tax_year: original.tax_year)
      active = scope.where(agency: agency).order(:sequence_number, :id).last
      if active.nil? && original.agency == "legacy" && original.tax_year.to_i < YearEnd::Checklist::FIRST_TAX_YEAR
        active = scope.where(agency: "legacy").order(:sequence_number, :id).last
      end
      active&.id == original.id
    end

    def original_blockers(batch, agency)
      label = W2cCorrectionBatch::AGENCY_LABELS.fetch(agency)
      return [] if batch.original_filing_record_for(agency)

      reference = batch.external_reference_for(agency)
      return [ "#{label}: link the in-app original W-2GU / W-3SS filing or enter the external original." ] if reference.blank?

      blockers = []
      filed_on = Date.iso8601(reference["original_filed_on"].to_s) rescue nil
      blockers << "#{label}: enter the original filed date." if filed_on.nil?
      blockers << "#{label}: the original filed date cannot be in the future." if filed_on && filed_on > PayrollBusinessClock.today
      blockers << "#{label}: enter the original confirmation number." if reference["confirmation_number"].blank?
      blockers << "#{label}: enter who filed the original (provider)." if reference["provider_label"].blank?
      unless reference["original_medium"].in?(W2cCorrectionBatch::EXTERNAL_ORIGINAL_MEDIUMS)
        blockers << "#{label}: choose whether the original was filed electronically or on paper."
      end
      if agency == "ssa" && ![ true, false ].include?(reference["efile_required_for_original"])
        blockers << "#{label}: record whether e-filing was required for the original."
      end
      blockers
    end

    def ssa_complete_blockers(batch)
      original = batch.ssa_original_filing_record
      if original && original.status.in?(W2cCorrectionBatch::SSA_COMPLETE_BLOCKED_STATUSES)
        return [ "SSA original is #{original.status.humanize.downcase}; a rejected or still-submitted original cannot be SSA Complete." ]
      end
      if original && !current_original?(original, agency: "ssa")
        return [ "The SSA original was replaced after it was linked. Link the current original and confirm SSA Complete again." ]
      end
      return [ "Confirm the SSA original shows SSA Complete in BSO." ] unless batch.ssa_original_complete_verified?

      metadata = batch.ssa_original_complete_metadata || {}
      bound = if original
        metadata["original_filing_record_id"].to_i == original.id
      else
        metadata["external_reference_fingerprint"].present? && metadata["external_reference_fingerprint"] == batch.ssa_external_reference_fingerprint
      end
      return [ "SSA Complete was confirmed for a different SSA original. Confirm SSA Complete again for the linked original." ] unless bound

      verified_on = Date.iso8601(metadata["verified_on"].to_s) rescue nil
      blockers = []
      blockers << "Record the date SSA Complete was verified." if verified_on.nil? || verified_on > PayrollBusinessClock.today
      blockers << "Record the BSO reference or note for SSA Complete." if metadata["reference_or_note"].blank?
      blockers
    end
  end
end
