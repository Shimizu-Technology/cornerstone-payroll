# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    class Projection
      def initialize(report:, worker:, item:, batch:, matcher:, facts:)
        @report, @worker, @item, @batch, @matcher, @facts = report, worker, item, batch, matcher, facts
        @period = item.pay_period
        @rates = item.employee.wage_rates_on(@period.end_date)
        @buckets = Replay.buckets(item)
      end

      def call(source, allocations)
        lines = source.fetch("adjustments").map.with_index do |line, index|
          allocation = allocations.delete([ line.fetch("source_time_entry_id").to_s, line.fetch("line_key").to_s ])
          project(line, allocation, index + 1)
        end
        Array(source["holds"]).each do |hold|
          hours = Policy.worked_ot(hold)
          next if hours.zero?

          rate, = @matcher.call(hold["category"], @rates, employee_id: @item.employee_id)
          lines << { date: Date.iso8601(hold.fetch("original_work_date")), hours: hours, ot: hours,
            rate: rate&.rate, rate_id: rate&.id, held: true }
        end
        check_weeks(lines) if @item.hourly?
        buckets = rebuild(lines.reject { |row| row[:held] })
        # These are hours already worked. Include them even though the old
        # batch held them out of the payroll import for authorization.
        lines.select { |row| row[:held] }.each_with_index do |row, index|
          unless row[:rate]
            @report.record(@worker, "unpriced_overtime", false)
            return
          end
          buckets << Replay.replace_work({ "label" => "OT-#{index}", "rate" => row[:rate],
            "employee_wage_rate_id" => row[:rate_id], "holiday_hours" => 0, "pto_hours" => 0 }, [ row ])
        end
        Replay.new(@report, @worker, @item).call(buckets)
      end

      private

      def project(line, allocation, index)
        date = Date.iso8601(line.fetch("original_work_date"))
        ot = BigDecimal(line.fetch("overtime_hours").to_s)
        reg = BigDecimal(line.fetch("regular_hours").to_s)
        hours = BigDecimal(line.fetch("total_hours").to_s)
        category = TimeTrackingCategoryMapping.category_key(line["category"])
        double = category == "double_time"
        valid = allocation && allocation.time_tracking_import_id == @batch.import.id &&
          allocation.payroll_item_id == @item.id && allocation.employee_id == @item.employee_id &&
          TimeTracking::SourceEarningsConservation.frozen_line_matches?(allocation, @item)
        valid &&= date.beginning_of_week(:sunday).iso8601 == line["original_week_start"] && hours == reg + ot
        @report.record(@worker, "source_identity", valid, line: index)
        @report.compare(@worker, "allocation", { regular: reg, overtime: ot, total: hours },
          allocation && { regular: allocation.regular_hours, overtime: allocation.overtime_hours, total: allocation.total_hours },
          line: index, kind: line.fetch("source_kind"), work_date: date.iso8601)
        audit_shift(line, date, hours, index)
        bucket = find_bucket(line, allocation, index)
        rate = resolve_rate(line, bucket, index)
        if double || line["double_time_hours"].to_d.nonzero?
          base = @rates.find(&:is_primary)
          valid_double = double && ot.zero? && base&.rate && rate == base.rate * 2 &&
            line.fetch("double_time_hours", reg).to_d == reg
          @report.record(@worker, "double_time", valid_double, line: index, hours: reg.to_s("F"))
        end
        { date: date, hours: hours, ot: ot, rate: rate, bucket: bucket, line: line }
      end

      def audit_shift(line, date, hours, index)
        return unless @facts

        fact = @facts.delete([ line.fetch("source_time_entry_id").to_s, line.fetch("line_key").to_s ])
        return if line["source_kind"] == "correction" && !fact

        raise Refused unless fact.fetch("version") == line.fetch("source_time_entry_version") && line["source_kind"] != "correction"

        @report.compare(@worker, "compensable_time", { hours: Policy.day_hours(fact, date) }, { hours: hours }, line: index)
      end

      def find_bucket(line, allocation, index)
        buckets = @buckets.select do |row|
          Array(row["source_lines"]).any? do |ref|
            ref["source_time_entry_id"].to_s == line["source_time_entry_id"].to_s && ref["line_key"].to_s == line["line_key"].to_s
          end
        end
        bucket = buckets.first if buckets.one?
        snapshot = allocation&.earning_snapshot
        valid = bucket && bucket["active"] != false
        if snapshot.present?
          valid &&= %w[source_bucket_key employee_wage_rate_id label].all? { |field| bucket[field] == snapshot[field] } &&
            snapshot["rate"].to_d == bucket["rate"] && snapshot["employment_type"] == @item.employment_type
        end
        @report.record(@worker, "earning_link", valid, line: index)
        bucket
      end

      def resolve_rate(line, bucket, index)
        matched, method = @matcher.call(line["category"], @rates, employee_id: @item.employee_id)
        saved = bucket && @rates.find { |rate| rate.id == bucket["employee_wage_rate_id"] && rate.active? }
        @report.record(@worker, "missing_category_mapping", false, line: index) unless matched
        rate = matched || saved
        flight = TimeTrackingCategoryMapping.category_key(line["category"]) == "other" &&
          TimeTrackingCategoryMapping.normalized(matched&.label) == "flight hours"
        @report.record(@worker, "earning_rate", saved && saved.id == rate&.id && saved.rate == bucket["rate"] &&
          saved.rate.positive?, line: index, rate_id: rate&.id, company_mapping: method == "company_category_mapping",
          other_to_flight_hours: flight)
        rate&.rate
      end

      def rebuild(lines)
        @buckets.map.with_index do |bucket, index|
          entries = lines.select { |row| row[:bucket].equal?(bucket) }
          actual = TimeTracking::SourceEarningsConservation.canonical_lines(bucket["source_lines"])
          expected = TimeTracking::SourceEarningsConservation.canonical_lines(entries.pluck(:line))
          @report.record(@worker, "bucket_membership", actual == expected, line: index + 1)
          projected = Replay.replace_work(bucket, entries)
          rates = entries.pluck(:rate).compact.uniq
          projected["rate"] = rates.sole if rates.one?
          @report.compare(@worker, "rate_bucket", projected.slice(*Replay::RATE_FIELDS),
            bucket.slice(*Replay::RATE_FIELDS), line: index + 1)
          projected
        end
      end

      def check_weeks(lines)
        lines.group_by { |row| row[:date].beginning_of_week(:sunday) }.sort.each do |start, rows|
          all = previous_lines(start) + rows
          days = all.group_by { |row| row[:date] }
          worked = days.transform_values { |day| day.sum { |row| row[:hours] } }
          Policy.week(worked).each do |date, ot|
            @report.compare(@worker, "weekly_overtime", { hours: ot },
              { hours: days.fetch(date).sum { |row| row[:ot] } }, work_date: date.iso8601)
          end
          next unless all.any? { |row| row[:ot].nonzero? }

          if all.any? { |row| row[:rate].nil? }
            @report.record(@worker, "weekly_rate_missing", false, week: start.iso8601)
          elsif all.pluck(:rate).uniq.many?
            weighted, paid = Policy.premiums(all)
            @report.compare(@worker, "mixed_rate_premium", { amount: weighted }, { amount: paid }, week: start.iso8601)
          end
        end
      end

      # A prior semimonth can contain the first days of this Sunday week.
      # Signed late corrections are added to those original days, never today.
      def previous_lines(start)
        return [] if start >= @period.start_date

        periods = PayPeriod.committed.where(company_id: @item.company_id).where("end_date < ?", @period.start_date)
        TimeTrackingEntryAllocation.where(company_id: @item.company_id, employee_id: @item.employee_id,
          time_tracking_source_id: @batch.source.id, pay_period: periods, original_work_date: start..(start + 6))
          .order(:id).map do |row|
          { date: row.original_work_date, hours: row.total_hours, ot: row.overtime_hours,
            rate: row.earning_snapshot["rate"]&.to_d }
        end
      end
    end
  end
end
