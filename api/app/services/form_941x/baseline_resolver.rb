# frozen_string_literal: true

require "digest"

module Form941x
  # Column 2 ("Previously reported") for a quarter is one shared cumulative IRS
  # baseline: the filed Form 941 / 941-SS values staff verified against the
  # return (frozen per line on the first verified Form 941-X that corrected
  # that line), plus every terminal Form 941-X's verified IRS-applied deltas.
  # Pending corrections contribute nothing, and denied, withdrawn, or
  # abandoned corrections contribute $0, so the result does not depend on the
  # order in which corrections settled. Only submitted, non-voided
  # corrections seed the verified filed values.
  #
  # Seeds that share this correction's original source, or whose settlement
  # applied nonzero IRS deltas (the IRS confirmed them against the quarter),
  # govern first, earliest by sequence. Other seeds fill remaining lines only
  # while no source governs this correction, or once the IRS account changed;
  # a seed settled with $0 deltas against a different original return (for
  # example, proof replaced after a denied correction) never governs. A
  # correction without a source of its own is governed by the source it
  # inherits. A different original return with no IRS change since is
  # verified on its own.
  class BaselineResolver
    Baseline = Struct.new(:original, :applied, keyword_init: true) do
      # Only lines with a verified filed value are governed by the baseline;
      # other lines take staff-entered Column 2 until verified.
      def known_keys
        original.keys
      end

      def previously_reported
        known_keys.index_with do |key|
          base = Calculator.money(original[key])
          sum = applied.values.sum(base) { |deltas| Calculator.money(deltas[key]) }
          Calculator.format_money(sum)
        end
      end

      def snapshot
        { "original" => original, "applied" => applied }
      end

      # Binds a Column 2 verification to the baseline staff saw.
      def fingerprint
        Digest::SHA256.hexdigest({ "previously_reported" => previously_reported.sort.to_h, "applied" => applied.sort.to_h }.to_json)
      end
    end

    def self.snapshot_of(correction)
      snapshot = correction.line_values.to_h["baseline"]
      snapshot.is_a?(Hash) ? snapshot : nil
    end

    def self.frozen(correction)
      snapshot = snapshot_of(correction)
      return nil unless correction.baseline_verified_at.present? && snapshot

      Baseline.new(original: snapshot.fetch("original", {}).to_h, applied: snapshot.fetch("applied", {}).to_h)
    end

    def initialize(correction)
      @correction = correction
    end

    # Live baseline from the other corrections in the quarter. With
    # include_own_entries, lines no earlier correction verified take this
    # correction's own Column 2 entries (staff verify them against the filed
    # return before freezing).
    def call(include_own_entries: false)
      applied = applied_deltas
      original = governing_original(applied)
      if include_own_entries
        # Staff verify the cumulative Column 2; back out deltas the IRS already
        # applied so the frozen original stays the filed-return value.
        own_lines.each do |key, line|
          next if original.key?(key)

          entered = Calculator.money(line.to_h["previously_reported"])
          original[key] = Calculator.format_money(applied.values.sum(entered) { |deltas| -Calculator.money(deltas[key]) })
        end
      end

      Baseline.new(original: original.slice(*Calculator::LINE_KEYS), applied: applied)
    end

    # A frozen Column 2 is stale once another correction for the quarter
    # settled with nonzero IRS-applied deltas after it was verified, or once
    # an earlier submitted seed governs a covered line with a different
    # filed value.
    #
    # Paired siblings in the same correction_group_id do not falsely
    # invalidate each other when they settle disjoint lines, or when this
    # sibling was already actively submitted (not awaiting repair/resubmission).
    # If a paired sibling settles an overlapping line before this sibling is
    # filed (or while this sibling is rejected/reopened), this sibling IS stale.
    def stale?
      frozen = self.class.frozen(@correction)
      return false unless frozen

      applied = applied_deltas
      return true if applied_deltas_stale?(frozen, applied)

      governing = governing_original(applied)
      frozen.original.any? do |key, value|
        governing.key?(key) && Calculator.money(governing[key]) != Calculator.money(value)
      end
    end

    # The earlier quarter correction whose verified original return a
    # correction without a source of its own relies on: the first governing
    # seed that carries a source.
    def inherited_source
      return nil if @correction.original_source_fingerprint

      inherited_seed(snapshot_seeds, applied_deltas)
    end

    private

    def quarter_scope
      scope = Form941xCorrection.where(company_id: @correction.company_id, tax_year: @correction.tax_year, quarter: @correction.quarter)
      @correction.persisted? ? scope.where.not(id: @correction.id) : scope
    end

    # Voided or never-filed corrections never seed the quarter baseline: their
    # Column 2 was never confirmed by a submitted return. An actively submitted
    # or settled correction is governed only by submitted seeds earlier in
    # sequence; an editable or rejected correction awaiting resubmission sees
    # all settled/submitted baseline seeds in the quarter (including a paired
    # sibling with a higher sequence number that settled first).
    def verified_others
      scope = quarter_scope.baseline_seeding.order(:sequence_number, :id)
      return scope unless actively_submitted_or_settled?

      scope.where(sequence_number: ...@correction.sequence_number)
    end

    def actively_submitted_or_settled?
      @correction.persisted? && @correction.submitted_to_irs? &&
        !@correction.editable? && !@correction.reopenable_after_rejection?
    end

    def applied_deltas_stale?(frozen, applied)
      return false if frozen.applied == applied

      changed_ids = (frozen.applied.keys | applied.keys).select { |id| frozen.applied[id] != applied[id] }
      return false if changed_ids.empty?

      group_id = @correction.correction_group_id
      return true if group_id.blank?

      sibling_ids = quarter_scope.where(correction_group_id: group_id, id: changed_ids.map(&:to_i))
        .pluck(:id)
        .map(&:to_s)
        .to_set
      # Any unrelated correction outside this paired group settling invalidates.
      return true if (changed_ids - sibling_ids.to_a).any?

      # Paired sibling settled while this sibling is already actively submitted
      # (not editable or awaiting rejection repair): keep this sibling's verified
      # Column 2 intact.
      return false if actively_submitted_or_settled?

      relevant_keys = own_lines.keys | frozen.original.keys
      changed_ids.any? do |sibling_id|
        old_deltas = frozen.applied[sibling_id].to_h
        new_deltas = applied[sibling_id].to_h
        changed_lines = (old_deltas.keys | new_deltas.keys).select { |line_key| old_deltas[line_key] != new_deltas[line_key] }
        (changed_lines & relevant_keys).any?
      end
    end

    def governing_original(applied)
      governing_seeds(applied).each_with_object({}) do |other, original|
        self.class.snapshot_of(other).fetch("original", {}).to_h.each { |key, value| original[key] ||= value }
      end
    end

    def governing_seeds(applied)
      seeds = snapshot_seeds
      source = @correction.original_source_fingerprint
      source ||= (inherited = inherited_seed(seeds, applied)) && self.class.snapshot_of(inherited)["source"]
      ordered_seeds(seeds, applied, source)
    end

    def ordered_seeds(seeds, applied, source)
      preferred, rest = seeds.partition do |other|
        applied.key?(other.id.to_s) || (source && self.class.snapshot_of(other)["source"] == source)
      end
      fallback = if source.nil?
        rest
      elsif applied.any?
        rest.reject(&:terminal_irs_disposition?)
      else
        []
      end
      preferred + fallback
    end

    # The first sourced seed among those that govern a correction with no
    # source of its own.
    def inherited_seed(seeds, applied)
      ordered_seeds(seeds, applied, nil).find do |other|
        other.original_filing_record_id.present? || other.external_original_document_id.present?
      end
    end

    def snapshot_seeds
      verified_others.select { |other| self.class.snapshot_of(other) }
    end

    def own_lines
      @correction.line_values.to_h.slice(*Calculator::LINE_KEYS)
    end

    def applied_deltas
      quarter_scope.where(irs_disposition: Form941xCorrection::TERMINAL_IRS_DISPOSITIONS)
        .order(:sequence_number, :id)
        .each_with_object({}) do |other, acc|
          deltas = other.verified_applied_deltas.to_h.slice(*Calculator::LINE_KEYS)
            .transform_values { |value| Calculator.format_money(Calculator.money(value)) }
            .reject { |_key, value| Calculator.money(value).zero? }
          acc[other.id.to_s] = deltas if deltas.any?
        end
    end
  end
end
