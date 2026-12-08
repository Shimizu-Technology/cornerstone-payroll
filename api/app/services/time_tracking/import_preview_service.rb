# frozen_string_literal: true

module TimeTracking
  class ImportPreviewService
    attr_reader :pay_period, :source, :start_date, :end_date

    def initialize(pay_period:, source:, start_date: nil, end_date: nil)
      @pay_period = pay_period
      @source = source
      @start_date = parse_date(start_date.presence || pay_period.start_date, "start_date")
      @end_date = parse_date(end_date.presence || pay_period.end_date, "end_date")
    end

    def call
      Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: pay_period)
      if source.source_type == "aire_services" || source.supports?(:finalized_batch_v2)
        return BatchImportPreviewService.new(
          pay_period: pay_period,
          source: source,
          start_date: start_date,
          end_date: end_date
        ).call
      end

      raise ArgumentError, "Time tracking source is inactive" unless source.active?
      raise ArgumentError, "Source does not belong to this company" unless source.company_id == pay_period.company_id
      raise ArgumentError, "end_date must be on or after start_date" if end_date < start_date
      unless start_date >= pay_period.start_date && end_date <= pay_period.end_date
        raise ArgumentError, "Time import dates must be within the selected pay period"
      end

      workweek = legal_workweek!
      fetch_start = OvertimeCalculator.fetch_start_for(
        start_date,
        workweek_start_weekday: workweek.starts_on_weekday
      )
      fetch_end = OvertimeCalculator.fetch_end_for(
        end_date,
        workweek_start_weekday: workweek.starts_on_weekday
      )
      raw = Client.new(source).time_summary(start_date: fetch_start.iso8601, end_date: fetch_end.iso8601)
      PayloadValidator.new(
        payload: raw,
        fetch_start_date: fetch_start,
        fetch_end_date: fetch_end
      ).validate!
      processed = process(raw, workweek: workweek, fetch_start: fetch_start, fetch_end: fetch_end)
      warnings = processed[:rows].flat_map { |row| row[:warnings].map { |warning| warning.merge(source_user_id: row[:source_user_id], display_name: row[:source_display_name]) } }
      payload_hash = Digest::SHA256.hexdigest(JSON.generate(raw))

      import = save_preview_import!(
        lookup_attrs: {
          pay_period: pay_period,
          time_tracking_source: source,
          start_date: start_date,
          end_date: end_date,
          source_payload_hash: payload_hash
        },
        import_attrs: {
          status: "previewed",
          fetch_start_date: fetch_start,
          fetch_end_date: fetch_end,
          raw_payload: raw,
          processed_payload: processed,
          warnings: warnings
        }
      )
      source.update!(last_synced_at: Time.current)

      import
    end

    private

    def legal_workweek!
      workweek = pay_period.resolved_company_workweek
      raise ArgumentError, "Confirm the legal overtime workweek before importing time" unless workweek&.confirmed?
      if workweek.starts_at_minutes.to_i != 0
        raise ArgumentError,
              "Time imports currently require a legal workweek that starts at midnight; " \
              "timestamp-based boundaries are not supported yet"
      end

      workweek
    end

    def save_preview_import!(lookup_attrs:, import_attrs:)
      source.with_lock do
        # The fence row is taken FOR SHARE in the write's own transaction, so a
        # handoff cannot close this period between the check in #call and the save.
        Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: pay_period)
        begin
          import = TimeTrackingImport.find_or_initialize_by(lookup_attrs)
          TimeTrackingImport.transaction(requires_new: true) { persist_preview_import!(import, import_attrs) }
        rescue ActiveRecord::RecordNotUnique
          persist_preview_import!(TimeTrackingImport.find_by!(lookup_attrs), import_attrs)
        end
      end
    end

    def persist_preview_import!(import, import_attrs)
      if import.persisted?
        import.with_lock { assign_and_save_preview!(import, import_attrs) }
      else
        assign_and_save_preview!(import, import_attrs)
      end

      import
    end

    def assign_and_save_preview!(import, import_attrs)
      raise ArgumentError, "This exact time tracking payload has already been applied" if import.status == "applied"

      import.assign_attributes(import_attrs)
      import.save!
    end

    def parse_date(value, name)
      return value if value.is_a?(Date)

      Date.iso8601(value.to_s)
    rescue Date::Error
      raise ArgumentError, "#{name} must be a valid ISO 8601 date (YYYY-MM-DD)"
    end

    def process(raw, workweek:, fetch_start:, fetch_end:)
      matcher = EmployeeMatcher.new(company: pay_period.company, source: source)
      overtime = OvertimeCalculator.new(
        period_start: start_date,
        period_end: end_date,
        workweek_start_weekday: workweek.starts_on_weekday
      )
      matches = Array(raw["employees"]).map { |row| [ row, matcher.match(row) ] }
      ids = matches.filter_map { |_, match| match[:employee_id] }.uniq
      employees = Employee.where(id: ids, company_id: pay_period.company_id).with_compensation_history.index_by(&:id)
      rows = matches.filter_map do |source_employee, match|
        split = overtime.split_days(source_employee["days"])
        wage_rate_match = match_wage_rate_buckets(category_buckets_for(split[:days]), employees[match[:employee_id]])
        categories = wage_rate_match[:categories]
        issues = source_employee["issues"] || {}
        warnings = warnings_for(source_employee, issues, match, split, categories, wage_rate_match[:multi_rate_employee])

        next if split[:total_hours].to_f <= 0 && warnings.empty?

        {
          source_user_id: source_employee["source_user_id"].to_s,
          source_email: source_employee["email"],
          source_display_name: source_employee["display_name"],
          employee_id: match[:employee_id],
          employee_name: match[:employee_name],
          match_method: match[:match_method],
          match_score: match[:match_score],
          suggested_employee_id: match[:suggested_employee_id],
          suggested_employee_name: match[:suggested_employee_name],
          suggestion_method: match[:suggestion_method],
          regular_hours: split[:regular_hours],
          overtime_hours: split[:overtime_hours],
          total_hours: split[:total_hours],
          categories: categories,
          days: split[:days],
          issues: issues,
          warnings: warnings,
          ready: match[:employee_id].present? && warnings.empty?
        }
      end

      {
        source: raw["source"],
        schema_version: raw["schema_version"].presence || PayloadValidator::CONTRACT_VERSION,
        validation_version: "time_summary_v1",
        start_date: start_date.iso8601,
        end_date: end_date.iso8601,
        fetch_start_date: fetch_start.iso8601,
        fetch_end_date: fetch_end.iso8601,
        legal_workweek: {
          company_workweek_id: workweek.id,
          starts_on_weekday: workweek.starts_on_weekday,
          starts_at_minutes: workweek.starts_at_minutes,
          timezone: workweek.timezone
        },
        rows: rows,
        ready: rows.all? { |row| row[:ready] }
      }
    end

    def category_buckets_for(days)
      buckets = {}
      Array(days).each do |day|
        Array(day[:categories] || day["categories"]).each do |category|
          key = category_bucket_key(category)
          bucket = buckets[key] ||= {
            source_category_id: (category[:source_category_id] || category["source_category_id"]).to_s.presence,
            key: (category[:key] || category["key"]).to_s.presence,
            name: category[:name] || category["name"] || "Uncategorized",
            total_hours: 0.0,
            regular_hours: 0.0,
            overtime_hours: 0.0,
            effective_rate_cents: category[:effective_rate_cents] || category["effective_rate_cents"],
            entry_ids: []
          }
          bucket[:total_hours] += (category[:total_hours] || category["total_hours"] || category[:hours] || category["hours"]).to_f
          bucket[:regular_hours] += (category[:regular_hours] || category["regular_hours"]).to_f
          bucket[:overtime_hours] += (category[:overtime_hours] || category["overtime_hours"]).to_f
          bucket[:entry_ids].concat(Array(category[:entry_ids] || category["entry_ids"]))
        end
      end

      buckets.values.map do |bucket|
        bucket.merge(
          total_hours: round_hours(bucket[:total_hours]),
          hours: round_hours(bucket[:total_hours]),
          regular_hours: round_hours(bucket[:regular_hours]),
          overtime_hours: round_hours(bucket[:overtime_hours]),
          entry_ids: bucket[:entry_ids].uniq
        )
      end.sort_by { |bucket| [ bucket[:name].to_s, bucket[:key].to_s, bucket[:source_category_id].to_s ] }
    end

    def category_bucket_key(category)
      [
        category[:source_category_id] || category["source_category_id"],
        category[:key] || category["key"],
        category[:name] || category["name"]
      ].map(&:to_s).map(&:strip).join("|")
    end

    def match_wage_rate_buckets(categories, employee)
      match = { categories: categories, multi_rate_employee: false }
      return match if categories.blank? || !employee&.payroll_compensation_on(pay_period.end_date)&.hourly_pay_basis?

      active_rates = employee.wage_rates_on(pay_period.end_date)
      return match if active_rates.length <= 1 && active_rates.none? { |rate| rate.rate.nil? }

      active_rates = active_rates.reject { |rate| rate.rate.nil? }
      match[:multi_rate_employee] = true
      match[:categories] = categories.map do |category|
        wage_rate_match = find_wage_rate_for_category(category, active_rates)
        wage_rate = wage_rate_match[:wage_rate]
        category.merge(
          employee_wage_rate_id: wage_rate&.id,
          wage_rate_label: wage_rate&.label,
          wage_rate_match_method: wage_rate_match[:method]
        )
      end
      match
    end

    def find_wage_rate_for_category(category, active_rates)
      label_match = label_wage_rate_for_category(category, active_rates)
      return { wage_rate: label_match, method: "label" } if label_match

      effective_rate_cents = category[:effective_rate_cents].presence&.to_i
      return { wage_rate: nil, method: nil } if effective_rate_cents.blank?

      matches_by_rate = active_rates.select { |rate| wage_rate_cents(rate) == effective_rate_cents }
      matches_by_rate.one? ? { wage_rate: matches_by_rate.first, method: "effective_rate" } : { wage_rate: nil, method: nil }
    end

    def wage_rate_cents(rate)
      return if rate.rate.nil?

      (BigDecimal(rate.rate.to_s) * 100).round.to_i
    rescue ArgumentError
      nil
    end

    def label_wage_rate_for_category(category, active_rates)
      candidates = wage_rate_label_candidates(category)
      matches = active_rates.select do |rate|
        rate_key = normalize_match_key(rate.label)
        candidates.any? { |candidate| candidate == rate_key || source_prefixed_candidate_matches_rate?(candidate, rate_key) }
      end

      matches.one? ? matches.first : nil
    end

    def wage_rate_label_candidates(category)
      [ category[:key] || category["key"], category[:name] || category["name"] ]
        .compact_blank
        .map { |value| normalize_match_key(value) }
        .reject(&:blank?)
        .uniq
    end

    def source_prefixed_candidate_matches_rate?(candidate, rate_key)
      candidate_tokens = candidate.split
      rate_tokens = rate_key.split
      return false if rate_tokens.length < 2
      return false if candidate_tokens.length <= rate_tokens.length

      candidate_tokens.last(rate_tokens.length) == rate_tokens
    end

    def warnings_for(source_employee, issues, match, split, categories, multi_rate_employee)
      warnings = []
      warnings << warning("unmatched_employee", "Map #{source_employee['display_name'].presence || 'this source user'} to a payroll employee before importing") if match[:employee_id].blank? && split[:total_hours].to_f.positive?
      warnings << warning("pending_entries", "#{issues['pending_count']} pending time entries need review") if issues["pending_count"].to_i.positive?
      warnings << warning("pending_overtime", "#{issues['pending_overtime_count']} entries have pending overtime review") if issues["pending_overtime_count"].to_i.positive?
      warnings << warning("denied_entries", "#{issues['denied_count']} denied time entries need correction") if issues["denied_count"].to_i.positive?
      warnings << warning("denied_overtime", "#{issues['denied_overtime_count']} entries have denied overtime review") if issues["denied_overtime_count"].to_i.positive?
      warnings << warning("open_clock", "#{issues['open_clock_count']} open clock-in(s) in the fetched work weeks") if issues["open_clock_count"].to_i.positive?

      Array(categories).each do |category|
        next unless category[:total_hours].to_f.positive?
        next if category[:employee_wage_rate_id].present?
        next unless multi_rate_employee

        warnings << warning(
          "unmapped_wage_rate",
          "Map #{category[:name].presence || 'this time category'} to one of this employee's payroll earning types before importing",
          source_category_id: category[:source_category_id],
          source_category_key: category[:key],
          source_category_name: category[:name]
        )
      end
      warnings
    end

    def normalize_match_key(value)
      value.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish
    end

    def round_hours(value)
      BigDecimal(value.to_s).round(2).to_f
    end

    def warning(code, message, extra = {})
      { code: code, message: message }.merge(extra)
    end
  end
end
