# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    # Only identifiers generated here, closed vocabularies and numeric evidence
    # may cross the reporting boundary. Never serialize a model or a source row.
    class Report
      CLASSES = %w[exact_match explained_diff unexplained_diff].freeze
      EXPLAINABLE = %w[unmapped_worker missing_category_mapping salaried_non_clocked_worker].freeze

      def initialize(period, checksum, exceptions)
        @header = { version: 1, company_id: period.company_id, pay_period_id: period.id,
          start_date: period.start_date.iso8601, end_date: period.end_date.iso8601, batch_sha256: checksum }
        @exceptions = {}
        @used = Set.new
        exceptions.each do |entry|
          key = entry.values_at("worker", "reason")
          audit = entry.fetch("audit_id")
          raise Refused unless entry.fetch("batch_sha256") == checksum && EXPLAINABLE.include?(key.last) &&
            audit.is_a?(Integer) && audit.positive? && !@exceptions.key?(key)

          @exceptions[key] = audit
        end
        @rows = []
      end

      def compare(worker, code, expected, actual, **details)
        differences = expected.to_h.filter_map do |field, value|
          other = actual&.fetch(field)
          next if value == other

          [ field, { shadow: decimal(value), committed: decimal(other),
            delta: value && other && decimal(value - other) } ]
        end.to_h
        match = !expected.nil? && !actual.nil? && differences.empty?
        record(worker, code, match, **details, shadow: values(expected), committed: values(actual), differences: differences)
      end

      def record(worker, code, match, **details)
        audit = @exceptions[[ worker, code ]] unless match
        @used.add([ worker, code ]) if audit
        classification = if match
          "exact_match"
        elsif audit
          "explained_diff"
        else
          "unexplained_diff"
        end
        @rows << { worker: worker, code: code, classification: classification, audit_id: audit, **details }.compact
      end

      def finish(delivery)
        raise Refused unless @used == @exceptions.keys.to_set

        workers = @rows.group_by { |row| row[:worker] }.except(nil).sort.to_h do |worker, rows|
          [ worker, rows.pluck(:classification).max_by { |status| CLASSES.index(status) } ]
        end
        counts = CLASSES.index_with { |status| @rows.count { |row| row[:classification] == status } }
        body = @header.merge(counts: counts, workers: workers, delivery: delivery, comparisons: @rows)
        @data = TimeTracking::CanonicalPayload.canonicalize(body.merge(report_sha256: TimeTracking::CanonicalPayload.checksum(body)))
        self
      end

      attr_reader :data

      def ok?
        data.dig("counts", "unexplained_diff").zero?
      end

      def json
        JSON.generate(data)
      end

      def markdown
        counts = data.fetch("counts")
        delivery = data.fetch("delivery")
        reasons = data.fetch("comparisons").reject { |row| row["classification"] == "exact_match" }.pluck("code").tally
        <<~MARKDOWN
          # AIRE shadow · run #{data["pay_period_id"]} · #{ok? ? "Reconciled" : "HOLD"}

          #{data["start_date"]} through #{data["end_date"]} · #{data["workers"].size} workers
          #{counts["exact_match"]} exact · #{counts["explained_diff"]} explained · #{counts["unexplained_diff"]} unexplained
          Delivered paper checks #{delivery["paper_checks"]} · settled deposits #{delivery["direct_deposits"]} · issued net $#{delivery["issued_net"]}
          Differences by reason — #{reasons.map { |code, count| "#{code} (#{count})" }.join(", ").presence || "none"}

          SHA-256 `#{data["report_sha256"]}`
        MARKDOWN
      end

      private

      def values(fields)
        fields&.transform_values { |value| decimal(value) }
      end

      def decimal(value)
        value&.to_d&.to_s("F")
      end
    end
  end
end
