# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  # The one projection behind all four workforce hours downloads (#883): the
  # hours summary PDF, the signable timesheet PDF and the detailed and
  # summary CSVs. Every file reads only this payload, so for one scope (date
  # range, review groups, optional worker) their totals agree to the second.
  #
  # Rows are completed shifts whose effective (corrected, when corrected)
  # clock-in date falls in the range and whose review group, resolved as
  # shift review resolves it, is in the scope (a company-wide staff scope
  # also covers shifts with no review group). Each row keeps its current
  # review status by the same freshness check as the review queue. Denied
  # shifts are listed but never counted; open shifts are listed separately,
  # and a worker with only open shifts still appears in the workers list
  # (with zero totals) so every file shows the same open shifts.
  #
  # Overtime comes from PolicyEvaluator.allocate_workweek_overtime per worker
  # and workweek, over the scope's counted shifts in each touched workweek
  # (including days before the range), and each day's regular and overtime
  # seconds are handed to that day's shifts in clock-in order. A worker's
  # time in review groups outside the scope never contributes, so nothing
  # outside the scope can be read back from a total.
  #
  # The payload holds no pay rate, pay basis, wage amount or identifier
  # beyond the worker's name, so the same files are safe for staff and
  # company-scoped time supervisors. Callers run it inside the company's
  # tenant scope.
  class WorkforceHoursExport
    MAX_RANGE_DAYS = 62
    MAX_SHIFTS = 1500

    FORMATS = %w[hours_summary_pdf timesheet_pdf detailed_csv summary_csv].freeze
    FORMAT_LABELS = {
      "hours_summary_pdf" => "Hours summary (PDF)",
      "timesheet_pdf" => "Signable timesheets (PDF)",
      "detailed_csv" => "Detailed shifts (CSV)",
      "summary_csv" => "Summary by worker (CSV)"
    }.freeze

    STATUSES = %w[approved pending needs_correction denied].freeze
    STATUS_LABELS = {
      "approved" => "Approved",
      "pending" => "Waiting for review",
      "needs_correction" => "Needs correction",
      "denied" => "Denied (not counted)"
    }.freeze

    SECONDS_KEYS = %w[worked regular overtime paid_break unpaid_break].freeze
    EXCEPTION_LABELS = {
      "meal_waiver" => "Meal waiver",
      "split_shift_emergency" => "Split-shift emergency"
    }.freeze

    GROUP_SQL = "(CASE WHEN wcr.id IS NOT NULL THEN wcr.review_group_id ELSE hist_wa.review_group_id END)"
    EFFECTIVE_DATE_SQL = "COALESCE(latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date)"

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, message, status: :unprocessable_content)
        @code = code
        @status = status
        super(message)
      end
    end

    def self.hours(seconds)
      format("%.2f", (seconds.to_d / 3600).round(2))
    end

    NO_GROUP_NAME = "No review group"
    MISSING_CLOCK_OUT_LABEL = "Clock-out missing, estimated"

    def self.clock_out_total_note(rows, include_denied: false)
      missing = rows.select { |row| row["clock_out_missing"] }
      counted = missing.any? { |row| row["counted"] }
      denied = include_denied && missing.any? { |row| !row["counted"] }
      return "Counted and denied hours: #{MISSING_CLOCK_OUT_LABEL}" if counted && denied
      return "Denied hours: #{MISSING_CLOCK_OUT_LABEL}" if denied

      MISSING_CLOCK_OUT_LABEL if counted
    end

    def initialize(company:, review_groups:, from_date:, to_date:, employee_id: nil, include_unassigned: false,
      now: Time.current.floor(6), review: ShiftReview.new)
      @company = company
      @review_groups = review_groups
      @group_ids = review_groups.map(&:id)
      @include_unassigned = include_unassigned
      @range = from_date..to_date
      @employee_id = employee_id
      @now = now
      @review = review
    end

    def payload
      @payload ||= build
    end

    private

    def build
      shifts = scoped_shifts(@range.begin, @range.end, employee_id: @employee_id).to_a
      raise too_large if shifts.size > MAX_SHIFTS

      completed = shifts.select(&:completed?)
      open_records = shifts.reject(&:completed?)
      loaded = completed + load_evidence(completed)
      @shift_ids = loaded.to_set(&:id)
      @employee_ids = loaded.filter_map { |shift| shift.clock_subject&.employee_id }.uniq
      states = @review.current_review_states_for(company: @company, shifts: loaded, now: @now)
      allocations = allocate(loaded.reject { |shift| states.fetch(shift.id)[:review_status] == "denied" })

      rows = completed.map { |shift| build_row(shift, states.fetch(shift.id), allocations[shift.id]) }
      rows.sort_by! do |row|
        [ row["worker_name"].downcase, row["employee_id"].to_i, row["clock_subject_id"], row["work_date"], row["clocked_in_at"], row["shift_id"] ]
      end
      open_shifts = open_records.map { |shift| open_row(shift) }
        .sort_by { |row| [ row["worker_name"].downcase, row["clock_subject_id"], row["clocked_in_at"], row["shift_id"] ] }

      totals = totals_for(rows)
      {
        "company" => { "id" => @company.id, "name" => @company.name, "demo" => @company.demo? },
        "scope" => {
          "from_date" => @range.begin.iso8601,
          "to_date" => @range.end.iso8601,
          "review_groups" => @review_groups.map { |group| { "id" => group.id, "name" => group.name } },
          "unassigned_included" => @include_unassigned,
          "employee_id" => @employee_id,
          "timezone" => PayrollBusinessClock::TIME_ZONE
        },
        "statuses" => STATUSES.map { |key| { "key" => key, "label" => STATUS_LABELS.fetch(key) } },
        "rows" => rows,
        "open_shifts" => open_shifts,
        "workers" => workers(rows, open_shifts),
        "totals" => totals,
        "notes" => notes(rows, open_shifts),
        "reference" => Digest::SHA256.hexdigest(JSON.generate([
          rows.map { |row| row.except("clock_out_missing") }, totals, open_shifts.map { |row| row["shift_id"] }
        ]))[0, 12],
        "generated_at" => @now.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601
      }
    end

    def too_large
      Error.new("export_too_large", "This scope has more than #{MAX_SHIFTS} shifts. Choose a shorter date range or one review group.")
    end

    # Shifts in the scope's review groups whose effective clock-in date is in
    # from..to, with everything the review freshness check reads.
    def scoped_shifts(from_date, to_date, employee_id: nil, subject_ids: nil, completed_only: false, exclude_ids: nil)
      scope = TimekeepingShift.not_undone.where(company_id: @company.id)
        .joins("LEFT JOIN timekeeping_work_choice_records wcr ON wcr.shift_id = timekeeping_shifts.id AND wcr.company_id = timekeeping_shifts.company_id")
        .joins(
          "LEFT JOIN LATERAL (SELECT wa.review_group_id FROM timekeeping_worker_assignments wa " \
          "WHERE wa.company_id = timekeeping_shifts.company_id AND wa.clock_subject_id = timekeeping_shifts.clock_subject_id " \
          "AND wa.assigned_at <= timekeeping_shifts.clocked_in_at " \
          "AND (wa.superseded_at IS NULL OR wa.superseded_at > timekeeping_shifts.clocked_in_at) " \
          "ORDER BY wa.version DESC, wa.assigned_at DESC, wa.id DESC LIMIT 1) hist_wa ON TRUE"
        )
        .joins(
          "LEFT JOIN LATERAL (SELECT c.corrected_clock_in_work_date FROM timekeeping_shift_corrections c " \
          "WHERE c.company_id = timekeeping_shifts.company_id AND c.shift_id = timekeeping_shifts.id " \
          "ORDER BY c.revision_number DESC, c.id DESC LIMIT 1) latest_corr ON TRUE"
        )
        .where(group_condition, @group_ids)
        .where("#{EFFECTIVE_DATE_SQL} BETWEEN ? AND ?", from_date, to_date)
        .select("timekeeping_shifts.*", "#{GROUP_SQL} AS resolved_review_group_id")
      scope = scope.joins(:clock_subject).where(timekeeping_clock_subjects: { employee_id: employee_id }) if employee_id
      scope = scope.where(clock_subject_id: subject_ids) if subject_ids
      scope = scope.where(status: "completed") if completed_only
      scope = scope.where.not(id: exclude_ids) if exclude_ids.present?
      scope
        .preload(:breaks, :punches, :recovery_events, :shift_exceptions, :corrections, :review_decisions,
          :work_choice_record, :auto_closure, clock_subject: :employee)
        .order(:clocked_in_at, :id)
        .limit(MAX_SHIFTS + 1)
    end

    def group_condition
      @include_unassigned ? "(#{GROUP_SQL} IN (?) OR #{GROUP_SQL} IS NULL)" : "#{GROUP_SQL} IN (?)"
    end

    # The same workers' other completed shifts in the scope's review groups
    # inside every workweek the rows touch, so overtime counts the whole week.
    def load_evidence(completed)
      return [] if completed.empty?

      week_starts = completed.flat_map { |shift| slices(shift).map { |slice| workweek_start(slice[:date]) } }.uniq
      # Completed and not-yet-loaded shifts are chosen in SQL, so the row
      # cap can only trip on shifts that really would be loaded and a
      # boundary-week shift is never cut off by open shifts in the window.
      extra = scoped_shifts(
        week_starts.min - 1.day, week_starts.max + 6.days,
        subject_ids: completed.map(&:clock_subject_id).uniq, completed_only: true, exclude_ids: completed.map(&:id)
      ).to_a
      raise too_large if completed.size + extra.size > MAX_SHIFTS

      extra
    end

    def latest_correction(shift)
      shift.corrections.max_by { |c| [ c.revision_number, c.id ] }
    end

    def sorted_breaks(shift)
      shift.breaks.reject(&:undone?).sort_by { |b| [ b.started_at, b.id ] }
    end

    def proxy(shift)
      @proxies ||= {}
      @proxies[shift.id] ||= ShiftReview.effective_shift_proxy_for(
        shift, latest_correction(shift), breaks: sorted_breaks(shift), exceptions: shift.shift_exceptions.to_a
      )
    end

    # Each Guam calendar day the shift's effective time touches, with its
    # exact and reported compensable seconds.
    def slices(shift)
      @slices ||= {}
      @slices[shift.id] ||= begin
        effective = proxy(shift)
        breaks = sorted_breaks(shift)
        PolicyEvaluator.affected_work_dates(effective, now: @now, breaks: breaks).map do |date|
          time = PolicyEvaluator.shift_compensable_time_on_day(effective, work_date: date, now: @now, breaks: breaks)
          { shift: shift, date: date, exact: time.exact_seconds.to_r, reported: time.reported_seconds.to_r }
        end
      rescue PolicyEvaluator::AmbiguousCrossDateAllocationError
        raise ShiftReview::ValidationError.new(
          "ambiguous_cross_date_unpaid_break",
          "#{PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE} (#{worker_name(shift)}, shift on #{shift.clock_in_work_date.iso8601}).",
          details: { worker_name: worker_name(shift), work_date: shift.clock_in_work_date.iso8601, shift_id: shift.id }
        )
      end
    end

    def allocate(counted)
      result = Hash.new { |hash, id| hash[id] = { worked: 0, regular: 0, overtime: 0, notes: Set.new } }
      by_week = counted.flat_map { |shift| slices(shift) }.group_by { |slice| [ slice[:shift].clock_subject_id, workweek_start(slice[:date]) ] }
      by_week.each do |(_subject_id, week_start), week_slices|
        by_date = week_slices.group_by { |slice| slice[:date] }
        employee_id = week_slices.first[:shift].clock_subject&.employee_id
        week = workweek_policy(week_start)

        exempt_by_date = by_date.keys.to_h { |date| [ date, exempt_on?(employee_id, date) ] }
        if week[:midweek_change] || mixed_exemption?(employee_id, week_start, exempt_by_date)
          by_date.each_value do |day_slices|
            worked = day_slices.sum(0r) { |slice| slice[:reported] }.round
            distribute(day_slices, worked: worked, regular: worked, result: result)
            day_slices.each { |slice| result[slice[:shift].id][:notes] << "overtime_not_calculated" }
          end
          next
        end

        allocation = PolicyEvaluator.allocate_workweek_overtime(
          day_entries: by_date.map do |date, day_slices|
            {
              work_date: date, exact_seconds: day_slices.sum(0r) { |s| s[:exact] }, reported_seconds: day_slices.sum(0r) { |s| s[:reported] },
              exempt: exempt_by_date.fetch(date)
            }
          end,
          weekly_threshold_seconds: week[:weekly_threshold_hours].to_r * 3600,
          daily_threshold_seconds: week[:daily_threshold_hours] ? week[:daily_threshold_hours].to_r * 3600 : nil
        )
        by_date.each do |date, day_slices|
          day = allocation[:days].fetch(date)
          distribute(day_slices, worked: day[:worked_seconds], regular: day[:regular_seconds], result: result)
          day_slices.each { |slice| result[slice[:shift].id][:notes] << "workweek_unconfirmed" } unless week[:confirmed]
        end
      end
      result
    end

    # Hands a day's whole seconds to its shifts in clock-in order: worked by
    # cumulative rounding (so the parts add up to the day), regular first.
    def distribute(day_slices, worked:, regular:, result:)
      cumulative = 0r
      previous = 0
      remaining_regular = regular
      day_slices.sort_by { |slice| [ proxy(slice[:shift]).clocked_in_at, slice[:shift].id ] }.each do |slice|
        cumulative += slice[:reported]
        seconds = cumulative.round - previous
        previous = cumulative.round
        regular_part = [ seconds, remaining_regular ].min
        remaining_regular -= regular_part
        entry = result[slice[:shift].id]
        entry[:worked] += seconds
        entry[:regular] += regular_part
        entry[:overtime] += seconds - regular_part
      end
      return if previous == worked

      first = day_slices.first
      raise Error.new(
        "allocation_mismatch",
        "Hours could not be allocated for this scope (#{worker_name(first[:shift])}, #{first[:date].iso8601}).",
        status: :internal_server_error
      )
    end

    def workweeks
      @workweeks ||= CompanyWorkweek.where(company_id: @company.id).order(effective_on: :desc, id: :desc).to_a
    end

    def workweek_row(date)
      workweeks.find { |row| row.effective_on <= date && (row.ends_on.nil? || row.ends_on >= date) }
    end

    def workweek_start(date)
      date - ((date.wday - (workweek_row(date)&.starts_on_weekday || 0)) % 7).days
    end

    # The same mid-week change test as shift review's pay policy facts.
    def workweek_policy(week_start)
      @workweek_policy ||= {}
      @workweek_policy[week_start] ||= begin
        earliest = workweeks.map(&:effective_on).min
        rows = (week_start..(week_start + 6.days)).each_with_object([]) do |date, acc|
          row = workweek_row(date)
          next if row.nil? && earliest && date < earliest

          acc << row
        end
        first = rows.first
        thresholds = CompanyWorkweek.overtime_thresholds_for(first)
        {
          midweek_change: rows.map { |row| row&.starts_on_weekday || 0 }.uniq.size > 1 ||
            rows.any? { |row| CompanyWorkweek.overtime_thresholds_for(row) != thresholds },
          confirmed: first&.confirmed? == true,
          weekly_threshold_hours: thresholds[:weekly_overtime_threshold_hours],
          daily_threshold_hours: thresholds[:daily_overtime_threshold_hours]
        }
      end
    end

    def work_profile(employee_id, date)
      return nil unless employee_id

      @work_profiles ||= EmployeeWorkProfile.where(company_id: @company.id, employee_id: @employee_ids)
        .order(effective_on: :desc, id: :desc).group_by(&:employee_id)
      Array(@work_profiles[employee_id]).find { |row| row.effective_on <= date && (row.ends_on.nil? || row.ends_on >= date) }
    end

    # Only a confirmed exempt profile suppresses overtime on a day.
    def exempt_on?(employee_id, date)
      profile = work_profile(employee_id, date)
      profile&.confirmed? == true && profile.exempt? == true
    end

    # The same mixed-exemption test as the native hours worksheet preview:
    # a workweek holding both exempt and nonexempt profile days gets no
    # overtime allocation, and its worked time stays as regular.
    def mixed_exemption?(employee_id, week_start, exempt_by_date)
      return false unless employee_id

      week_flags = (week_start..(week_start + 6.days)).filter_map { |date| work_profile(employee_id, date) }
        .select { |profile| profile.confirmed? && profile.overtime_status != "needs_review" }.map(&:exempt?)
      exempt_by_date.values.uniq.size > 1 || week_flags.uniq.size > 1
    end

    def worker_name(shift)
      shift.clock_subject&.employee&.full_name.presence || "Worker #{shift.clock_subject_id}"
    end

    def format_time(time, timezone)
      time&.in_time_zone(timezone)&.iso8601
    end

    def group_name(group_id)
      return NO_GROUP_NAME if group_id.nil?

      @group_names ||= @review_groups.to_h { |group| [ group.id, group.name ] }
      @group_names[group_id]
    end

    def build_row(shift, state, allocation)
      effective = proxy(shift)
      correction = state[:latest_correction]
      status = state[:review_status]
      counted = status != "denied"
      choice = shift.work_choice_record
      exceptions = shift.shift_exceptions
        .select { |exc| exc.related_shift_id.nil? || @shift_ids.include?(exc.related_shift_id) }
        .sort_by { |exc| [ exc.recorded_at, exc.id ] }
      notes = allocation ? allocation[:notes].to_a.sort : []
      {
        "shift_id" => shift.id,
        "clock_subject_id" => shift.clock_subject_id,
        "employee_id" => shift.clock_subject&.employee_id,
        "worker_name" => worker_name(shift),
        "review_group" => { "id" => shift.resolved_review_group_id, "name" => group_name(shift.resolved_review_group_id) },
        "work_category" => choice&.work_category_name_snapshot,
        "site" => choice&.site_name_snapshot,
        "work_date" => effective.clock_in_work_date.iso8601,
        "clocked_in_at" => format_time(effective.clocked_in_at, effective.timezone),
        "clocked_out_at" => format_time(effective.clocked_out_at, effective.timezone),
        "original_clocked_in_at" => format_time(shift.clocked_in_at, shift.timezone),
        "original_clocked_out_at" => format_time(shift.clocked_out_at, shift.timezone),
        "timezone" => effective.timezone,
        "corrected" => correction.present?,
        "clock_out_missing" => correction.nil? && shift.auto_closure.present?,
        "correction_revision" => correction&.revision_number,
        "entry_source" => shift.entry_source,
        "recovered" => shift.recovery_events.any?,
        "exceptions" => exceptions.map { |exc| "#{EXCEPTION_LABELS.fetch(exc.exception_type, exc.exception_type.humanize)} (#{exc.authority_kind == 'employer_attestation' ? 'employer' : 'worker'})" },
        "review_status" => status,
        "counted" => counted,
        "worked_seconds" => counted ? allocation&.fetch(:worked) || 0 : effective.worked_seconds.to_i,
        "regular_seconds" => counted ? allocation&.fetch(:regular) || 0 : 0,
        "overtime_seconds" => counted ? allocation&.fetch(:overtime) || 0 : 0,
        "paid_break_seconds" => effective.paid_break_seconds.to_i,
        "unpaid_break_seconds" => effective.unpaid_break_seconds.to_i,
        "notes" => notes
      }
    end

    def open_row(shift)
      {
        "shift_id" => shift.id,
        "clock_subject_id" => shift.clock_subject_id,
        "employee_id" => shift.clock_subject&.employee_id,
        "worker_name" => worker_name(shift),
        "review_group" => { "id" => shift.resolved_review_group_id, "name" => group_name(shift.resolved_review_group_id) },
        "work_date" => shift.clock_in_work_date.iso8601,
        "clocked_in_at" => format_time(shift.clocked_in_at, shift.timezone),
        "status" => shift.status
      }
    end

    def totals_for(rows)
      counted = rows.select { |row| row["counted"] }
      totals = { "shift_count" => counted.size, "denied_shift_count" => rows.size - counted.size }
      SECONDS_KEYS.each { |key| totals["#{key}_seconds"] = counted.sum { |row| row["#{key}_seconds"] } }
      STATUSES.each { |status| totals["#{status}_seconds"] = rows.select { |row| row["review_status"] == status }.sum { |row| row["worked_seconds"] } }
      totals.keys.select { |key| key.end_with?("_seconds") }.each do |key|
        totals[key.sub(/_seconds\z/, "_hours")] = self.class.hours(totals[key])
      end
      totals
    end

    # One entry per clock subject with a counted, denied or open shift, so a
    # worker with only open shifts is listed with zero totals. Keyed by the
    # subject, never the employee, because an unlinked subject has no
    # employee ID and two of them must not merge.
    def workers(rows, open_shifts)
      rows_by_subject = rows.group_by { |row| row["clock_subject_id"] }
      open_by_subject = open_shifts.group_by { |row| row["clock_subject_id"] }
      (rows_by_subject.keys | open_by_subject.keys).map do |subject_id|
        worker_rows = rows_by_subject.fetch(subject_id, [])
        open_rows = open_by_subject.fetch(subject_id, [])
        first = worker_rows.first || open_rows.first
        {
          "clock_subject_id" => subject_id,
          "employee_id" => first["employee_id"],
          "name" => first["worker_name"],
          "review_groups" => (worker_rows + open_rows).map { |row| row.dig("review_group", "name") }.compact.uniq.sort,
          "totals" => totals_for(worker_rows),
          "open_shift_count" => open_rows.size,
          "shift_ids" => worker_rows.map { |row| row["shift_id"] }
        }
      end.sort_by { |worker| [ worker["name"].downcase, worker["employee_id"].to_i, worker["clock_subject_id"] ] }
    end

    def notes(rows, open_shifts)
      list = [
        "Worked time is net of unpaid breaks, using each shift's corrected times when it was corrected.",
        "Overtime is counted per worker and workweek after the company's weekly threshold (and daily threshold, when set), " \
        "from time in this export's review groups only.",
        "Time waiting for review or a correction is counted and marked. Denied shifts are listed but not counted.",
        "Hours are rounded to two decimals per shift and per total. The seconds columns are exact and add up to the totals."
      ]
      list << "Open shifts are not counted until the worker clocks out." if open_shifts.any?
      if rows.any? { |row| row["clock_out_missing"] }
        list << "When a clock-out is missing, the clock estimates the end time and hours. Totals marked as estimated include this time."
      end
      unassigned = (rows + open_shifts).count { |row| row.dig("review_group", "id").nil? }
      if unassigned.positive?
        list << "#{unassigned} shift#{'s' unless unassigned == 1} in this export #{unassigned == 1 ? 'has' : 'have'} no review group. " \
                "#{unassigned == 1 ? 'It is' : 'They are'} counted with the rest of the company and shown as \"#{NO_GROUP_NAME}\"."
      end
      if rows.any? { |row| row["notes"].include?("overtime_not_calculated") }
        list << "Overtime was not calculated for a workweek whose settings or exempt status changed mid-week; its time is shown as regular."
      end
      if rows.any? { |row| row["notes"].include?("workweek_unconfirmed") }
        list << "The company's workweek is not confirmed yet, so overtime may change once it is."
      end
      list
    end
  end
end
