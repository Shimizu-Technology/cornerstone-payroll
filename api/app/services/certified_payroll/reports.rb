# frozen_string_literal: true

module CertifiedPayroll
  # Every write to weekly certified payroll reports (docs/certified-payroll/
  # BUILD_PLAN.md CP-1.5, SPEC.md §4.4, §6 items 1 and 5). Each write takes the
  # Setup lock chain (Organization -> Company -> the open switch), re-checks
  # the switch and entitlement, then locks the project, so numbering is
  # serialized per project. Each change writes an audit row.
  #
  # Numbering (29 CFR 5.5(a)(3)(ii)(A), WH-347 instructions: payrolls are
  # numbered in sequence from the first week of work): a new report takes the
  # project's next_payroll_sequence_number. Weeks buildable at the same time
  # go in week order; a week that becomes reportable after a later week's
  # report exists is never refused but built late, with the next number and
  # late_after_report_id (see weeks). No week after the Final report is built,
  # and a late report can't be the Final report.
  #
  # No Work reports (SPEC §6 item 1): when the project asks for them
  # (requires_no_work_reports), every ended week from the project's start (or
  # its first reported or worked week) to its completion or Final report that
  # has no certified work needs one. A No Work report waits until no open
  # payroll overlaps the week, since hours could still be entered.
  #
  # Revisions (SPEC §6 item 5): a draft is rebuilt in place. Once signed or
  # submitted, a change is a new revision with a reason: the same number,
  # revision + 1, the old revision superseded and still readable, and a new
  # signature needed. CP-1.8b has two kinds (revise!):
  #   correction: the pay changed. Rebuilt from committed payroll as it is now,
  #     which covers void and replace (the voided run drops out, the
  #     correction run's paychecks come in) and supplemental corrections (the
  #     original plus every active supplemental). It needs the money or the
  #     record behind it to differ, so a void and replace with the same
  #     amounts, or supplementals that net to zero, is a pay correction.
  #   non_money: labels (classification, WD modification number, worker ID) or
  #     the Statement of Compliance. The amounts (the tie-out money digest)
  #     and the record behind them (the runs, paychecks, supplementals and
  #     frozen lines read: record_sha256) must be exactly the replaced
  #     revision's, or it is refused.
  # Neither correction service is changed: the revision is started by staff on
  # the reports page and reads what those services commit; correction_notice
  # says when a signed report needs one.
  module Reports
    TIME_ZONE = "Pacific/Guam"
    AUDIT_PREFIX = "certified_payroll_report"
    REVISION_KINDS = %w[correction non_money].freeze
    AMOUNTS_CHANGED = "Amounts or the paychecks behind this report changed since the revision it replaces, so it can't be a " \
      "label or statement revision. Build a pay correction revision instead."
    AMOUNTS_UNCHANGED = "Pay on this report, and the paychecks behind it, haven't changed since the revision it replaces. " \
      "Use a label or statement revision instead, or commit the correction first."

    module_function

    def guam_today
      ActiveSupport::TimeZone[TIME_ZONE].today
    end

    # The company's workweeks as payroll keys them. Each date belongs to the
    # workweek that starts on the start day in effect on that date: the rule
    # CP-1.1 entries, frozen lines (workweek_started_on) and the overtime
    # calculation use (TimeEntries.workweek_for, OvertimeWeek.week_start), so
    # a report week is exactly one payroll workweek.
    #
    # A change of start day leaves transition weeks that hold fewer than 7
    # dates: Sunday weeks through June 13 and Monday weeks from June 14 give a
    # week keyed Monday June 8 that holds only June 14; Monday weeks through
    # Tuesday June 9 and Sunday weeks from June 10 give week June 8 (June 8-9)
    # and week June 7 (June 10-13). Every check reads the week's dates from
    # CalendarWeek, never from start..start + 6: when it has ended, whether it
    # is in the No Work window, where it falls in order, and which payrolls
    # overlap it. Certified hours in any week within 6 days of a change are
    # blocked (29 CFR 778.301-778.302, OvertimeWeek#boundary_message), so a
    # transition week only ever gets a No Work report.
    class WeekCalendar
      def initialize(company_id)
        @rows = CompanyWorkweek.where(company_id: company_id).order(effective_on: :desc).to_a
        @weeks = {}
      end

      def week_start(date)
        row = @rows.find { |week| week.effective_on <= date && (week.ends_on.nil? || week.ends_on >= date) }
        date - ((date.wday - (row&.starts_on_weekday || 0)) % 7)
      end

      # The workweek keyed start, with the dates payroll gives it (a week's dates all fall in start..start + 6).
      def week(start)
        @weeks[start] ||= CalendarWeek.new(start: start, dates: (start..start + 6).select { |date| week_start(date) == start })
      end

      # True when some date keys to this start, so payroll can have a workweek there.
      def week_start?(start)
        week(start).dates.any?
      end

      def sort(starts)
        starts.sort_by { |start| week(start).sort_key }
      end

      # Every workweek holding a date from first_day to last_day, in date order.
      def week_starts(first_day, last_day)
        return [] if last_day < first_day

        (first_day..last_day).map { |date| week_start(date) }.uniq
      end

      # The first week that comes before start in order and hasn't ended,
      # skipping the keys in except (weeks already reported), or nil. Two
      # changes a few days apart can interleave weeks (Monday weeks through
      # June 9, Sunday weeks June 10-11, Monday weeks from June 12: week June 8
      # holds June 8-9 and 12-14, week June 7 holds June 10-11), so a week can
      # end after a week that comes later, and reports go in order. Only weeks
      # the project could report count: the known weeks (work or a report),
      # checked directly, and weeks holding a project date (window; with no
      # window, every week).
      #
      # Bounded however far ahead start is. A week that hasn't ended has its
      # first date no earlier than today - 6, and a project week has it no
      # earlier than first_day - 6 and no later than last_day, so only those
      # days are scanned, in order, stopping at the first match. From
      # max(today, first_day) on, every week the scan meets matches unless it
      # is in except, so it reads at most about 12 + 7 * |except| days.
      def earlier_unended(start, today, except: [], known: [], window: nil)
        this = week(start)
        except = except.to_set
        open = ->(other) { other < this && !other.ended?(today) && !except.include?(other.start) }
        from_known = known.map { |key| week(key) }.select(&open).min

        from = [ today - 6, window && window.first_day - 6 ].compact.max
        through = [ this.first - 1, window&.last_day ].compact.min
        seen = Set.new
        from_window = (from..through).lazy.map { |date| week(week_start(date)) }.select { |other| seen.add?(other.start) }
          .find { |other| open.call(other) && (window.nil? || window.project_week?(other)) }
        [ from_known, from_window ].compact.min
      end
    end

    # One payroll workweek: its key (start), the dates it holds, and the
    # total order every report check uses, by the first date it holds, then
    # by key. Payroll worked a week's first date before a week that comes
    # later, so its report comes first and gets the lower number (29 CFR
    # 5.5(a)(3)(ii)(A), SPEC §6 item 1). A start that holds no dates (not a
    # workweek) falls back to start..start + 6 so it still sorts.
    CalendarWeek = Data.define(:start, :dates) do
      include Comparable

      def first = dates.first || start
      def last = dates.last || start + 6
      def sort_key = [ first, start ]
      def <=>(other) = sort_key <=> other.sort_key

      # Ended once its last date is before today (Guam date).
      def ended?(today) = last < today

      # Fewer than 7 dates: a week a workweek change cut short or split.
      def partial? = dates.size < 7

      # The dates held, as ranges of consecutive days: two for a week split by
      # changes a few days apart, so overlap checks skip the gap.
      def ranges
        dates.slice_when { |previous, date| date != previous + 1 }.map { |run| run.first..run.last }
      end

      def overlaps?(from, through)
        ranges.any? { |range| (from.nil? || from <= range.last) && (through.nil? || through >= range.first) }
      end
    end

    # The weeks a No Work report can cover (SPEC §6 item 1): those holding at
    # least one date from the project's first day (its start, or its first
    # reported or worked date when earlier) to its completion date, and coming
    # before the Final report's week. idle_weeks lists them and build! checks
    # against the same rule, so every week listed can be built.
    NoWorkWindow = Data.define(:calendar, :first_day, :last_day, :final_week) do
      def include?(start)
        week = calendar.week(start)
        return false if final_week && week >= calendar.week(final_week)

        project_week?(week)
      end

      # The week holds a project date (first_day to last_day), Final aside.
      def project_week?(week)
        week.dates.any? { |date| date >= first_day && (last_day.nil? || date <= last_day) }
      end

      # The weeks in the window holding a date on or before stop, in order.
      # It scans every date include? can accept, so the two can't disagree:
      # first_day to last_day, up to stop, and with a Final report up to
      # Final's first date + 5. A week before Final has its first date before
      # Final's, and every date of a week falls within 6 days of its first, so
      # no week before Final holds a later date (an interleaved one can still
      # hold dates after Final's first, which is why the bound isn't Final's last).
      def weeks_through(stop)
        last = [ stop, last_day, final_week && calendar.week(final_week).first + 5 ].compact.min
        calendar.week_starts(first_day, last).select { |start| include?(start) }
      end
    end

    # week_ending_on is the WH-347 frame (start + 6, the report row's 7-day
    # CHECK); first_day, last_day and held_ranges are the dates the week
    # holds, which differ only for a transition week.
    Week = Data.define(:week_starting_on, :week_ending_on, :first_day, :last_day, :held_ranges, :state, :report, :message) do
      def self.for(calendar_week, state, report: nil, message: nil)
        new(calendar_week.start, calendar_week.start + 6, calendar_week.first, calendar_week.last, calendar_week.ranges, state, report, message)
      end

      def partial? = held_ranges.sum(&:count) < 7
    end

    # Every week of the project that has, or needs, a report, in order.
    # state: reported | ready | waiting | no_work_needed | not_ready |
    # blocked_correction (a correction shape a report can't show, see
    # ReportBuilder#correction_problem) | waiting_on_earlier (an earlier week
    # the project could report hasn't ended yet; it waits at most 6 days).
    #
    # Numbering (29 CFR 5.5(a)(3)(ii)(A), SPEC §6 item 1): reports are
    # numbered as they are built, and weeks buildable at the same time go in
    # order. A week that becomes reportable only after a later week's report
    # exists (late work, a setup change, a correction) is never refused: it
    # takes the next number and is marked late (late_after_report_id), as a
    # missed weekly payroll is submitted late rather than renumbered. Only a
    # week that can be built right now, or one that ends within 6 days, holds
    # a later week back; a week that can't be built (waiting on a payroll,
    # blocked on a correction) doesn't, so it can never stop the project.
    def weeks(project, today: guam_today, notices: nil)
      company_id = project.company_id
      live = CertifiedPayrollReport.where(company_id: company_id, project_id: project.id).live.index_by(&:week_starting_on)
      notices ||= correction_notices(live.values)
      final_week = live.values.find(&:final_report)&.week_starting_on
      calendar = WeekCalendar.new(company_id)
      covered = covered_weeks(project)
      candidates = covered | live.keys
      window = no_work_window(project, candidates, final_week: final_week, calendar: calendar)
      candidates |= idle_weeks(window, today: today, calendar: calendar) if project.requires_no_work_reports
      calendar.sort(candidates).filter_map do |start|
        report = live[start]
        next Week.for(calendar.week(start), "reported", report: report, message: notices[report.id]) if report

        week = open_week(project, start, today: today, final_week: final_week, calendar: calendar)
        if week && %w[ready no_work_needed].include?(week.state) &&
            (unended = calendar.earlier_unended(start, today, except: live.keys, known: candidates, window: window))
          week = Week.for(calendar.week(start), "waiting_on_earlier",
            message: "Waiting for the week of #{LongDate.call(unended.start)} to end. It comes first, so its report gets the earlier number.")
        end
        week
      end
    end

    def open_week(project, start, today:, final_week:, calendar:)
      builder = ReportBuilder.new(project: project, week_starting_on: start, calendar: calendar)
      week = calendar.week(start)
      if final_week && week > calendar.week(final_week)
        Week.for(week, "not_ready", message: "This project's Final report covers an earlier week.")
      elsif (pending = builder.pending_runs).any?
        Week.for(week, "waiting", message: "Waiting for #{pending.size == 1 ? 'a payroll' : "#{pending.size} payrolls"} to be committed.")
      elsif builder.work?
        problem = builder.correction_problem
        Week.for(week, problem ? "blocked_correction" : "ready", message: problem)
      elsif !week.ended?(today)
        Week.for(week, "not_ready", message: "The week hasn't ended yet.")
      elsif !project.requires_no_work_reports
        # No covered work left (for example its only paycheck was reversed), and the project skips idle weeks.
        nil
      elsif builder.open_runs_overlapping.any?
        Week.for(week, "waiting", message: "A payroll that covers this week isn't committed yet.")
      else
        Week.for(week, "no_work_needed")
      end
    end

    def covered_weeks(project)
      runs = FinalGate.included_runs(project.company_id).select(:id)
      line_weeks = PayrollItemCertifiedLine.where(company_id: project.company_id, project_id: project.id, pay_period_id: runs)
        .where(payroll_item_id: PayrollItem.where(company_id: project.company_id).financially_reportable.reportable.select(:id))
        .distinct.pluck(:workweek_started_on)
      # Entries count only on runs not committed yet; a committed run's work shows through its frozen lines, so a
      # paycheck reversed on its own drops out instead of leaving an empty week behind.
      entry_weeks = CertifiedPayrollTimeEntry.where(company_id: project.company_id, project_id: project.id,
        pay_period_id: FinalGate.included_runs(project.company_id).where.not(status: "committed").select(:id))
        .distinct.pluck(:workweek_started_on)
      (line_weeks | entry_weeks).sort
    end

    # The No Work window's weeks that have ended (CalendarWeek#ended?), for
    # projects that file No Work reports. A contract that completes mid-week
    # keeps its last partial week; a week holding only dates after completion
    # is not reported.
    def idle_weeks(window, today:, calendar:)
      return [] unless window

      window.weeks_through(today - 1).select { |start| calendar.week(start).ended?(today) }
    end

    def no_work_window(project, known, final_week:, calendar:)
      first_day = [ project.starts_on, known.map { |week| calendar.week(week).first }.min ].compact.min
      return unless first_day

      NoWorkWindow.new(calendar: calendar, first_day: first_day, last_day: completion_date(project), final_week: final_week)
    end

    # The date the company's work on the project ended: the subcontract's for
    # a subcontractor, otherwise the prime contract's.
    def completion_date(project)
      project.contractor_role == "subcontractor" ? project.subcontract_completed_on : project.prime_contract_completed_on
    end

    def build!(project:, week_starting_on:, actor:, final_report: false, revalidate: nil)
      week = TimeEntries.iso_date(week_starting_on)
      raise Setup::Invalid, "Choose the week to report as YYYY-MM-DD." unless week

      check_plausible_week!(project, week)
      Setup.with_open_switch!(project.company, revalidate: revalidate) do |locked, switch|
        project = lock_project!(locked, project.id)
        raise Setup::Invalid, "Restore this project before reporting on it." if project.archived?
        unless WeekCalendar.new(locked.id).week_start?(week)
          raise Setup::Invalid, "#{LongDate.call(week)} isn't the first day of this company's workweek."
        end

        check_order!(project, week)
        later = later_reports(project, week)
        if later.any? && ActiveModel::Type::Boolean.new.cast(final_report) == true
          raise Setup::Conflict, "Report #{later.first.label} covers a later week, so this one can't be the Final report."
        end
        late_after = later.max_by(&:payroll_sequence_number)
        notes = late_after ? [ late_note(week, late_after.payroll_sequence_number) ] : []
        result = ReportBuilder.new(project: project, week_starting_on: week, notes: notes).build!
        if result.no_work_performed
          check_no_work_wanted!(project, week)
          check_no_work!(project, week)
        end

        number = project.next_payroll_sequence_number
        now = Time.current
        report = CertifiedPayrollReport.new(company: locked, project: project, payroll_sequence_number: number, revision_number: 0,
          late_after_report: late_after,
          # The WH-347 frame (the row's 7-day CHECK); the dates the week holds are CalendarWeek's.
          week_starting_on: week, week_ending_on: week + 6, final_report: ActiveModel::Type::Boolean.new.cast(final_report) == true,
          status: "draft", created_by: actor, built_by: actor, built_at: now, **result_attributes(result))
        persist!(report)
        project.update!(next_payroll_sequence_number: number + 1)
        audit!(locked, actor, switch, "create", report, snapshot_sha256: report.snapshot_sha256,
          no_work_performed: report.no_work_performed, final_report: report.final_report, late_after_report_id: late_after&.id)
        report
      end
    end

    # A week that starts after today (Guam date) can be built only for
    # committed or entered certified work (a payroll processed ahead); a No
    # Work week must have ended. Checked before any lock, so a far-future
    # date is refused at once instead of scanning the calendar under the
    # project lock. build! re-checks everything under the lock.
    def check_plausible_week!(project, week)
      return if week <= guam_today || covered_weeks(project).include?(week)

      raise Setup::Invalid, "The week of #{LongDate.call(week)} hasn't started yet, and it has no certified work to report."
    end

    # The live report for the earliest week after this one, for the Final box: only the project's last week can be Final.
    def later_report(report)
      later_reports(report.project, report.week_starting_on).first
    end

    # The WH-347 note on a late report: it keeps the next number, and says which report it follows.
    def late_note(week, after_number)
      "Late report for the week of #{LongDate.call(week)}, submitted after report ##{after_number}."
    end

    # The builder for an existing report's week, with its notes and, on a
    # CP-1.8b revision, its revision block (kind and label corrections).
    def builder_for(report, project = report.project, revision: revision_block(report))
      ReportBuilder.new(project: project, week_starting_on: report.week_starting_on,
        notes: report_notes(report, revision), revision: revision)
    end

    # The WH-347 notes: the late note, then the revised note on a revision.
    def report_notes(report, revision = revision_block(report))
      notes = [ late_note_for(report) ].compact
      notes << revision_note(report.payroll_sequence_number, revision.fetch("number"), revision.fetch("kind")) if revision
      notes
    end

    def late_note_for(report)
      after = report.late_after_report
      after && late_note(report.week_starting_on, after.payroll_sequence_number)
    end

    # The "Revised" note a CP-1.8b revision carries on the form.
    def revision_note(number, revision_number, kind)
      base = "Revised report: revision #{revision_number} of payroll ##{number} replaces revision #{revision_number - 1}"
      kind == "non_money" ? "#{base}. Labels or the statement were corrected; amounts are unchanged." : "#{base}, with corrected pay."
    end

    # The snapshot's revision block (CP-1.8b), or nil: revision 0, or a
    # revision built before CP-1.8b.
    def revision_block(report)
      snapshot = report.calculation_snapshot
      block = snapshot.is_a?(Hash) ? snapshot["revision"] : nil
      block.is_a?(Hash) ? block : nil
    end

    def revision_kind(report)
      revision_block(report)&.fetch("kind", nil) || (report.revision_number.positive? ? "correction" : nil)
    end

    # Why a live report no longer shows the pay as committed now, read from
    # what the correction services wrote, or nil: a source payroll was voided,
    # a paycheck was reversed, paychecks were committed for the week since it
    # was built (a No Work report's week included), or a supplemental
    # correction was added, or reversed or voided. Says what to do for the
    # report's status.
    def correction_notice(report)
      correction_notices([ report ])[report.id]
    end

    # correction_notice for many reports at once: { report id => notice }, in
    # four queries however many reports (voided runs, reversed paychecks,
    # active supplementals, and the paychecks the weeks' frozen lines are on
    # now), so the reports page doesn't query per report.
    def correction_notices(reports)
      reports = Array(reports).select(&:live?)
      return {} if reports.empty?

      company_ids = reports.map(&:company_id).uniq
      sources = reports.to_h { |report| [ report.id, report_sources(report) ] }
      item_ids = sources.values.flat_map { |source| Array(source["payroll_item_ids"]) }.uniq
      run_ids = reports.flat_map { |report| Array(report.source_pay_period_ids) }.uniq
      voided = run_ids.empty? ? Set.new : PayPeriod.where(company_id: company_ids, id: run_ids, correction_status: "voided").pluck(:id).to_set
      reversed = if item_ids.empty?
        Set.new
      else
        PayrollItem.where(company_id: company_ids, id: item_ids).where.not(payroll_reversed_at: nil).pluck(:id).to_set
      end
      supplementals = active_supplementals(company_ids, item_ids)
      current = current_week_items(reports)

      reports.to_h do |report|
        source = sources.fetch(report.id)
        items = Array(source["payroll_item_ids"])
        shown = Array(source["correction_payroll_item_ids"]).sort
        active = items.flat_map { |id| supplementals.fetch(id, []) }.sort
        now = current.fetch([ report.project_id, report.week_starting_on ], [])
        reason = if Array(report.source_pay_period_ids).any? { |id| voided.include?(id) }
          "A payroll on this report was voided."
        elsif items.any? { |id| reversed.include?(id) }
          "A paycheck on this report was reversed."
        elsif (now - items).any?
          report.no_work_performed ? "Certified hours were committed for this week after this No Work report was built." :
            "Paychecks were committed for this week that the report doesn't show."
        elsif (active - shown).any?
          "A paycheck on this report has a supplemental correction the report doesn't show."
        elsif (shown - active).any?
          "A supplemental correction on this report was reversed or voided."
        end
        [ report.id, reason && "#{reason} #{correction_step(report)}" ]
      end.compact
    end

    def correction_step(report)
      case report.status
      when "draft" then "Rebuild it from payroll."
      when "ready_for_signature" then "Reopen it and rebuild it."
      else "Build a pay correction revision once the corrected pay is committed."
      end
    end

    def report_sources(report)
      snapshot = report.calculation_snapshot
      snapshot.is_a?(Hash) && snapshot["sources"].is_a?(Hash) ? snapshot["sources"] : {}
    end

    # { original paycheck id => its active supplementals' ids }: committed,
    # not reversed, on an included run (ReportBuilder#corrections).
    def active_supplementals(company_ids, item_ids)
      return {} if item_ids.empty?

      PayrollItem.where(company_id: company_ids, correction_for_payroll_item_id: item_ids).financially_reportable.reportable
        .where(pay_period_id: committed_included_runs(company_ids))
        .pluck(:correction_for_payroll_item_id, :id).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    end

    # { [project id, week] => the paychecks the week's frozen lines are on now }, as ReportBuilder#lines reads them.
    def current_week_items(reports)
      company_ids = reports.map(&:company_id).uniq
      wanted = reports.to_set { |report| [ report.project_id, report.week_starting_on ] }
      PayrollItemCertifiedLine.where(company_id: company_ids, project_id: wanted.map(&:first).uniq,
        workweek_started_on: wanted.map(&:last).uniq)
        .where(pay_period_id: committed_included_runs(company_ids))
        .where(payroll_item_id: PayrollItem.where(company_id: company_ids).financially_reportable.reportable.select(:id))
        .distinct.pluck(:project_id, :workweek_started_on, :payroll_item_id)
        .select { |project_id, week, _| wanted.include?([ project_id, week ]) }
        .group_by { |project_id, week, _| [ project_id, week ] }.transform_values { |rows| rows.map(&:last).uniq }
    end

    def committed_included_runs(company_ids)
      company_ids.map { |company_id| FinalGate.included_runs(company_id).where(status: "committed").select(:id) }
        .reduce { |scope, other| PayPeriod.where(id: scope).or(PayPeriod.where(id: other)) }
    end

    # Rebuild a draft from the committed data as it is now. Unchanged data
    # leaves the report as it was. A CP-1.8b revision keeps its kind's rule: a
    # non-money revision whose amounts or paychecks moved, or a pay correction
    # whose amounts and paychecks are back to the replaced revision's (its
    # supplemental voided), is refused, and convert_to switches the kind
    # instead. A conversion is bound to what the operator reviewed: the
    # report's version and the digest the rebuild would give
    # (conversion_sha256: money and record), so a change to the draft or the
    # payroll since then refuses it.
    def rebuild!(report:, actor:, convert_to: nil, expected_version: nil, expected_conversion_sha256: nil, revalidate: nil)
      convert_to = convert_to.to_s.presence
      raise Setup::Invalid, "Choose a pay correction or a label or statement revision." if convert_to && !REVISION_KINDS.include?(convert_to)
      if convert_to && (expected_version.blank? || expected_conversion_sha256.blank?)
        raise Setup::Invalid, "Reload the report and try again."
      end

      with_report!(report, revalidate: revalidate) do |locked, switch, project, report|
        check_version!(report, expected_version)
        raise Setup::Conflict, "Only a draft report can be rebuilt. Reopen it first." unless report.draft?

        revision = revision_block(report)
        result = builder_for(report, project, revision: revision).build!
        unchanged = revision && same_as_replaced?(report, revision, result.snapshot)
        if convert_to
          raise Setup::Conflict, "Only a revision can change between a pay correction and a label or statement revision." unless revision
          raise Setup::Conflict, "This revision is already #{KIND_NAMES.fetch(convert_to)}." if revision["kind"] == convert_to
          if conversion_sha256(result.snapshot, report.company_id) != expected_conversion_sha256
            raise Setup::Conflict, "Payroll for this week changed since you opened the report. Review it again."
          end
          if convert_to == "correction" && unchanged
            raise Setup::Conflict, "Amounts and paychecks on this report match the revision it replaces, so there's no pay correction to make."
          end
          if convert_to == "non_money" && !unchanged
            raise Setup::Conflict, "Amounts or paychecks on this report differ from the revision it replaces, so it can't be a label or " \
              "statement revision."
          end

          revision = revision.merge("kind" => convert_to)
          result = builder_for(report, project, revision: revision).build!
        elsif revision && revision["kind"] == "non_money" && !unchanged
          raise Setup::Conflict, "Amounts or paychecks on this report changed since the revision it replaces, so it can't stay a " \
            "label or statement revision. Rebuild it as a pay correction instead."
        elsif revision && revision["kind"] == "correction" && unchanged
          raise Setup::Conflict, "Amounts and paychecks on this report are back to the revision it replaces (a correction was voided), " \
            "so it can't stay a pay correction. Rebuild it as a label or statement revision instead."
        end
        # An already-numbered draft whose payroll was voided may become No Work; it keeps its number.
        check_no_work!(project, report.week_starting_on) if result.no_work_performed && !report.no_work_performed
        before = report.snapshot_sha256
        next report if before == result.snapshot_sha256

        report.assign_attributes(result_attributes(result).merge(built_at: Time.current, built_by: actor))
        persist!(report)
        audit!(locked, actor, switch, "rebuild", report, before_snapshot_sha256: before, after_snapshot_sha256: report.snapshot_sha256,
          **(convert_to ? { converted_to: convert_to } : {}))
        report
      end
    end

    KIND_NAMES = { "correction" => "a pay correction", "non_money" => "a label or statement revision" }.freeze

    # The digest a rebuild of a stale revision draft would give now (money and
    # record), or nil: what the page sends back to convert it (rebuild!'s
    # convert_to).
    # Only when the conversion would succeed: a non-money draft whose amounts
    # or record moved, or a pay correction draft back to the replaced
    # revision's. A draft that is stale but stays its kind (a second
    # supplemental on a pay correction, a header change on a label revision)
    # just rebuilds, so nothing is offered. fresh: a build already made.
    def pending_conversion_sha256(report, fresh = nil)
      revision = revision_block(report)
      return unless report.draft? && revision

      fresh ||= builder_for(report).build!
      return if fresh.snapshot_sha256 == report.snapshot_sha256

      unchanged = same_as_replaced?(report, revision, fresh.snapshot)
      legal = (revision["kind"] == "non_money" && !unchanged) || (revision["kind"] == "correction" && unchanged)
      legal ? conversion_sha256(fresh.snapshot, report.company_id) : nil
    rescue ReportBuilder::NotReady, Setup::Conflict
      nil
    end

    # freshness and pending_conversion_sha256 from one build, for the report page.
    def detail_state(report)
      return { stale: false, conversion_sha256: nil } unless report.live?

      fresh = builder_for(report).build!
      stale = fresh.snapshot_sha256 != report.snapshot_sha256
      { stale: stale, conversion_sha256: stale ? pending_conversion_sha256(report, fresh) : nil }
    rescue ReportBuilder::NotReady => error
      { stale: true, message: error.message, conversion_sha256: nil }
    end

    # The WD references the report's frozen lines carry, before any label
    # correction; for a No Work report, those in effect that week.
    def source_wd_references(report, project = report.project)
      line_ids = Array(report.calculation_snapshot.is_a?(Hash) ? report.calculation_snapshot.dig("sources", "line_ids") : nil)
      if line_ids.any?
        PayrollItemCertifiedLine.where(company_id: report.company_id, id: line_ids).flat_map { |line| ReportBuilder.line_references(line) }.uniq
      else
        ReportBuilder.new(project: project, week_starting_on: report.week_starting_on).references_in_effect
      end
    end

    def mark_ready!(report:, actor:, expected_version: nil, revalidate: nil)
      with_report!(report, revalidate: revalidate) do |locked, switch, project, report|
        check_version!(report, expected_version)
        raise Setup::Conflict, "Only a draft report can be marked ready for signature." unless report.draft?

        fresh = builder_for(report, project).build!
        unless fresh.snapshot_sha256 == report.snapshot_sha256
          raise Setup::Conflict, "Payroll data for this week changed since the report was built. Rebuild it, check it, then mark it ready."
        end
        check_no_work!(project, report.week_starting_on) if report.no_work_performed

        report.assign_attributes(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
        persist!(report)
        audit!(locked, actor, switch, "mark_ready", report)
        report
      end
    end

    def reopen!(report:, actor:, expected_version: nil, revalidate: nil)
      with_report!(report, revalidate: revalidate) do |locked, switch, _project, report|
        check_version!(report, expected_version)
        raise Setup::Conflict, "Only a report waiting for signature can be reopened." unless report.status == "ready_for_signature"

        report.assign_attributes(status: "draft", ready_at: nil, ready_by: nil)
        persist!(report)
        audit!(locked, actor, switch, "reopen", report)
        report
      end
    end

    # The Final box (WH-347 header): only the project's latest report can
    # carry it, and only while it is a draft.
    def set_final!(report:, final_report:, actor:, expected_version: nil, revalidate: nil)
      final = ActiveModel::Type::Boolean.new.cast(final_report) == true
      with_report!(report, revalidate: revalidate) do |locked, switch, project, report|
        check_version!(report, expected_version)
        raise Setup::Conflict, "Only a draft report can change its Final box." unless report.draft?
        next report if report.final_report == final

        later = later_reports(project, report.week_starting_on).first
        raise Setup::Conflict, "Report #{later.label} covers a later week, so this one can't be the Final report." if final && later

        report.final_report = final
        persist!(report)
        audit!(locked, actor, switch, "set_final", report, final_report: final)
        report
      end
    end

    # A signed or submitted report changes only by a new revision (see the
    # module comment for the two kinds). labels: a non_money revision's label
    # corrections (RevisionLabels.normalize!). Earlier revisions' label
    # corrections carry forward to every later revision.
    def revise!(report:, reason:, actor:, kind: "correction", labels: nil, expected_version: nil, revalidate: nil)
      reason = reason.to_s.strip
      kind = kind.to_s.presence || "correction"
      raise Setup::Invalid, "Say why the report is being revised." if reason.blank?
      raise Setup::Invalid, "Keep the reason under 500 characters." if reason.length > 500
      raise Setup::Invalid, "Choose a pay correction or a label or statement revision." unless REVISION_KINDS.include?(kind)
      if kind == "correction" && RevisionLabels.any_input?(labels)
        raise Setup::Invalid, "Labels change in a label or statement revision, not a pay correction."
      end

      with_report!(report, revalidate: revalidate) do |locked, switch, project, report|
        check_version!(report, expected_version)
        unless %w[signed submitted].include?(report.status)
          raise Setup::Conflict, "Only a signed or submitted report is revised. Rebuild a draft instead."
        end

        # Checked first, so an unreadable snapshot refuses before labels read it. The report being revised is the replaced revision: its digests, recomputed, or a refusal if they can't be.
        prior = digests!(report.calculation_snapshot, report.company_id)
        prior_labels = RevisionLabels.stored(revision_block(report))
        edits = if kind == "non_money"
          RevisionLabels.normalize!(labels, report, source_references: source_wd_references(report, project))
        else
          RevisionLabels.empty
        end
        block = { "kind" => kind, "number" => report.revision_number + 1, "replaces_report_id" => report.id,
                  "replaces_snapshot_sha256" => report.snapshot_sha256, "replaces_money_sha256" => prior.fetch(:money),
                  "replaces_record_sha256" => prior.fetch(:record), "labels" => RevisionLabels.merge(prior_labels, edits) }
        result = ReportBuilder.new(project: project, week_starting_on: report.week_starting_on,
          notes: [ late_note_for(report), revision_note(report.payroll_sequence_number, block["number"], kind) ].compact,
          revision: block).build!
        fresh = digests!(result.snapshot, report.company_id)
        unchanged = fresh == prior
        raise Setup::Conflict, AMOUNTS_CHANGED if kind == "non_money" && !unchanged
        raise Setup::Conflict, AMOUNTS_UNCHANGED if kind == "correction" && unchanged

        check_no_work!(project, report.week_starting_on) if result.no_work_performed
        report.update!(status: "superseded")
        now = Time.current
        revision = CertifiedPayrollReport.new(company: locked, project: project, payroll_sequence_number: report.payroll_sequence_number,
          revision_number: report.revision_number + 1, revision_reason: reason, supersedes_report: report,
          late_after_report_id: report.late_after_report_id,
          week_starting_on: report.week_starting_on, week_ending_on: report.week_ending_on, final_report: report.final_report,
          status: "draft", created_by: actor, built_by: actor, built_at: now, **result_attributes(result))
        persist!(revision)
        audit!(locked, actor, switch, "revise", revision, supersedes_report_id: report.id, reason: reason, kind: kind,
          label_changes: RevisionLabels.count(edits), before_snapshot_sha256: report.snapshot_sha256,
          after_snapshot_sha256: revision.snapshot_sha256, before_money_sha256: prior.fetch(:money), after_money_sha256: fresh.fetch(:money),
          before_record_sha256: prior.fetch(:record), after_record_sha256: fresh.fetch(:record),
          **correction_changes(report.calculation_snapshot, result.snapshot))
        revision
      end
    end

    SNAPSHOT_UNREADABLE = "This report's saved figures can't be read. Ask support to review the report."
    LINES_MISSING = "The frozen payroll lines for this report can't be found. Ask support to review the report."
    REPLACED_MISSING = "The revision this one replaces can't be found. Ask support to review the report."

    # The money digest of a snapshot, recomputed from its own rows and
    # workers with the current formula (ReportBuilder.money_digest), never
    # read from the stored tie_out: a report built before the formula last
    # changed keeps its old digest, and comparing it with a fresh one would
    # refuse a label revision and allow an empty pay correction. Every digest
    # here fails closed: what can't be read is refused, never compared as nil.
    def money_sha256(snapshot)
      check_snapshot!(snapshot)
      ReportBuilder.money_digest(snapshot["rows"], snapshot["workers"])
    end

    # The record behind a snapshot: the runs, paychecks, supplementals and
    # frozen lines it read (sources, in canonical form) and the digest of
    # those lines, recomputed from the frozen line records (which can't change
    # once committed) rather than read from the stored tie_out. Every line it
    # names must still be there.
    def record_sha256(snapshot, company_id)
      check_snapshot!(snapshot)
      sources = snapshot["sources"]
      line_ids = Array(sources["line_ids"]).uniq
      lines = line_ids.empty? ? [] : PayrollItemCertifiedLine.where(company_id: company_id, id: line_ids).to_a
      raise Setup::Conflict, LINES_MISSING unless lines.size == line_ids.size

      ReportBuilder.digest("lines" => ReportBuilder.lines_digest(lines), "sources" => ReportBuilder.canonical(sources))
    end

    def digests!(snapshot, company_id)
      { money: money_sha256(snapshot), record: record_sha256(snapshot, company_id) }
    end

    def check_snapshot!(snapshot)
      raise Setup::Conflict, SNAPSHOT_UNREADABLE unless snapshot.is_a?(Hash) && snapshot["sources"].is_a?(Hash)
    end

    def conversion_sha256(snapshot, company_id)
      digests = digests!(snapshot, company_id)
      ReportBuilder.digest("money" => digests.fetch(:money), "record" => digests.fetch(:record))
    end

    # Whether a revision draft's fresh snapshot is exactly what the revision
    # it replaces showed: the same money and the same record, both recomputed.
    # The digests stored in the revision block are evidence only.
    def same_as_replaced?(report, revision, snapshot)
      digests!(snapshot, report.company_id) == digests!(replaced_snapshot!(report, revision), report.company_id)
    end

    # The replaced revision's snapshot, found by the draft's own
    # supersedes_report_id (which can't change) within its company and
    # project; the revision block must agree with it.
    def replaced_snapshot!(report, revision)
      id = report.supersedes_report_id
      named = revision["replaces_report_id"]
      raise Setup::Conflict, REPLACED_MISSING if id.nil? || (!named.nil? && named != id)

      replaced = CertifiedPayrollReport.find_by(company_id: report.company_id, project_id: report.project_id, id: id)
      raise Setup::Conflict, REPLACED_MISSING unless replaced&.calculation_snapshot.is_a?(Hash)

      replaced.calculation_snapshot
    end

    # Which paychecks a correction revision dropped, added or restated with
    # supplemental corrections, by id (audit evidence; no worker data).
    def correction_changes(before, after)
      old_sources = before.fetch("sources", {})
      new_sources = after.fetch("sources", {})
      old_items = Array(old_sources["payroll_item_ids"])
      new_items = Array(new_sources["payroll_item_ids"])
      { removed_payroll_item_ids: old_items - new_items, added_payroll_item_ids: new_items - old_items,
        correction_payroll_item_ids: Array(new_sources["correction_payroll_item_ids"]) }
    end

    # The digest a rebuild would give now, or the reason it can't be built.
    def freshness(report)
      return { stale: false } unless report.live?

      fresh = builder_for(report).build!
      { stale: fresh.snapshot_sha256 != report.snapshot_sha256 }
    rescue ReportBuilder::NotReady => error
      { stale: true, message: error.message }
    end

    def live_reports(project)
      CertifiedPayrollReport.where(company_id: project.company_id, project_id: project.id).live
    end

    # Live reports for weeks that come after this one (CalendarWeek order), earliest first.
    def later_reports(project, week)
      calendar = WeekCalendar.new(project.company_id)
      this = calendar.week(week)
      live_reports(project).to_a.select { |report| calendar.week(report.week_starting_on) > this }
        .sort_by { |report| calendar.week(report.week_starting_on) }
    end

    def check_order!(project, week)
      live = live_reports(project)
      if (existing = live.find_by(week_starting_on: week))
        raise Setup::Conflict, "Report #{existing.label} already covers this week. Rebuild or revise it instead."
      end
      calendar = WeekCalendar.new(project.company_id)
      this = calendar.week(week)
      final = live.find_by(final_report: true)
      if final && this > calendar.week(final.week_starting_on)
        raise Setup::Conflict, "Report #{final.label} is this project's Final report, so no later week can be reported."
      end
      # A later week's report never refuses this one: it is built late (see weeks). The refusals below are
      # temporary: an earlier week ends within 6 days, or can be built right now.
      known = covered_weeks(project) | live.pluck(:week_starting_on)
      # Weeks with work or a report, and weeks holding a project date, whether or not the project files No Work
      # (work can still be entered there).
      window = no_work_window(project, known, final_week: nil, calendar: calendar)
      if (unended = calendar.earlier_unended(week, guam_today, except: live.pluck(:week_starting_on), known: known, window: window))
        raise Setup::Conflict, "The week of #{LongDate.call(unended.start)} comes first and hasn't ended yet. Report it first, " \
          "so report numbers stay in week order."
      end
      earlier = weeks(project).find do |entry|
        calendar.week(entry.week_starting_on) < this && %w[ready no_work_needed].include?(entry.state)
      end
      return unless earlier

      raise Setup::Conflict, "Report the week of #{LongDate.call(earlier.week_starting_on)} first, so report numbers stay in week order."
    end

    # The report as the operator last saw it (CertifiedPayrollReport#version):
    # a ready, reopen, Final or revise request names it, and any change since
    # (a rebuild, another person's action) refuses the request.
    def check_version!(report, expected_version)
      return if expected_version.nil? || expected_version.to_s == report.version

      raise Setup::Conflict, "This report changed since you opened it. Review it again."
    end

    # Setup fields that move the weeks a project must report.
    WINDOW_ATTRIBUTES = %w[requires_no_work_reports starts_on prime_contract_completed_on subcontract_completed_on contractor_role].freeze

    # The weeks a project change makes reportable before the latest live
    # report: they will be built as late reports (see weeks). Called by
    # Setup.update_project! with the change assigned but not saved; the
    # change is never refused for them (refusing could leave a real earlier
    # start or a missed No Work week unreportable), and the audit log records
    # them. Weeks are compared as of the later of today and the latest
    # report's first date + 7 (at most two weeks ahead), when every week
    # before it has ended, so a week that hasn't ended yet still counts.
    def weeks_made_late(project)
      return [] unless WINDOW_ATTRIBUTES.any? { |attribute| project.will_save_change_to_attribute?(attribute) }

      calendar = WeekCalendar.new(project.company_id)
      latest = live_reports(project).to_a.max_by { |report| calendar.week(report.week_starting_on) }
      return [] unless latest

      # Capped at two weeks ahead: a report built ahead for a far-future week would otherwise list every No Work
      # week up to it; weeks further out than that haven't been revealed yet, and become late reports when they end.
      today = [ guam_today, [ calendar.week(latest.week_starting_on).first + 7, guam_today + 14 ].min ].max
      saved = CertifiedPayrollProject.find(project.id)
      calendar.sort(required_before(project, latest.week_starting_on, today) - required_before(saved, latest.week_starting_on, today))
    end

    def required_before(project, week, today)
      calendar = WeekCalendar.new(project.company_id)
      this = calendar.week(week)
      weeks(project, today: today).select { |entry| calendar.week(entry.week_starting_on) < this && %w[reported not_ready].exclude?(entry.state) }
        .map(&:week_starting_on)
    end

    # A new No Work report is numbered for good, so it is built only when the
    # project files them (SPEC §6 item 1) and the week is within the project's
    # dates.
    def check_no_work_wanted!(project, week)
      unless project.requires_no_work_reports
        raise Setup::Conflict, "#{project.code} has no certified work in the week of #{LongDate.call(week)}, and it doesn't file " \
          "No Work reports, so there is nothing to report."
      end

      live = live_reports(project)
      known = covered_weeks(project) | live.pluck(:week_starting_on)
      window = no_work_window(project, known, final_week: live.find_by(final_report: true)&.week_starting_on,
        calendar: WeekCalendar.new(project.company_id))
      return if window&.include?(week)

      raise Setup::Conflict, "The week of #{LongDate.call(week)} is outside #{project.code}'s dates, so it gets no No Work report."
    end

    def check_no_work!(project, week)
      unless WeekCalendar.new(project.company_id).week(week).ended?(guam_today)
        raise Setup::Conflict, "The week of #{LongDate.call(week)} hasn't ended yet."
      end

      open = ReportBuilder.new(project: project, week_starting_on: week).open_runs_overlapping
      return if open.empty?

      raise Setup::Conflict, "A payroll that covers the week of #{LongDate.call(week)} isn't committed yet, so it can't be reported as " \
        "No Work. Commit it first."
    end

    def result_attributes(result)
      { pay_period_id: result.pay_period_id, source_pay_period_ids: result.source_pay_period_ids,
        no_work_performed: result.no_work_performed, wd_references_snapshot: result.wd_references,
        calculation_snapshot: result.snapshot, snapshot_sha256: result.snapshot_sha256 }
    end

    def with_report!(report, revalidate:)
      Setup.with_open_switch!(report.company, revalidate: revalidate) do |locked, switch|
        project = lock_project!(locked, report.project_id)
        report = CertifiedPayrollReport.where(company_id: locked.id, project_id: project.id).lock.find(report.id)
        yield locked, switch, project, report
      end
    end

    def lock_project!(company, project_id)
      CertifiedPayrollProject.where(company_id: company.id).lock.find(project_id)
    end

    def persist!(report)
      Setup.persist!(report)
    rescue Setup::Conflict => error
      raise unless error.message.start_with?("Another record")

      raise Setup::Conflict, "Another report already uses that number or week. Reload and try again."
    end

    def audit!(company, actor, switch, action, report, **metadata)
      Setup.audit_record!(company, actor, switch, "#{AUDIT_PREFIX}##{action}", report,
        metadata.merge(project_id: report.project_id, payroll_sequence_number: report.payroll_sequence_number,
          revision_number: report.revision_number, week_starting_on: report.week_starting_on.iso8601, status: report.status),
        subject: "#{report.project.code} #{report.label}")
    end
  end
end
