# frozen_string_literal: true

module W2c
  # Verified cumulative "Previously Reported" baseline per agency.
  #
  # For each agency independently, every verified change is replayed in
  # agency-effective order: accepted W-2c batches (by the agency's resolved
  # time on the amendment filing record) and recorded outside /
  # agency-examination adjustments (by their effective date, then when they
  # were recorded). The replay starts from the verified Previously Reported
  # values on the earliest accepted W-2c batch. With no accepted W-2c yet,
  # verified adjustments still apply on top of the item's own Previously
  # Reported values, so an unadjusted entry is caught. Changes merge at leaf
  # level: untouched Box 12 codes and Box 13 checkboxes are kept.
  #
  # A batch counts as accepted only when it is filed and the agency accepted
  # its amendment filing record, including an accepted amendment later marked
  # needs_correction (the agency still applied those amounts).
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

    # Full cumulative baseline from accepted W-2c history, or nil when the
    # agency has no accepted W-2c for the employee yet.
    def resolve(agency:, employee_id:)
      timeline = timeline(agency.to_s, employee_id.to_i)
      return nil unless timeline[:base_values]

      replay(timeline, timeline[:base_values], timeline[:base_ssn])
    end

    # The baseline one item is checked against: accepted history when it
    # exists, otherwise the item's own Previously Reported values with any
    # verified adjustments applied. Nil when the agency has no verified
    # change for the employee at all.
    def effective_for(item:, agency:)
      timeline = timeline(agency.to_s, item.employee_id.to_i)
      return nil if timeline[:steps].empty?
      return replay(timeline, timeline[:base_values], timeline[:base_ssn]) if timeline[:base_values]

      replay(timeline, item.canonical_before, item.before_ssn_digits)
    end

    # Fields where the item's frozen Previously Reported differs from the
    # agency's effective baseline. Empty when no verified history exists
    # (first correction) or when everything matches.
    def mismatches(item:, agency:)
      result = effective_for(item: item, agency: agency)
      return [] unless result

      fields = W2c::Fields.differing_fields(item.canonical_before, result.values, fields: AGENCY_FIELDS.fetch(agency))
      fields.unshift("ssn") if result.ssn_digits != item.before_ssn_digits
      fields
    end

    # Shared federal / identity fields (everything except Guam Boxes 1-2,
    # including SSN) where SSA and Guam DRT baselines have diverged for the
    # item. Each agency is checked on its own history, never against the
    # other's: a shared field changed by only one agency has diverged,
    # because the other agency still holds the original value. Fields both
    # agencies changed diverge when their effective values differ, and when
    # both agencies have accepted W-2c history every shared field is compared.
    def divergent_shared_fields(item:)
      ssa_touched = shared_touches("ssa", item.employee_id)
      drt_touched = shared_touches("drt", item.employee_id)
      fields = (ssa_touched ^ drt_touched).to_a
      ssa = effective_for(item: item, agency: "ssa")
      drt = effective_for(item: item, agency: "drt")
      if ssa && drt
        compared = both_have_history?(item) ? [ "ssn", *W2c::Fields::SHARED_FIELDS ] : (ssa_touched & drt_touched).to_a
        fields += compared.select do |field|
          field == "ssn" ? ssa.ssn_digits != drt.ssn_digits : ssa.values[field] != drt.values[field]
        end
      end
      ([ "ssn" ] & fields) + (W2c::Fields::SHARED_FIELDS & fields)
    end

    # True when nothing verifies the item's shared fields for both agencies
    # (typically the first correction): neither agency changed a shared field
    # and they do not both have accepted W-2c history. A combined batch then
    # needs staff to confirm the SSA and Guam DRT originals independently.
    def shared_baseline_unverified?(item:)
      shared_touches("ssa", item.employee_id).empty? && shared_touches("drt", item.employee_id).empty? && !both_have_history?(item)
    end

    private

    def timeline(agency, employee_id)
      @timelines ||= {}
      @timelines[[ agency, employee_id ]] ||= build_timeline(agency, employee_id)
    end

    # Ordered verified changes for one agency and employee. The sort key is
    # [agency-effective date, recorded time, kind, sequence, id]: on the same
    # date the later-recorded change wins, and ties break deterministically.
    def build_timeline(agency, employee_id)
      steps = []
      accepted_batches(agency).each do |batch|
        item = batch.items.detect { |candidate| candidate.employee_id == employee_id }
        next unless item

        record = batch.agency_filing_record_for(agency)
        at = record.resolved_at || record.submitted_at || record.created_at
        before = item.canonical_before
        after = item.canonical_after
        steps << {
          key: [ PayrollBusinessClock.date_for(at), at.utc, 0, batch.sequence_number, batch.id ],
          kind: :batch, batch_id: batch.id, before: before, before_ssn: item.before_ssn_digits,
          changes: W2c::Fields.leaf_changes(before, after),
          ssn: (item.effective_after_ssn_digits if item.ssn_changed?)
        }
      end

      adjustments_for(agency, employee_id).each_with_index do |entry, index|
        effective_on = (Date.iso8601(entry["effective_on"].presence || entry["verified_on"].to_s) rescue nil)
        recorded_at = (Time.iso8601(entry["recorded_at"].to_s) rescue nil)
        next unless effective_on

        changes = W2c::Fields.normalize_partial(entry.fetch("values", {}))
        steps << {
          key: [ effective_on, (recorded_at || Time.at(0)).utc, 1, entry["batch_sequence_number"].to_i, index ],
          kind: :adjustment, changes: changes
        }
      rescue W2c::Fields::InvalidValue
        next
      end

      steps.sort_by! { |step| step[:key] }
      first_batch = steps.detect { |step| step[:kind] == :batch }
      { agency: agency, steps: steps, base_values: first_batch&.dig(:before), base_ssn: first_batch&.dig(:before_ssn) }
    end

    def replay(timeline, base_values, base_ssn)
      values = base_values.deep_dup
      ssn = base_ssn
      timeline[:steps].each do |step|
        values = W2c::Fields.merge_partial(values, step[:changes])
        ssn = step[:ssn] if step[:ssn]
      end
      Result.new(
        agency: timeline[:agency], ssn_digits: ssn, values: values,
        source_batch_ids: timeline[:steps].filter_map { |step| step[:batch_id] },
        adjustment_count: timeline[:steps].count { |step| step[:kind] == :adjustment }
      )
    end

    def both_have_history?(item)
      timeline("ssa", item.employee_id.to_i)[:base_values].present? && timeline("drt", item.employee_id.to_i)[:base_values].present?
    end

    # Shared fields (and "ssn") any verified change for the agency touched.
    def shared_touches(agency, employee_id)
      timeline(agency, employee_id.to_i)[:steps].each_with_object(Set.new) do |step, touched|
        touched << "ssn" if step[:ssn]
        step[:changes].each_key { |field| touched << field if W2c::Fields::SHARED_FIELDS.include?(field) }
      end
    end

    def accepted_batches(agency)
      @accepted_batches ||= {}
      @accepted_batches[agency] ||= begin
        scope = W2cCorrectionBatch.where(company_id: company_id, tax_year: tax_year, status: "filed")
          .for_agency(agency)
          .includes({ ssa_filing_record: :events }, { drt_filing_record: :events }, :items)
          .order(:sequence_number, :id)
        scope = scope.where.not(id: excluding_batch_id) if excluding_batch_id
        scope.select { |batch| batch.accepted_by?(agency) }
      end
    end

    def adjustments_for(agency, employee_id)
      @adjustments ||= W2cCorrectionBatch.where(company_id: company_id, tax_year: tax_year).not_voided
        .order(:sequence_number, :id).flat_map do |batch|
          Array(batch.baseline_adjustments).select { |entry| entry.is_a?(Hash) }
            .map { |entry| entry.merge("batch_sequence_number" => batch.sequence_number) }
        end
        .select { |entry| entry["verified_on"].present? && entry["proof_reference"].present? }

      @adjustments.select { |entry| entry["agency"] == agency && entry["employee_id"].to_i == employee_id }
    end
  end
end
