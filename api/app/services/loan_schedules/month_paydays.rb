# frozen_string_literal: true

module LoanSchedules
  # Which payday of its month a payroll run is, by pay date
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.1, §4.2). Independent of any
  # loan. The run is the month's scheduled loan payday when it is the second
  # payday of the month, or the only one.
  #
  # calendar works from the pay schedule and the runs already created: a
  # created run counts with its stored pay date, an uncreated period with
  # every date the payday rule allows it. When the possible dates could change
  # the answer, the result is needs_review and staff answer it on the run.
  class MonthPaydays
    MAX_COMBINATIONS = 8
    SEMIMONTHLY_PRESET_LEAD_IN = 16
    PAYDAY_COLUMNS = %w[
      frequency period_rule period_start_weekday period_anchor_date
      semimonthly_weekday semimonthly_first_ordinal semimonthly_second_ordinal
      pay_date_rule pay_date_offset_days payday_exception_ends_on
    ].freeze

    # status: scheduled | not_scheduled | needs_review | duplicate_period
    # reason: why a needs_review or duplicate_period result was reached
    # detail: the facts a run-board card shows (rows, the uncreated period)
    Result = Struct.new(:status, :month, :position, :company_pay_schedule_id, :rows, :reason, :detail, keyword_init: true) do
      def scheduled? = status == "scheduled"
      def needs_review? = status == "needs_review"
      def duplicate_period? = status == "duplicate_period"

      def rows_json
        Array(rows).map { |row| row.transform_keys(&:to_s) }
      end
    end

    class << self
      # §4.1: only a plain regular run can be a scheduled loan payday.
      def payday_run?(pay_period)
        pay_period.cycle == "regular" && pay_period.run_purpose == "regular" && pay_period.correction_status.nil? &&
          !pay_period.parallel_run? && pay_period.test_workspace_role.nil? && pay_period.status != "retired_history"
      end

      # A non-voided correction run that replaces a voided regular run. It
      # takes that run's place in the month's calendar, but is never itself
      # a scheduled payday (§4.1, R2-N3). A correction of a correction stands
      # in for the chain's root run (CorrectionChain).
      def stand_in_run?(pay_period)
        return false unless pay_period.correction_status == "correction" && pay_period.source_pay_period_id
        return false if pay_period.parallel_run? || pay_period.test_workspace_role.present? || pay_period.status == "retired_history"

        stand_in_root?(CorrectionChain.root(pay_period))
      end

      # A chain root a correction run can stand in for.
      def stand_in_root?(root)
        root.present? && root.cycle == "regular" && root.run_purpose == "regular" && !root.parallel_run? &&
          root.test_workspace_role.nil?
      end

      # The calendar answer for a run, without staff decisions. A correction
      # run standing in for its source is answered as that source would be,
      # so missed-month detection can ask whether it was a month's scheduled
      # payday (§4.3).
      def calendar(pay_period)
        new(pay_period).call
      end

      # The runs the calendar counts for periods ending in range (§4.2 step
      # 3): every eligible regular run, duplicates included, and each
      # correction run whose chain root is an eligible regular run.
      def recorded_runs(company_id, range)
        base = PayPeriod.where(company_id: company_id, end_date: range, parallel_run: false, test_workspace_role: nil)
          .where.not(status: "retired_history")
        regular = base.where(cycle: "regular", run_purpose: "regular", correction_status: nil)
        stand_in_ids = CorrectionChain.roots(company_id).select { |_id, root| stand_in_root?(root) }.keys
        stand_ins = base.where(correction_status: "correction", id: stand_in_ids)
        regular.or(stand_ins).order(:id).to_a
      end
    end

    def initialize(pay_period)
      @run = pay_period
      @pay_date = pay_period.pay_date
      @month = @pay_date.beginning_of_month
    end

    def call
      schedule = CompanyPaySchedule.for_date(@run.company_id, @pay_date)
      unless schedule&.confirmed? && !schedule.manual_dates?
        return review("schedule_not_automatic", schedule: schedule)
      end

      lead_in = lead_in_days(schedule)
      window_begin = @month - lead_in
      segment = merged_segment(schedule, window_begin)
      rows = calendar_rows(schedule)
      grid = grid_ends(schedule, window_begin)

      segment_problem = segment_problem(segment, schedule, rows, grid, window_begin)
      return review(segment_problem, schedule: schedule, rows: rows) if segment_problem.is_a?(String)

      rows = rows.reject { |row| row[:status] != "recorded" && row[:period_end] < segment[:begins_on] } if segment_problem == :first_row
      evaluate(schedule, rows, grid)
    end

    private

    def evaluate(schedule, rows, grid)
      own = rows.find { |row| row[:pay_period_id] == @run.id }
      return review("run_off_schedule", schedule: schedule, rows: rows) unless own

      relevant = rows.reject { |row| row.equal?(own) }.select { |row| row[:candidates].any? { |date| in_month?(date) } }

      # Duplicates first: duplicate_period has no override, so an off-grid
      # duplicate must not reach the run_off_schedule question (§4.2 step 3).
      duplicates = duplicate_rows(rows, own, relevant)
      if duplicates.any?
        return Result.new(status: "duplicate_period", month: @month, company_pay_schedule_id: schedule.id,
          rows: display_rows(own, relevant), reason: "duplicate_period",
          detail: { duplicates: duplicates })
      end
      return review("run_off_schedule", schedule: schedule, rows: rows) unless on_grid?(own, grid, schedule)

      overlapped = partially_overlapped(relevant, schedule)
      if overlapped
        return review("off_schedule_overlap", schedule: schedule, rows: rows, extra: { period_end: overlapped[:period_end].iso8601 })
      end

      choices = relevant.map { |row| date_choices(row) }
      if choices.reduce(1) { |total, options| total * options.size } > MAX_COMBINATIONS
        return review("too_many_possible_paydays", schedule: schedule, rows: rows, relevant: relevant)
      end

      answers = choices.reduce([ [] ]) { |combos, options| combos.flat_map { |combo| options.map { |date| combo + [ date ] } } }
        .map { |dates| outcome(dates.compact) }
      return review("payday_tie", schedule: schedule, rows: rows, relevant: relevant) if answers.any? { |answer| answer[:tie] }

      statuses = answers.map { |answer| answer[:scheduled] }.uniq
      return review("possible_paydays_disagree", schedule: schedule, rows: rows, relevant: relevant) if statuses.size > 1

      positions = answers.map { |answer| answer[:position] }.uniq
      Result.new(status: statuses.first ? "scheduled" : "not_scheduled", month: @month,
        position: positions.one? ? positions.first : nil, company_pay_schedule_id: schedule.id,
        rows: display_rows(own, relevant))
    end

    # A row's possible dates in the month; nil stands for "outside it".
    def date_choices(row)
      in_month = row[:candidates].select { |date| in_month?(date) }
      in_month.size == row[:candidates].size ? in_month : in_month + [ nil ]
    end

    def outcome(dates)
      before = dates.count { |date| date < @pay_date }
      after = dates.count { |date| date > @pay_date }
      { tie: dates.include?(@pay_date), scheduled: before == 1 || (before.zero? && after.zero?), position: before + 1 }
    end

    # §4.2 step 2. Returns nil (use the segment), :first_row (use it and drop
    # projected rows before it) or a needs_review reason.
    def segment_problem(segment, schedule, rows, grid, window_begin)
      return "schedule_changes_later_in_month" if segment[:ends_on] && segment[:ends_on] < @month.end_of_month
      return if segment[:begins_on] <= window_begin

      g = segment[:begins_on]
      earlier_open = rows.any? do |row|
        row[:status] != "recorded" && row[:period_end] < g && row[:candidates].any? { |date| in_month?(date) }
      end
      off_grid = recorded_runs.any? do |run|
        run.start_date < g && run.end_date >= window_begin &&
          (in_month?(run.pay_date) || run.end_date >= g) &&
          !run_on_grid?(run, grid, schedule)
      end
      return if !earlier_open && !off_grid
      return :first_row if segment[:first_row] && !off_grid

      off_grid ? "recorded_run_off_new_schedule" : "uncreated_period_before_schedule_change"
    end

    def lead_in_days(schedule)
      return SEMIMONTHLY_PRESET_LEAD_IN if schedule.pay_date_rule == "semimonthly_15th_and_month_end"
      return schedule.pay_date_offset_days.to_i if schedule.payday_exception?

      [ schedule.pay_date_offset_days.to_i, CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS ].max
    end

    # The schedule rows in effect in the window whose payday columns equal
    # the row in effect on the pay date, merged when they follow each other.
    # Deadline, cutoff, workweek and notes edits merge away.
    def merged_segment(schedule, window_begin)
      rows = CompanyPaySchedule.where(company_id: @run.company_id)
        .where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", @month.end_of_month, window_begin)
        .order(:effective_on, :id).to_a
      index = rows.index { |row| row.id == schedule.id } || 0
      first = index
      first -= 1 while first.positive? && same_payday?(rows[first - 1], rows[first])
      last = index
      last += 1 while last < rows.size - 1 && same_payday?(rows[last], rows[last + 1])
      begins_on = rows[first].effective_on
      {
        begins_on: begins_on,
        ends_on: rows[last].ends_on,
        first_row: !CompanyPaySchedule.where(company_id: @run.company_id).where("effective_on < ?", begins_on).exists?
      }
    end

    def same_payday?(left, right)
      PAYDAY_COLUMNS.all? { |column| left.public_send(column) == right.public_send(column) }
    end

    # Calendar rows for the run's year, and the year before or after at the
    # edges, keyed by period end and run. Each row gets its candidate dates.
    def calendar_rows(schedule)
      years = [ @month.year ]
      years << @month.year - 1 if @month.month == 1
      years << @month.year + 1 if @month.month == 12
      runs = recorded_runs
      rows = years.flat_map { |year| PaydayRule.year_calendar(schedule, year, recorded: runs).fetch(:pay_dates) }
      rows.map { |row| normalize(row, schedule) }.uniq { |row| [ row[:period_end], row[:pay_period_id] ] }
    end

    def normalize(row, schedule)
      date = ->(key) { row[key].presence && Date.iso8601(row[key].to_s) }
      normalized = {
        period_end: date.(:period_end), scheduled_on: date.(:scheduled_on), pay_on: date.(:pay_on),
        status: row[:status].to_s, pay_period_id: row[:pay_period_id],
        previous_on: date.(:previous_on), next_on: date.(:next_on), floor_on: date.(:floor_on), limit_on: date.(:limit_on),
        closure: row[:closure]
      }
      normalized[:candidates] = candidates(normalized, schedule)
      normalized
    end

    # §4.2 step 4.
    def candidates(row, schedule)
      case row[:status]
      when "needs_decision"
        dates = [ row[:pay_on] ]
        dates << row[:previous_on] if row[:previous_on] && row[:floor_on] && row[:previous_on] >= row[:floor_on]
        dates << row[:next_on] if row[:next_on] && row[:limit_on] && row[:next_on] <= row[:limit_on]
        dates << row[:scheduled_on] if row[:scheduled_on] && row[:pay_on].year != row[:scheduled_on].year
        dates.compact.uniq.sort
      when "calendar_unavailable"
        limit = row[:period_end] + (schedule.payday_exception? ? schedule.pay_date_offset_days.to_i : CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS)
        floor = [ row[:period_end] + 1, row[:scheduled_on] ].compact.min
        ((floor..limit).to_a + [ row[:scheduled_on] ]).compact.uniq.sort
      else
        [ row[:pay_on] ]
      end
    end

    # Every eligible regular run (duplicates included) and each correction
    # run whose chain root is an eligible regular run (§4.2 step 3).
    def recorded_runs
      @recorded_runs ||= begin
        runs = self.class.recorded_runs(@run.company_id, Date.new(@month.year - 2, 11, 1)..Date.new(@month.year + 1, 12, 31))
        runs << @run unless runs.any? { |run| run.id == @run.id }
        runs.map { |run| run.id == @run.id ? @run : run }
      end
    end

    def grid_ends(schedule, window_begin)
      PaydayRule.period_ends(schedule, from: window_begin - 62, to: @month.end_of_month + 31).to_set
    end

    def on_grid?(row, grid, schedule)
      return true unless row[:pay_period_id]

      run = recorded_runs.find { |candidate| candidate.id == row[:pay_period_id] }
      run.nil? || run_on_grid?(run, grid, schedule)
    end

    def run_on_grid?(run, grid, schedule)
      grid.include?(run.end_date) && PaydayRule.period_start_for(schedule, run.end_date) == run.start_date
    end

    # Two runs for one period end that could matter to this month.
    def duplicate_rows(rows, own, relevant)
      ends = ([ own ] + relevant).map { |row| row[:period_end] }.to_set
      rows.select { |row| row[:pay_period_id] && ends.include?(row[:period_end]) }
        .group_by { |row| row[:period_end] }.select { |_period_end, group| group.size > 1 }
        .map { |period_end, group| { period_end: period_end.iso8601, pay_period_ids: group.map { |row| row[:pay_period_id] }.sort } }
    end

    # A recorded run that overlaps a projected period that could land in the
    # month without containing its end.
    def partially_overlapped(relevant, schedule)
      relevant.reject { |row| row[:pay_period_id] }.find do |row|
        period_start = PaydayRule.period_start_for(schedule, row[:period_end])
        recorded_runs.any? do |run|
          run.start_date <= row[:period_end] && run.end_date >= period_start && run.end_date < row[:period_end]
        end
      end
    end

    def in_month?(date)
      date.year == @month.year && date.month == @month.month
    end

    def display_rows(own, relevant)
      ([ own ] + relevant).compact.sort_by { |row| [ row[:pay_on], row[:period_end] ] }.map do |row|
        entry = { period_end: row[:period_end].iso8601, pay_on: row[:pay_on].iso8601, status: row[:status],
          pay_period_id: row[:pay_period_id] }
        in_month = row[:candidates].select { |date| in_month?(date) }
        entry[:candidates] = row[:candidates].map(&:iso8601) if row[:candidates].size > 1 || in_month.empty?
        entry[:closure] = row[:closure] if row[:candidates].size > 1 && row[:closure]
        entry
      end
    end

    def review(reason, schedule: nil, rows: nil, relevant: nil, extra: {})
      own = rows&.find { |row| row[:pay_period_id] == @run.id }
      relevant ||= rows ? rows.reject { |row| row.equal?(own) }.select { |row| row[:candidates].any? { |date| in_month?(date) } } : []
      detail = extra.dup
      uncreated = relevant.select { |row| row[:pay_period_id].nil? && row[:candidates].size > 1 }
      if (year_end = uncreated.find { |row| row[:scheduled_on] && row[:pay_on] && row[:scheduled_on].year != row[:pay_on].year })
        detail[:year_end] = {
          period_start: schedule ? PaydayRule.period_start_for(schedule, year_end[:period_end]).iso8601 : nil,
          period_end: year_end[:period_end].iso8601, scheduled_on: year_end[:scheduled_on].iso8601,
          proposed_on: year_end[:pay_on].iso8601, closure: year_end[:closure]
        }
      end
      detail[:uncreated_period_ends] = uncreated.map { |row| row[:period_end].iso8601 } if uncreated.any?
      Result.new(status: "needs_review", month: @month, company_pay_schedule_id: schedule&.id,
        rows: rows ? display_rows(own, relevant) : [], reason: reason, detail: detail)
    end
  end
end
