# frozen_string_literal: true

require "digest"

module W2c
  # Verified cumulative "Previously Reported" baseline per agency.
  #
  # For each agency independently, every verified change is replayed in
  # agency-effective order: accepted W-2c batches (by the agency's resolved
  # date on the amendment filing record) and recorded outside /
  # agency-examination adjustments (by their effective date). Changes on the
  # same date replay in the order this system recorded them. The replay starts from the verified Previously Reported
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

      # SHA-256 of the baseline the item editor previewed. The SSN enters
      # only as its keyed digest. A save that names an older fingerprint is
      # refused, so stale Previously Reported values are never stored.
      def fingerprint
        Digest::SHA256.hexdigest(CumulativeBaselineResolver.canonical_json(
          agency: agency, ssn_digest: W2c::Ssn.digest(ssn_digits), values: values
        ))
      end
    end

    SHARED_WITH_SSN = [ "ssn", *W2c::Fields::SHARED_FIELDS ].freeze

    # Fields each agency's recheck compares. Guam Boxes 1-2 report Guam
    # territorial income tax, which Guam DRT administers.
    AGENCY_FIELDS = {
      "ssa" => W2c::Fields::SHARED_FIELDS,
      "drt" => W2c::Fields::CANONICAL_FIELDS
    }.freeze

    attr_reader :company_id, :tax_year, :excluding_batch_id

    def self.canonical_json(value)
      case value
      when Hash then "{#{value.map { |k, v| [ k.to_s, v ] }.sort_by(&:first).map { |k, v| "#{k.to_json}:#{canonical_json(v)}" }.join(',')}}"
      when Array then "[#{value.map { |entry| canonical_json(entry) }.join(',')}]"
      else value.to_json
      end
    end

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
    # item, as top-level field names. See divergent_shared_leaves.
    def divergent_shared_fields(item:)
      divergent_shared_leaves(item: item).map { |leaf| leaf.split(".", 2).first }.uniq
    end

    # Shared fields where SSA and Guam DRT diverged, compared at leaf level:
    # each Box 12 code ("box12.AA") and Box 13 checkbox
    # ("box13.retirement_plan") stands alone. Each agency is checked on its
    # own history, never against the other's. A leaf both agencies have
    # verified values for diverges only when those values differ, however
    # each agency got there. A leaf only one agency verified diverges when
    # that agency changed it, because the other agency still holds the
    # original value. Box 12 codes an agency's history removed ($100 ->
    # $0.00) are still checked: they come from the original Previously
    # Reported and from the codes verified adjustments named.
    def divergent_shared_leaves(item:)
      ssa = shared_state("ssa", item)
      drt = shared_state("drt", item)
      value_sets = [ ssa[:values], drt[:values], ssa[:base], drt[:base], item.canonical_before, item.canonical_after ].compact
      shared_leaves(value_sets, ssa[:touched] | drt[:touched]).select do |leaf|
        ssa_known = ssa[:all] || ssa[:touched].include?(leaf)
        drt_known = drt[:all] || drt[:touched].include?(leaf)
        if ssa_known && drt_known
          leaf_value(ssa[:values], leaf) != leaf_value(drt[:values], leaf)
        elsif ssa_known
          leaf_changed?(ssa, leaf)
        elsif drt_known
          leaf_changed?(drt, leaf)
        else
          false
        end
      end
    end

    # True unless both agencies have accepted W-2c history for the employee.
    # Verified outside adjustments cover only the boxes they adjust, never the
    # SSN, names, or untouched boxes of either original, so a combined batch
    # then needs staff to confirm the SSA and Guam DRT originals
    # independently.
    def shared_baseline_unverified?(item:)
      !both_have_history?(item)
    end

    private

    def timeline(agency, employee_id)
      @timelines ||= {}
      @timelines[[ agency, employee_id ]] ||= build_timeline(agency, employee_id)
    end

    # Ordered verified changes for one agency and employee. The sort key is
    # [agency-effective date, recorded time, kind, sequence, id]: on the same
    # date the change this system recorded later wins, and ties break
    # deterministically. Recorded time is when the acceptance or adjustment
    # was entered here, never the agency's own outcome time.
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
          key: [ PayrollBusinessClock.date_for(at), acceptance_recorded_at(record).utc, 0, batch.sequence_number, batch.id ],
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

    # When the agency's acceptance was recorded in this system: the first
    # accepted event, or the record itself when it was created accepted.
    def acceptance_recorded_at(record)
      accepted = record.events.select { |event| event.event_type.in?(W2cCorrectionBatch::ACCEPTED_FILING_STATUSES) }
      accepted.map(&:created_at).compact.min || record.created_at
    end

    # What one agency's verified history says about the item's shared
    # fields. With accepted W-2c history every shared leaf is known, and a
    # leaf changed when it differs from the original Previously Reported on
    # the agency's first accepted W-2c. Without it, only the leaves verified
    # adjustments set are known (and count as changed): a partial adjustment
    # to Box 12 code D says nothing about code AA. The rest still hold the
    # unverified original.
    def shared_state(agency, item)
      result = effective_for(item: item, agency: agency)
      return { all: false, touched: Set.new, values: {} } unless result

      timeline = timeline(agency, item.employee_id.to_i)
      values = result.values.merge("ssn" => result.ssn_digits)
      if timeline[:base_values]
        { all: true, touched: Set.new, base: timeline[:base_values].merge("ssn" => timeline[:base_ssn]), values: values }
      else
        { all: false, touched: shared_touches(agency, item.employee_id), values: values }
      end
    end

    def leaf_changed?(state, leaf)
      state[:all] ? leaf_value(state[:base], leaf) != leaf_value(state[:values], leaf) : state[:touched].include?(leaf)
    end

    # Every shared leaf across the given canonical value sets: one per Box 12
    # code any of them holds or any touched leaf names, one per Box 13
    # checkbox, and each other field.
    def shared_leaves(value_sets, touched)
      codes = value_sets.flat_map { |values| (values["box12"] || {}).keys } |
        touched.filter_map { |leaf| leaf.delete_prefix("box12.") if leaf.start_with?("box12.") }
      codes.sort!
      SHARED_WITH_SSN.flat_map do |field|
        case field
        when "box12" then codes.map { |code| "box12.#{code}" }
        when "box13" then W2c::Fields::BOX13_FIELDS.map { |box| "box13.#{box}" }
        else [ field ]
        end
      end
    end

    def leaf_value(values, leaf)
      field, part = leaf.split(".", 2)
      part ? (values[field] || {})[part] : values[field]
    end

    def both_have_history?(item)
      timeline("ssa", item.employee_id.to_i)[:base_values].present? && timeline("drt", item.employee_id.to_i)[:base_values].present?
    end

    # Shared leaves (and "ssn") any verified change for the agency touched:
    # only the Box 12 codes and Box 13 checkboxes the change names.
    def shared_touches(agency, employee_id)
      timeline(agency, employee_id.to_i)[:steps].each_with_object(Set.new) do |step, touched|
        touched << "ssn" if step[:ssn]
        step[:changes].each do |field, value|
          next unless W2c::Fields::SHARED_FIELDS.include?(field)

          if field.in?(%w[box12 box13])
            value.each_key { |part| touched << "#{field}.#{part}" }
          else
            touched << field
          end
        end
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
