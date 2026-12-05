# frozen_string_literal: true

module W2c
  # Staff-readable blockers for the reviewed and ready-to-file transitions.
  # Baseline rechecks (which need the resolver) run in BatchService.
  module Readiness
    module_function

    def review_blockers(batch)
      blockers = []
      blockers << "Add at least one employee correction." if batch.items.empty?
      blockers << "Describe the reason for these corrections." if batch.reason_summary.blank?
      blockers << "Verify the Previously Reported values." if batch.baseline_verified_at.nil?
      batch.target_agencies.each { |agency| blockers.concat(original_blockers(batch, agency)) }
      blockers
    end

    def ready_blockers(batch)
      blockers = review_blockers(batch)
      blockers.concat(ssa_complete_blockers(batch)) if batch.targets?("ssa")
      blockers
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
      return [ "Confirm the SSA original shows SSA Complete in BSO." ] unless batch.ssa_original_complete_verified?

      metadata = batch.ssa_original_complete_metadata || {}
      verified_on = Date.iso8601(metadata["verified_on"].to_s) rescue nil
      blockers = []
      blockers << "Record the date SSA Complete was verified." if verified_on.nil? || verified_on > PayrollBusinessClock.today
      blockers << "Record the BSO reference or note for SSA Complete." if metadata["reference_or_note"].blank?
      blockers
    end
  end
end
