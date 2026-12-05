# frozen_string_literal: true

module W2c
  # Verified cumulative "Previously Reported" baseline per agency.
  #
  # For each agency independently, the baseline starts from the verified
  # Previously Reported values on the earliest accepted W-2c batch for that
  # agency, then overlays only the fields each accepted batch changed (in
  # sequence order), then applies recorded outside / agency-examination
  # adjustments in the order they were recorded. A batch counts as accepted
  # only when it is filed and the agency accepted its amendment filing record.
  #
  # Live payroll is never read here: Previously Reported comes from verified
  # agency history, not from W2GuAggregator.
  class CumulativeBaselineResolver
    Result = Struct.new(:agency, :ssn_digits, :values, :source_batch_ids, :adjustment_count, keyword_init: true) do
      def ssn_masked
        W2c::Ssn.mask(ssn_digits)
      end
    end

    # Fields each agency's recheck compares. Guam Boxes 1-2 report Guam
    # territorial income tax, which Guam DRT administers.
    AGENCY_FIELDS = {
      "ssa" => W2c::Fields::SHARED_FIELDS,
      "drt" => W2c::Fields::CANONICAL_FIELDS
    }.freeze

    attr_reader :company_id, :tax_year, :excluding_batch_id

    def initialize(company_id:, tax_year:, excluding_batch_id: nil)
      @company_id = company_id
      @tax_year = tax_year.to_i
      @excluding_batch_id = excluding_batch_id
    end

    def resolve(agency:, employee_id:)
      @cache ||= {}
      key = [ agency, employee_id.to_i ]
      return @cache[key] if @cache.key?(key)

      @cache[key] = build(agency.to_s, employee_id.to_i)
    end

    # Fields where the item's frozen Previously Reported differs from the
    # agency's cumulative baseline. Empty when no accepted history exists
    # (first correction) or when everything matches.
    def mismatches(item:, agency:)
      result = resolve(agency: agency, employee_id: item.employee_id)
      return [] unless result

      fields = W2c::Fields.differing_fields(item.canonical_before, result.values, fields: AGENCY_FIELDS.fetch(agency))
      fields.unshift("ssn") if result.ssn_digits != item.before_ssn_digits
      fields
    end

    # Shared federal / identity fields (everything except Guam Boxes 1-2,
    # including SSN) where SSA and Guam DRT baselines disagree for the item.
    # An agency with no accepted W-2c history uses the batch's staff-verified
    # Previously Reported values.
    def divergent_shared_fields(item:)
      ssa = resolve(agency: "ssa", employee_id: item.employee_id)
      drt = resolve(agency: "drt", employee_id: item.employee_id)
      ssa_values = ssa&.values || item.canonical_before
      drt_values = drt&.values || item.canonical_before
      ssa_ssn = ssa ? ssa.ssn_digits : item.before_ssn_digits
      drt_ssn = drt ? drt.ssn_digits : item.before_ssn_digits

      fields = W2c::Fields.differing_fields(ssa_values, drt_values, fields: W2c::Fields::SHARED_FIELDS)
      fields.unshift("ssn") if ssa_ssn != drt_ssn
      fields
    end

    private

    def build(agency, employee_id)
      ssn = nil
      values = nil
      source_ids = []

      accepted_batches(agency).each do |batch|
        item = batch.items.detect { |candidate| candidate.employee_id == employee_id }
        next unless item

        before = item.canonical_before
        after = item.canonical_after
        if values.nil?
          values = before.deep_dup
          ssn = item.before_ssn_digits
        end
        W2c::Fields.changed_fields(before, after).each { |field| values[field] = after[field].deep_dup }
        ssn = item.effective_after_ssn_digits if item.ssn_changed?
        source_ids << batch.id
      end
      return nil if values.nil?

      adjustments = adjustments_for(agency, employee_id)
      adjustments.each do |adjustment|
        values = W2c::Fields.normalize(values.merge(adjustment.fetch("values")))
      end

      Result.new(agency: agency, ssn_digits: ssn, values: values, source_batch_ids: source_ids, adjustment_count: adjustments.size)
    end

    def accepted_batches(agency)
      @accepted_batches ||= {}
      @accepted_batches[agency] ||= begin
        scope = W2cCorrectionBatch.where(company_id: company_id, tax_year: tax_year, status: "filed")
          .for_agency(agency)
          .includes(:ssa_filing_record, :drt_filing_record, :items)
          .order(:sequence_number, :id)
        scope = scope.where.not(id: excluding_batch_id) if excluding_batch_id
        scope.select { |batch| batch.accepted_by?(agency) }
      end
    end

    def adjustments_for(agency, employee_id)
      @adjustments ||= W2cCorrectionBatch.where(company_id: company_id, tax_year: tax_year).not_voided
        .order(:sequence_number, :id).flat_map { |batch| Array(batch.baseline_adjustments) }
        .select { |entry| entry.is_a?(Hash) && entry["verified_on"].present? && entry["proof_reference"].present? }
        .sort_by { |entry| entry["recorded_at"].to_s }

      @adjustments.select { |entry| entry["agency"] == agency && entry["employee_id"].to_i == employee_id }
    end
  end
end
