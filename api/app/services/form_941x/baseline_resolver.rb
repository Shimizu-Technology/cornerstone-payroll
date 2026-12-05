# frozen_string_literal: true

module Form941x
  # Column 2 ("Previously reported") for a quarter is one shared cumulative IRS
  # baseline: the filed Form 941 / 941-SS values staff verified against the
  # return (frozen per line on the first verified Form 941-X that corrected
  # that line), plus every terminal Form 941-X's verified IRS-applied deltas.
  # Pending corrections contribute nothing, and denied, withdrawn, or
  # abandoned corrections contribute $0, so the result does not depend on the
  # order in which corrections settled. Only submitted, non-voided
  # corrections seed the verified filed values.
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
      original = {}
      verified_others.each do |other|
        (self.class.snapshot_of(other)&.fetch("original", nil) || {}).each { |key, value| original[key] ||= value }
      end
      applied = applied_deltas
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
    # settled with nonzero IRS-applied deltas after it was verified.
    def stale?
      frozen = self.class.frozen(@correction)
      return false unless frozen

      frozen.applied != applied_deltas
    end

    private

    def quarter_scope
      scope = Form941xCorrection.where(company_id: @correction.company_id, tax_year: @correction.tax_year, quarter: @correction.quarter)
      @correction.persisted? ? scope.where.not(id: @correction.id) : scope
    end

    # Voided or never-filed corrections never seed the quarter baseline: their
    # Column 2 was never confirmed by a submitted return.
    def verified_others
      quarter_scope.baseline_seeding.order(:sequence_number, :id)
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
