# frozen_string_literal: true

require "digest"

module Timekeeping
  # Preview-only internal source adapter for the existing Payroll Hours
  # Worksheet. Reads (GET, persist: false) or projects (POST, persist: true)
  # approved native timekeeping days onto DailyTimeRecord
  # (`ledger_key: "native_clock"`, `source: "native_clock"`) and returns an
  # immutable revision manifest with day-level policy traces.
  #
  # Invariants:
  # - Single atomic transaction holding canonical fences throughout:
  #   Organization (FOR SHARE) -> Company (FOR SHARE) ->
  #   ModuleSwitch.with_open! (FOR SHARE) -> Employees (FOR SHARE, ordered by id) ->
  #   User & CompanyAssignment & Reviewer grants (FOR SHARE) ->
  #   TimekeepingClockSubjects (FOR UPDATE when persist: true, FOR SHARE when read-only,
  #   ordered by id).
  # - Strictly non-payable: never mutates PayrollItem, PayrollTimeAllocation,
  #   PayPeriod, partner connectors, exports, or payment paths.
  # - Read-only GET (persist: false) never mutates DailyTimeRecord.
  # - Fails closed on incomplete/unconfirmed workweek or rate context without
  #   leaking hidden out-of-scope shift counts or durations.
  class NativeHoursWorksheetPreview
    ADAPTER_KEY = "native_clock_preview"
    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY
    CONTROLLER_PATH = Timekeeping::NativeDayProjection::CONTROLLER_PATH
    MANIFEST_VERSION = 5

    def initialize(projection: Timekeeping::NativeDayProjection.new)
      @projection = projection
    end

    def preview(
      company:,
      actor:,
      pay_period_id:,
      employee_id: nil,
      persist: false,
      request_method: "GET",
      action_name: "show",
      now: Time.current.floor(6)
    )
      raise Timekeeping::ShiftReview::ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      parsed_pay_period_id = parse_required_positive_id!(pay_period_id, "invalid_pay_period_id", "Supply a valid pay period ID.")
      parsed_employee_id = parse_optional_positive_id!(employee_id, "invalid_employee_id", "Supply a valid employee ID.")

      @company_workweek_cache = {}
      @employee_work_profile_cache = {}
      @employee_work_profiles_by_employee_id = nil

      Timekeeping::NativeDayProjection.with_locked_preview_company(company) do |locked_organization, locked_company, activation|
        pay_period = PayPeriod.where(company_id: locked_company.id).find_by(id: parsed_pay_period_id)
        unless pay_period
          raise Timekeeping::ShiftReview::NotFoundError.new(
            "pay_period_not_found",
            "Pay period was not found."
          )
        end

        expanded_start = workweek_start_for(locked_company.id, pay_period.start_date)
        expanded_end = workweek_start_for(locked_company.id, pay_period.end_date) + 6.days
        window_start, = Timekeeping::PolicyEvaluator.guam_day_bounds(expanded_start - 2.days)
        _, window_end = Timekeeping::PolicyEvaluator.guam_day_bounds(expanded_end + 2.days)

        subjects_scope = TimekeepingClockSubject.where(company_id: locked_company.id)
          .where.not(employee_id: nil)
        subjects_scope = subjects_scope.where(employee_id: parsed_employee_id) if parsed_employee_id.present?

        probed_pairs = TimekeepingShift.not_undone.where(
          company_id: locked_company.id,
          clock_subject_id: subjects_scope.select(:id)
        ).overlapping_raw_or_effective_interval(window_start, window_end)
          .joins(:clock_subject)
          .distinct
          .pluck(:clock_subject_id, "timekeeping_clock_subjects.employee_id")

        existing_records_scope = DailyTimeRecord.current.where(
          company_id: locked_company.id,
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          work_date: expanded_start..expanded_end
        )
        existing_records_scope = existing_records_scope.where(employee_id: parsed_employee_id) if parsed_employee_id.present?
        existing_pairs = subjects_scope.where(employee_id: existing_records_scope.select(:employee_id))
          .pluck(:id, :employee_id)

        all_pairs = (probed_pairs + existing_pairs).uniq
        probed_subject_ids = all_pairs.map(&:first).compact.uniq.sort
        probed_employee_ids = all_pairs.map(&:last).compact.uniq.sort

        # Canonical lock order: Employee (ascending id) BEFORE User/auth and TimekeepingClockSubject.
        locked_employees = if probed_employee_ids.any?
          Employee.where(company_id: locked_company.id, id: probed_employee_ids)
            .order(:id)
            .lock("FOR SHARE")
            .preload(:employee_wage_rates, :employee_wage_rate_versions, :employee_compensation_changes)
            .to_a
        else
          []
        end
        employees_by_id = locked_employees.index_by(&:id)
        @employee_work_profiles_by_employee_id = if probed_employee_ids.any?
          EmployeeWorkProfile.where(employee_id: probed_employee_ids)
            .order(effective_on: :desc)
            .group_by(&:employee_id)
        else
          {}
        end

        _fresh_actor, assigned_group_ids = Timekeeping::NativeDayProjection.authorize_preview_actor!(
          organization: locked_organization,
          company: locked_company,
          actor: actor,
          request_method: request_method,
          action_name: action_name
        )

        # After authorization, so an unauthorized caller never learns the
        # fence state, and so the fence row (FOR SHARE) is taken after the
        # User lock: the same User -> Fence order the handshake transitions use.
        # Read-only previews too (persist: false is what NativePayApply uses),
        # so a legacy or boundary-spanning period never reaches pay.
        block = Timekeeping::PeriodOwnershipFence.native_period_block(pay_period: pay_period)
        raise Timekeeping::ShiftReview::ConflictError.new(block.code, block.message, details: block.details) if block

        # Set only when the clock change splits a workweek this payroll pays
        # days in; the old clock's hours are read once, when a worker needs them.
        @old_clock_span = Timekeeping::Cutover::SpanningWorkweekEvidence.span_for_run(pay_period, company: locked_company)

        locked_subjects = if probed_subject_ids.any?
          TimekeepingClockSubject.where(company_id: locked_company.id, id: probed_subject_ids)
            .order(:id)
            .lock(persist ? "FOR UPDATE" : "FOR SHARE")
            .to_a
        else
          []
        end

        employee_rows = []
        manifest_revisions = []
        manifest_boundary_revisions = []
        manifest_pending_days = []
        manifest_held_days = []
        manifest_employee_evidence = []

        locked_subjects.each do |subject|
          next if subject.employee_id.blank?

          employee = employees_by_id[subject.employee_id]
          unless employee
            raise Timekeeping::ShiftReview::ConflictError.new(
              "clock_subject_changed",
              "Clock subject assignment changed; retry preview."
            )
          end

          result = @projection.project_locked_subject!(
            company: locked_company,
            activation: activation,
            subject: subject,
            employee: employee,
            range: expanded_start..expanded_end,
            assigned_group_ids: assigned_group_ids,
            persist: persist,
            now: now
          )
          next unless result.employee_id

          row = build_employee_preview_row(
            company: locked_company,
            employee: employee,
            pay_period: pay_period,
            projected_days: result.projected_days,
            held_days: result.held_days,
            inaccessible_dates: result.inaccessible_dates,
            now: now
          )
          next unless row

          employee_rows << row[:payload]
          manifest_revisions.concat(row[:manifest_revisions])
          manifest_boundary_revisions.concat(row[:manifest_boundary_revisions])
          manifest_pending_days.concat(row[:manifest_pending_days])
          manifest_held_days.concat(row[:manifest_held_days])
          manifest_employee_evidence << row[:manifest_employee_evidence]
        end

        employee_rows.sort_by! { |r| [ r["employee_name"].downcase, r["employee_id"] ] }
        manifest_revisions.sort_by! { |r| [ r["employee_id"], r["work_date"], r["daily_time_record_id"] ] }
        manifest_boundary_revisions.sort_by! { |r| [ r["employee_id"], r["work_date"] ] }
        manifest_pending_days.sort_by! { |r| [ r["employee_id"], r["work_date"] ] }
        manifest_held_days.sort_by! { |r| [ r["employee_id"], r["work_date"] ] }
        manifest_employee_evidence.sort_by! { |r| r["employee_id"] }

        manifest_digest = Digest::SHA256.hexdigest(JSON.generate({
          adapter_key: ADAPTER_KEY,
          manifest_version: MANIFEST_VERSION,
          company_id: locked_company.id,
          pay_period_id: pay_period.id,
          pay_period_start_date: pay_period.start_date.iso8601,
          pay_period_end_date: pay_period.end_date.iso8601,
          employee_id_filter: parsed_employee_id,
          daily_time_record_revisions: manifest_revisions,
          boundary_workweek_revisions: manifest_boundary_revisions,
          pending_projection_days: manifest_pending_days,
          held_days: manifest_held_days,
          employees_evidence: manifest_employee_evidence
        }))

        {
          "adapter_key" => ADAPTER_KEY,
          "preview_only" => true,
          "payable" => false,
          "authority_level" => "preview_only",
          "demo_only" => locked_company.demo?,
          "persisted" => persist,
          "company_id" => locked_company.id,
          "pay_period_id" => pay_period.id,
          "pay_period_start_date" => pay_period.start_date.iso8601,
          "pay_period_end_date" => pay_period.end_date.iso8601,
          "timezone" => PayrollBusinessClock::TIME_ZONE,
          # Presentation only (p1.08 B5, memo 4.3): how the worksheet labels
          # paid meals. break_summary always keeps on_duty_meal_seconds and
          # paid_meal_seconds apart, and it never changes pay or the manifest.
          "meal_pay_reporting_mode" => Timekeeping::PolicySettings.for(locked_company).meal_pay_reporting_mode,
          "manifest" => {
            "manifest_version" => MANIFEST_VERSION,
            "manifest_digest" => manifest_digest,
            "projected_day_count" => manifest_revisions.length,
            "pending_projection_day_count" => manifest_pending_days.length,
            "held_day_count" => manifest_held_days.length,
            "difference_count" => employee_rows.sum { |row| Array(row["differences"]).length },
            "daily_time_record_revisions" => manifest_revisions,
            "boundary_workweek_revisions" => manifest_boundary_revisions,
            "pending_projection_days" => manifest_pending_days,
            "held_days" => manifest_held_days,
            "generated_at" => now.utc.iso8601(6)
          },
          "employees" => employee_rows
        }.merge(old_clock_payload)
      end
    ensure
      @old_clock_span = nil
      @old_clock_evidence = nil
      @company_workweek_cache = nil
      @employee_work_profile_cache = nil
      @employee_work_profiles_by_employee_id = nil
      @category_rate_matchers = nil
      @rate_shifts_by_id = nil
      @work_categories = nil
    end

    private

    OLD_CLOCK_NOT_FINAL = "old_clock_hours_not_final"
    OLD_CLOCK_UNSETTLED = "old_clock_hours_unsettled"

    def old_clock_evidence(company_id)
      @old_clock_evidence ||= Timekeeping::Cutover::SpanningWorkweekEvidence.new(company_id: company_id, span: @old_clock_span).call
    end

    # Whether the old clock's hours for the split workweek are final, for the
    # screen and for apply. Absent unless some worker on this payroll needs them.
    def old_clock_payload
      return {} unless @old_clock_span && @old_clock_evidence

      final = @old_clock_evidence[:authoritative]
      { "old_clock_hours" => {
        "status" => final ? "final" : "not_final",
        "reason" => @old_clock_evidence[:reason],
        "message" => @old_clock_evidence[:message],
        "from" => @old_clock_span.starts_on.iso8601,
        "to" => @old_clock_span.prior_ends_on.iso8601
      } }
    end

    # The split workweek's old-clock side for one worker: day entries that count
    # toward the week's overtime and its weighted rate but are never paid here,
    # or why they can't be read. Nil when the worker has no overtime to work out
    # in that week (no Payroll time in it, a contractor, or an exempt worker).
    def old_clock_week(company:, employee:, projected_days:)
      needs_hours = @old_clock_span.native_dates.any? do |date|
        entry = projected_days[date]
        entry && entry[:exact_seconds].positive? && entry[:work_profile_exempt] != true &&
          !contractor_profile?(employee_work_profile_for(employee.id, date))
      end
      return unless needs_hours

      evidence = old_clock_evidence(company.id)
      unless evidence[:authoritative]
        return { reason: OLD_CLOCK_NOT_FINAL, message: evidence[:message], entries: [],
          facts: Timekeeping::Cutover::SpanningWorkweekEvidence.facts(evidence, employee.id) }
      end

      hours = Timekeeping::Cutover::SpanningWorkweekEvidence.for_employee(evidence, employee.id)
      summary = {
        reason: (OLD_CLOCK_UNSETTLED if hours[:problem]), message: hours[:problem_message], entries: [],
        facts: Timekeeping::Cutover::SpanningWorkweekEvidence.facts(evidence, employee.id)
      }
      return summary if hours[:problem]

      total = format("%.2f", hours[:total_hours])
      note = if hours[:total_hours].positive?
        "Includes #{total} hours from the old clock, #{@old_clock_span.label}, for overtime only."
      else
        "No hours from the old clock, #{@old_clock_span.label}."
      end
      entries = hours[:lines].group_by(&:work_date).map do |work_date, lines|
        seconds = lines.map { |line| (line.hours * 3600).to_i }
        profile = employee_work_profile_for(employee.id, work_date)
        [ work_date, {
          old_clock: true,
          workweek_started_on: @old_clock_span.starts_on,
          exact_seconds: Rational(seconds.sum),
          reported_seconds: seconds.sum,
          work_profile_confirmed: profile&.confirmed? == true,
          work_profile_exempt: profile&.exempt? == true,
          old_clock_rates: lines.each_with_index.map do |line, index|
            [ line.rate, line.label || "Old clock", line.employee_wage_rate_id, seconds[index] ]
          end
        } ]
      end
      summary.merge(message: note, entries: entries, total_hours: total)
    end

    def build_employee_preview_row(company:, employee:, pay_period:, projected_days:, held_days:, inaccessible_dates:, now:)
      old_clock = nil
      if @old_clock_span
        # The old clock paid the week's days before the change. Payroll may hold
        # converted copies of those shifts; the final old payroll is the one
        # record of them, so the copies are never counted beside it.
        old_dates = @old_clock_span.prior_dates
        projected_days = projected_days.reject { |date, _entry| old_dates.cover?(date) }
        held_days = held_days.reject { |date, _held| old_dates.cover?(date) }
        inaccessible_dates = Array(inaccessible_dates).reject { |date| old_dates.cover?(date) }
        old_clock = old_clock_week(company: company, employee: employee, projected_days: projected_days)
      end
      period_range = pay_period.start_date..pay_period.end_date
      period_dates = (projected_days.keys + held_days.keys).select { |d| period_range.cover?(d) }.uniq.sort
      return nil if period_dates.empty?

      # A period day the reviewer cannot see still makes its workweek part of the
      # row, so a workweek holding no visible day cannot be dropped and left out
      # of the paid hours as if it were complete.
      hidden_period_dates = Array(inaccessible_dates).select { |d| period_range.cover?(d) }
      period_workweek_starts = (period_dates + hidden_period_dates).map { |d| workweek_start_for(company.id, d) }.uniq.sort

      day_split_by_date = {}
      workweek_summaries = {}

      projected_by_ww = Hash.new { |h, k| h[k] = [] }
      projected_days.each do |work_date, entry|
        projected_by_ww[entry[:workweek_started_on]] << [ work_date, entry ]
      end
      # Kept out of projected_days, so these days are never paid or listed as this payroll's.
      projected_by_ww[@old_clock_span.starts_on].concat(old_clock[:entries]) if old_clock

      held_dates_by_ww = Hash.new { |h, k| h[k] = [] }
      held_days.each_key do |work_date|
        held_dates_by_ww[workweek_start_for(company.id, work_date)] << work_date
      end

      inaccessible_dates_by_ww = Hash.new { |h, k| h[k] = [] }
      Array(inaccessible_dates).each do |work_date|
        inaccessible_dates_by_ww[workweek_start_for(company.id, work_date)] << work_date
      end

      # Approved days each workweek is evaluated over, and the workweeks whose
      # days after the period end are part of that context (see below).
      context_by_ww = {}
      trailing_context_ww_starts = Set.new

      period_workweek_starts.each do |ww_start|
        ww_end = ww_start + 6.days
        all_ww_entries = projected_by_ww[ww_start].sort_by(&:first)

        ww_rows = (ww_start..ww_end).map { |d| company_workweek_for(company.id, d) }
        first_ww_row = ww_rows.first
        workweek_confirmed = ww_rows.all? { |row| row&.confirmed? == true && row.starts_at_minutes.to_i.zero? } &&
          ww_rows.map(&:starts_on_weekday).uniq.size == 1 &&
          ww_rows.all? { |row| row.same_overtime_thresholds_as?(first_ww_row) }
        ww_starts_on_weekday = first_ww_row&.starts_on_weekday || 0
        ww_confirmation_status = workweek_confirmed ? "confirmed" : "needs_confirmation"
        thresholds = CompanyWorkweek.overtime_thresholds_for(first_ww_row)
        weekly_threshold_hours = thresholds[:weekly_overtime_threshold_hours]
        daily_threshold_hours = thresholds[:daily_overtime_threshold_hours]

        # The profile checks span the whole workweek, so a real exemption or
        # pay basis change later in the week is still caught.
        # A confirmed pay basis counts even while its overtime status still
        # needs review; the exemption check needs a reviewed status.
        ww_confirmed_profiles = (ww_start..ww_end).filter_map { |d| employee_work_profile_for(employee.id, d) }.select(&:confirmed?)
        ww_profile_exempt_flags = ww_confirmed_profiles.reject { |p| p.overtime_status == "needs_review" }
          .map { |p| straight_time_profile?(p) }
        has_mixed_pay_basis = ww_confirmed_profiles.map(&:pay_basis).uniq.size > 1

        # The workweek's regular and overtime split over its approved days
        # through `context_end`, or why it can't be split.
        evaluate_workweek = lambda do |entries, context_end|
          all_profiles_confirmed = entries.all? { |_date, entry| entry[:work_profile_confirmed] == true }
          straight_time_by_date = entries.to_h do |work_date, entry|
            [ work_date, entry[:work_profile_exempt] == true || contractor_profile?(employee_work_profile_for(employee.id, work_date)) ]
          end
          has_mixed_exemption = straight_time_by_date.values.uniq.size > 1 || ww_profile_exempt_flags.uniq.size > 1
          has_held_or_inaccessible = (held_dates_by_ww[ww_start] + inaccessible_dates_by_ww[ww_start]).any? { |d| d <= context_end }

          reason = if !workweek_confirmed
            "unconfirmed_workweek"
          elsif !all_profiles_confirmed
            "unconfirmed_work_profile"
          elsif has_mixed_exemption
            "mixed_exemption_workweek"
          elsif has_mixed_pay_basis
            "mixed_pay_basis_workweek"
          elsif has_held_or_inaccessible
            "incomplete_workweek_context"
          elsif old_clock && old_clock[:reason] && ww_start == @old_clock_span.starts_on
            old_clock[:reason]
          end
          next [ reason, nil ] if reason

          [ nil, Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
            day_entries: entries.map do |work_date, entry|
              {
                work_date: work_date,
                exact_seconds: entry[:exact_seconds],
                reported_seconds: entry[:reported_seconds],
                exempt: straight_time_by_date.fetch(work_date)
              }
            end,
            weekly_threshold_seconds: weekly_threshold_hours.to_r * 3600,
            daily_threshold_seconds: daily_threshold_hours ? (daily_threshold_hours.to_r * 3600) : nil
          ) ]
        end

        # Days after the period end belong to the next period's review. They
        # change this period's pay only when Timekeeping::LaterWorkweekDays
        # says so (overtime by the period end at a rate that may vary); then
        # the whole workweek must be complete, so the weighted rate is never
        # taken from part of the week.
        context_end = [ ww_end, pay_period.end_date ].min
        ww_entries = all_ww_entries.select { |work_date, _entry| work_date <= context_end }
        incomplete_reason, alloc = evaluate_workweek.call(ww_entries, context_end)
        if alloc && context_end < ww_end &&
            Timekeeping::LaterWorkweekDays.change_earlier_pay?(employee: employee, dates: ww_start..ww_end,
              overtime_seconds: alloc[:overtime_seconds])
          trailing_context_ww_starts << ww_start
          context_end = ww_end
          ww_entries = all_ww_entries
          incomplete_reason, alloc = evaluate_workweek.call(ww_entries, context_end)
        end
        context_by_ww[ww_start] = ww_entries

        ww_worked_total = ww_entries.sum { |_date, entry| entry[:reported_seconds] }

        if incomplete_reason.nil?
          ww_entries.each do |work_date, _entry|
            day_alloc = alloc[:days].fetch(work_date)
            day_split_by_date[work_date] = {
              allocation_complete: true,
              worked_seconds: day_alloc[:worked_seconds],
              regular_seconds: day_alloc[:regular_seconds],
              overtime_seconds: day_alloc[:overtime_seconds],
              daily_overtime_seconds: day_alloc[:daily_overtime_seconds],
              weekly_overtime_seconds: day_alloc[:weekly_overtime_seconds],
              exact_overtime: day_alloc[:exact_overtime]
            }
          end

          workweek_summaries[ww_start] = {
            "workweek_started_on" => ww_start.iso8601,
            "workweek_ended_on" => ww_end.iso8601,
            "context_ended_on" => context_end.iso8601,
            "starts_on_weekday" => ww_starts_on_weekday,
            "confirmation_status" => ww_confirmation_status,
            "weekly_overtime_threshold_hours" => weekly_threshold_hours.to_f,
            "daily_overtime_threshold_hours" => daily_threshold_hours&.to_f,
            "allocation_complete" => true,
            "incomplete_reason" => nil,
            "worked_seconds" => alloc[:worked_seconds],
            "regular_seconds" => alloc[:regular_seconds],
            "overtime_seconds" => alloc[:overtime_seconds],
            "daily_overtime_seconds" => alloc[:daily_overtime_seconds],
            "weekly_overtime_seconds" => alloc[:weekly_overtime_seconds],
            "worked_hours" => seconds_to_hours(alloc[:worked_seconds]),
            "regular_hours" => seconds_to_hours(alloc[:regular_seconds]),
            "overtime_hours" => seconds_to_hours(alloc[:overtime_seconds]),
            "daily_overtime_hours" => seconds_to_hours(alloc[:daily_overtime_seconds]),
            "weekly_overtime_hours" => seconds_to_hours(alloc[:weekly_overtime_seconds]),
            "exact_overtime" => alloc[:exact_overtime],
            "overtime_counted_once" => true,
            "crosses_period_boundary" => ww_start < pay_period.start_date || ww_end > pay_period.end_date
          }
        else
          ww_entries.each do |work_date, entry|
            day_split_by_date[work_date] = {
              allocation_complete: false,
              worked_seconds: entry[:reported_seconds],
              regular_seconds: nil,
              overtime_seconds: nil,
              daily_overtime_seconds: nil,
              weekly_overtime_seconds: nil,
              exact_overtime: nil
            }
          end

          workweek_summaries[ww_start] = {
            "workweek_started_on" => ww_start.iso8601,
            "workweek_ended_on" => ww_end.iso8601,
            "context_ended_on" => context_end.iso8601,
            "starts_on_weekday" => ww_starts_on_weekday,
            "confirmation_status" => ww_confirmation_status,
            "weekly_overtime_threshold_hours" => weekly_threshold_hours.to_f,
            "daily_overtime_threshold_hours" => daily_threshold_hours&.to_f,
            "allocation_complete" => false,
            "incomplete_reason" => incomplete_reason,
            "worked_seconds" => ww_worked_total,
            "regular_seconds" => nil,
            "overtime_seconds" => nil,
            "daily_overtime_seconds" => nil,
            "weekly_overtime_seconds" => nil,
            "worked_hours" => seconds_to_hours(ww_worked_total),
            "regular_hours" => nil,
            "overtime_hours" => nil,
            "daily_overtime_hours" => nil,
            "weekly_overtime_hours" => nil,
            "exact_overtime" => nil,
            "overtime_counted_once" => nil,
            "crosses_period_boundary" => ww_start < pay_period.start_date || ww_end > pay_period.end_date
          }
        end

        next unless old_clock && ww_start == @old_clock_span.starts_on

        workweek_summaries[ww_start]["old_clock"] = {
          "from" => @old_clock_span.starts_on.iso8601,
          "to" => @old_clock_span.prior_ends_on.iso8601,
          "hours" => old_clock[:total_hours],
          "message" => old_clock[:message],
          "evidence" => old_clock[:facts]
        }
      end

      relevant_workweeks = period_workweek_starts.filter_map { |ww| workweek_summaries[ww] }
      all_workweeks_complete = relevant_workweeks.any? && relevant_workweeks.all? { |ww| ww["allocation_complete"] == true }
      first_incomplete_reason = relevant_workweeks.find { |ww| ww["allocation_complete"] == false }&.fetch("incomplete_reason")

      period_regular_seconds = 0
      period_overtime_seconds = 0
      period_daily_overtime_seconds = 0
      period_weekly_overtime_seconds = 0
      period_worked_seconds = 0
      period_projected_dates = []
      ot_statuses = []
      days_payload = []
      manifest_revisions = []
      manifest_pending_days = []
      manifest_held_days = []

      period_dates.each do |work_date|
        if projected_days.key?(work_date)
          entry = projected_days[work_date]
          record = entry[:record]
          existing_record = entry[:existing_record]
          actor_evidence = entry[:actor_evidence]
          split = day_split_by_date.fetch(work_date)
          period_projected_dates << work_date

          period_worked_seconds += split[:worked_seconds]
          if split[:allocation_complete]
            period_regular_seconds += split[:regular_seconds]
            period_overtime_seconds += split[:overtime_seconds]
            period_daily_overtime_seconds += split[:daily_overtime_seconds]
            period_weekly_overtime_seconds += split[:weekly_overtime_seconds]
          end

          day_ot_statuses = Array(actor_evidence.dig("overtime_disposition", "statuses"))
          ot_statuses.concat(day_ot_statuses)

          day_status = entry[:persisted] ? "approved_projected" : "approved_unprojected"

          days_payload << {
            "work_date" => work_date.iso8601,
            "workweek_started_on" => entry[:workweek_started_on].iso8601,
            "status" => day_status,
            "needs_projection" => entry[:pending_projection],
            "allocation_complete" => split[:allocation_complete],
            "daily_time_record_id" => record&.id || existing_record&.id,
            "revision" => record&.revision || existing_record&.revision,
            "supersedes_id" => record&.supersedes_id || existing_record&.supersedes_id,
            "ledger_key" => DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
            "source" => DailyTimeRecord::NATIVE_CLOCK_SOURCE,
            "projection_fingerprint" => entry[:projection_fingerprint],
            "replayed" => entry[:replayed],
            "worked_seconds" => split[:worked_seconds],
            "regular_seconds" => split[:regular_seconds],
            "overtime_seconds" => split[:overtime_seconds],
            "daily_overtime_seconds" => split[:daily_overtime_seconds],
            "weekly_overtime_seconds" => split[:weekly_overtime_seconds],
            "worked_hours" => seconds_to_hours(split[:worked_seconds]),
            "regular_hours" => split[:regular_seconds] ? seconds_to_hours(split[:regular_seconds]) : nil,
            "overtime_hours" => split[:overtime_seconds] ? seconds_to_hours(split[:overtime_seconds]) : nil,
            "daily_overtime_hours" => split[:daily_overtime_seconds] ? seconds_to_hours(split[:daily_overtime_seconds]) : nil,
            "weekly_overtime_hours" => split[:weekly_overtime_seconds] ? seconds_to_hours(split[:weekly_overtime_seconds]) : nil,
            "break_summary" => actor_evidence["break_summary"],
            "meal_waiver" => actor_evidence["meal_waiver"],
            "split_shift" => actor_evidence["split_shift"],
            "overtime_disposition" => actor_evidence["overtime_disposition"],
            "contributing_shifts" => actor_evidence["contributing_shifts"]
          }

          if record
            manifest_revisions << {
              "employee_id" => employee.id,
              "work_date" => work_date.iso8601,
              "daily_time_record_id" => record.id,
              "revision" => record.revision,
              "supersedes_id" => record.supersedes_id,
              "projection_fingerprint" => record.projection_fingerprint
            }
          else
            manifest_pending_days << {
              "employee_id" => employee.id,
              "work_date" => work_date.iso8601,
              "projection_fingerprint" => entry[:projection_fingerprint]
            }
          end
        elsif held_days.key?(work_date)
          held = held_days[work_date]
          days_payload << {
            "work_date" => work_date.iso8601,
            "workweek_started_on" => workweek_start_for(company.id, work_date).iso8601,
            "status" => held[:status],
            "needs_projection" => false,
            "allocation_complete" => false,
            "hold_reasons" => held[:hold_reasons],
            "daily_time_record_id" => nil,
            "revision" => nil,
            "supersedes_id" => nil,
            "ledger_key" => DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
            "source" => DailyTimeRecord::NATIVE_CLOCK_SOURCE,
            "projection_fingerprint" => nil,
            "replayed" => false,
            "worked_seconds" => 0,
            "regular_seconds" => nil,
            "overtime_seconds" => nil,
            "daily_overtime_seconds" => nil,
            "weekly_overtime_seconds" => nil,
            "worked_hours" => 0.0,
            "regular_hours" => nil,
            "overtime_hours" => nil,
            "daily_overtime_hours" => nil,
            "weekly_overtime_hours" => nil,
            "break_summary" => nil,
            "meal_waiver" => nil,
            "split_shift" => nil,
            "overtime_disposition" => nil,
            "contributing_shifts" => held[:contributing_shifts]
          }

          manifest_held_days << {
            "employee_id" => employee.id,
            "work_date" => work_date.iso8601,
            "status" => held[:status],
            "hold_reasons" => held[:hold_reasons]
          }
        end
      end

      distinct_ot_statuses = ot_statuses.uniq.sort
      allocation_complete = all_workweeks_complete && period_projected_dates.any? && manifest_held_days.empty?
      # The days outside the period each workweek's split and pay depend on:
      # earlier days always, later days only when the weighted rate needs them.
      manifest_boundary_revisions = projected_days.filter_map do |date, entry|
        ww_start = entry[:workweek_started_on]
        next if period_range.cover?(date) || !period_workweek_starts.include?(ww_start)
        next if date > pay_period.end_date && !trailing_context_ww_starts.include?(ww_start)

        record = entry[:record]
        {
          "employee_id" => employee.id,
          "work_date" => date.iso8601,
          "daily_time_record_id" => record&.id,
          "revision" => record&.revision,
          "projection_fingerprint" => entry[:projection_fingerprint]
        }
      end

      compensable_hours = {
        "allocation_complete" => allocation_complete,
        "regular_seconds" => allocation_complete ? period_regular_seconds : nil,
        "overtime_seconds" => allocation_complete ? period_overtime_seconds : nil,
        "daily_overtime_seconds" => allocation_complete ? period_daily_overtime_seconds : nil,
        "weekly_overtime_seconds" => allocation_complete ? period_weekly_overtime_seconds : nil,
        "total_seconds" => period_worked_seconds,
        "regular_hours" => allocation_complete ? seconds_to_hours(period_regular_seconds) : nil,
        "overtime_hours" => allocation_complete ? seconds_to_hours(period_overtime_seconds) : nil,
        "daily_overtime_hours" => allocation_complete ? seconds_to_hours(period_daily_overtime_seconds) : nil,
        "weekly_overtime_hours" => allocation_complete ? seconds_to_hours(period_weekly_overtime_seconds) : nil,
        "total_hours" => seconds_to_hours(period_worked_seconds)
      }

      pay_preview = build_pay_preview(
        employee: employee,
        pay_period: pay_period,
        period_workweek_starts: period_workweek_starts,
        context_by_ww: context_by_ww,
        trailing_context_ww_starts: trailing_context_ww_starts,
        day_split_by_date: day_split_by_date,
        allocation_complete: allocation_complete,
        incomplete_reason: first_incomplete_reason,
        old_clock_message: (old_clock[:message] if old_clock && old_clock[:reason]),
        now: now
      )

      review_disposition = {
        "all_days_approved" => manifest_held_days.empty? && all_workweeks_complete,
        "workweek_allocation_complete" => all_workweeks_complete,
        "approved_day_count" => period_projected_dates.length,
        "projected_day_count" => manifest_revisions.length,
        "pending_projection_day_count" => manifest_pending_days.length,
        "held_day_count" => manifest_held_days.length,
        "overtime_authorization_statuses" => distinct_ot_statuses,
        "has_pending_overtime_authorization" => distinct_ot_statuses.include?("pending"),
        "has_denied_overtime_authorization" => distinct_ot_statuses.include?("denied_unauthorized")
      }

      split_shift_pairs_by_date = projected_days.each_with_object({}) do |(work_date, entry), acc|
        acc[work_date.iso8601] = entry[:actor_split_shift_pairs] if period_range.cover?(work_date)
      end

      differences = build_differences(
        days_payload: days_payload,
        workweek_summaries: workweek_summaries,
        relevant_workweeks: relevant_workweeks,
        compensable_hours: compensable_hours,
        pay_preview: pay_preview,
        split_shift_pairs_by_date: split_shift_pairs_by_date
      )

      manifest_employee_evidence = {
        "employee_id" => employee.id,
        "compensable_hours" => compensable_hours,
        "pay_preview" => pay_preview,
        "review_disposition" => review_disposition,
        "workweeks" => relevant_workweeks,
        "differences" => differences
      }

      {
        payload: {
          "employee_id" => employee.id,
          "employee_name" => employee.full_name,
          "employment_type" => employee.employment_type,
          "compensable_hours" => compensable_hours,
          "pay_preview" => pay_preview,
          "review_disposition" => review_disposition,
          "workweeks" => relevant_workweeks,
          "differences" => differences,
          "days" => days_payload
        },
        manifest_revisions: manifest_revisions,
        manifest_boundary_revisions: manifest_boundary_revisions,
        manifest_pending_days: manifest_pending_days,
        manifest_held_days: manifest_held_days,
        manifest_employee_evidence: manifest_employee_evidence
      }
    end

    def build_pay_preview(
      employee:,
      pay_period:,
      period_workweek_starts:,
      context_by_ww:,
      trailing_context_ww_starts:,
      day_split_by_date:,
      allocation_complete:,
      incomplete_reason:,
      now:,
      old_clock_message: nil
    )
      unless allocation_complete
        status = incomplete_reason || "incomplete_workweek_context"
        reason = case status
        when "unconfirmed_workweek"
          "Company workweek must be confirmed before calculating overtime or preview pay."
        when "unconfirmed_work_profile"
          "Employee work profile must be confirmed before calculating overtime or preview pay."
        when "mixed_exemption_workweek"
          "Workweek contains both exempt and nonexempt work profile days; weekly overtime allocation and preview pay are suppressed while worked hours remain preserved."
        when "mixed_pay_basis_workweek"
          "The work profile's pay basis changes inside this workweek; weekly overtime allocation and preview pay are suppressed while worked hours remain preserved."
        when OLD_CLOCK_NOT_FINAL, OLD_CLOCK_UNSETTLED
          old_clock_message
        else
          "Weekly overtime allocation and preview pay are unavailable while the workweek has unapproved or out-of-scope time."
        end
        return suppressed_pay_preview(status, reason)
      end

      period_range = pay_period.start_date..pay_period.end_date
      business_today = PayrollBusinessClock.date_for(now)
      resolved_by_ww = {}
      priced_by_category = false
      pay_bases = Set.new

      period_workweek_starts.each do |ww_start|
        ww_entries = context_by_ww.fetch(ww_start)
        resolved_by_ww[ww_start] = []

        ww_entries.each do |work_date, entry|
          work_profile = employee_work_profile_for(employee.id, work_date)
          unless work_profile&.confirmed? && work_profile.overtime_status != "needs_review"
            return suppressed_pay_preview(
              "unconfirmed_work_profile",
              "Employee work profile must be confirmed before calculating preview pay."
            )
          end

          # An old-clock day was paid, and its rates recorded, by the old payroll.
          comp = employee.payroll_compensation_on(work_date) unless entry[:old_clock]
          unless entry[:old_clock] || hourly_pay_basis?(comp, work_profile)
            return suppressed_pay_preview(
              "unsupported_pay_basis",
              "Preview pay estimate is only available for nonexempt hourly workers and hourly contractors with verified rate profiles."
            )
          end

          # One paycheck has one pay basis: a contractor's straight time and an
          # employee's overtime can't be priced together.
          pay_bases << work_profile.pay_basis
          if pay_bases.size > 1
            return suppressed_pay_preview(
              "unsupported_pay_basis",
              "Pay basis changed between hourly and contractor inside this preview; preview pay is suppressed while worked hours remain preserved."
            )
          end

          active_rates_on_date = entry[:old_clock] ? [] : employee.wage_rates_on(work_date)
          split = day_split_by_date.fetch(work_date)
          day_rates = if entry[:old_clock]
            entry[:old_clock_rates]
          elsif active_rates_on_date.size > 1
            shares = category_rate_shares(company_id: employee.company_id, employee: employee, work_date: work_date,
              entry: entry, rates: active_rates_on_date, now: now)
            return suppressed_pay_preview(*shares[:problem]) if shares[:problem]

            priced_by_category = true
            shares[:rates]
          elsif active_rates_on_date.one?
            active_rate = active_rates_on_date.first
            [ [ active_rate.rate.to_d, active_rate.label, active_rate.id, 1 ] ]
          else
            [ [ comp.pay_rate.to_d, "Base Hourly", nil, 1 ] ]
          end

          if day_rates.any? { |rate_on_date, _label, _id, _weight| rate_on_date <= 0 }
            return suppressed_pay_preview(
              "missing_hourly_rate",
              "No verified hourly rate is configured for preview pay calculation."
            )
          end

          # A contractor's paycheck is priced from the exact cents Payroll time
          # saves per wage rate, so every rate must be a wage rate row.
          if contractor_profile?(work_profile) && day_rates.any? { |_rate, _label, wage_rate_id, _weight| wage_rate_id.nil? }
            return suppressed_pay_preview(
              "missing_hourly_rate",
              "Add this contractor's hourly rate as a pay rate so preview pay can be priced to the cent."
            )
          end

          # Each rate keeps its share of the day's worked time. The day's
          # regular and overtime split stays whole; per-rate overtime is only
          # counted, never priced on its own (see build_workweek_rate_calculations).
          weights = day_rates.map(&:last)
          worked_parts = split_seconds(split[:worked_seconds], weights)
          overtime_parts = split_seconds(split[:overtime_seconds], worked_parts)
          day_rates.each_with_index do |(rate_on_date, rate_label, wage_rate_id, _weight), index|
            resolved_by_ww[ww_start] << {
              work_date: work_date,
              workweek_started_on: ww_start,
              in_period: period_range.cover?(work_date),
              **(entry[:old_clock] ? { old_clock: true } : {}),
              work_profile: work_profile,
              rate: rate_on_date,
              label: rate_label,
              employee_wage_rate_id: wage_rate_id,
              worked_seconds: worked_parts[index],
              regular_seconds: worked_parts[index] - overtime_parts[index],
              overtime_seconds: overtime_parts[index]
            }
          end
        end
      end

      # Classify mixed-rate strictly per workweek (29 CFR §778.104): a rate change
      # strictly between two separate workweeks keeps each workweek single-rate.
      mixed_workweek_starts = resolved_by_ww.keys.select do |ww_start|
        entries = resolved_by_ww[ww_start]
        worked = entries.select { |entry| entry[:worked_seconds].positive? }
        (worked.any? ? worked : entries).map { |entry| entry[:rate] }.uniq.size > 1
      end

      # A contractor is paid every hour at its own rate (ContractorPayrollCalculator):
      # straight time only, so no weighted regular rate and no overtime premium.
      contractor = pay_bases.include?("contractor")

      # Fail closed for any mixed-rate workweek lacking explicit verified weighted-average eligibility.
      mixed_workweek_starts.each do |ww_start|
        next if contractor

        unless resolved_by_ww[ww_start].all? { |entry| entry[:work_profile].verified_weighted_mixed_rate? }
          return suppressed_pay_preview(
            "unsupported_mixed_rate",
            "Unverified mixed-rate profile is not supported in Phase 1 native hours preview."
          )
        end
      end

      # A workweek whose later days set this period's pay (overtime by the
      # period end at a rate that may vary) waits until the week is over, even
      # before a second rate is worked or for an unverified profile: a later
      # day at another rate would change the overtime already earned.
      resolved_by_ww.each_key do |ww_start|
        ww_end = ww_start + 6.days
        next if contractor
        next unless trailing_context_ww_starts.include?(ww_start) && business_today <= ww_end

        return suppressed_pay_preview(
          "provisional_mixed_rate_boundary_workweek",
          "Overtime earned before the pay-period cutoff waits until the workweek ends, because hours later in the week at another rate can change its regular rate; compensable hours remain preserved."
        )
      end

      rate_segments = build_rate_segments(resolved_by_ww)
      workweek_calcs, totals = build_workweek_rate_calculations(
        resolved_by_ww: resolved_by_ww,
        pay_period: pay_period,
        mixed_workweek_starts: mixed_workweek_starts,
        contractor: contractor
      )

      distinct_ww_effective_rates = workweek_calcs.filter_map { |calc| calc["effective_regular_rate"] }.uniq
      period_effective_rate = distinct_ww_effective_rates.one? ? distinct_ww_effective_rates.first : nil

      if mixed_workweek_starts.empty?
        return {
          "supported" => true,
          "pay_basis" => pay_bases.first,
          "rate_profile_status" => "verified_single_rate",
          "calculation_method" => "single_rate",
          "rate_source" => priced_by_category ? "work_category" : "wage_rate",
          "suppression_reason" => nil,
          "pay_rate" => period_effective_rate,
          "effective_regular_rate" => period_effective_rate,
          "estimated_straight_time_pay" => totals[:straight_time_pay].to_f,
          "estimated_overtime_premium_pay" => totals[:overtime_premium_pay].to_f,
          "estimated_regular_pay" => totals[:regular_pay].to_f,
          "estimated_overtime_pay" => totals[:overtime_pay].to_f,
          "estimated_gross_pay" => totals[:gross_pay].to_f,
          "rate_segments" => rate_segments,
          "workweek_rate_calculations" => workweek_calcs
        }
      end

      if contractor
        return {
          "supported" => true,
          "pay_basis" => pay_bases.first,
          "rate_profile_status" => "verified_contractor_straight_time",
          "calculation_method" => "contractor_straight_time",
          "rate_source" => priced_by_category ? "work_category" : "wage_rate",
          "suppression_reason" => nil,
          "pay_rate" => nil,
          "effective_regular_rate" => period_effective_rate,
          "estimated_straight_time_pay" => totals[:straight_time_pay].to_f,
          "estimated_overtime_premium_pay" => totals[:overtime_premium_pay].to_f,
          "estimated_regular_pay" => totals[:regular_pay].to_f,
          "estimated_overtime_pay" => totals[:overtime_pay].to_f,
          "estimated_gross_pay" => totals[:gross_pay].to_f,
          "rate_segments" => rate_segments,
          "workweek_rate_calculations" => workweek_calcs
        }
      end

      # Verified mixed-rate profile: 29 CFR §778.115 weighted average weekly regular rate
      # calculated strictly per workweek (never blended across workweeks per §778.104).
      {
        "supported" => true,
        "pay_basis" => pay_bases.first,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "calculation_method" => "weighted_average_29_cfr_778_115",
        "rate_source" => priced_by_category ? "work_category" : "wage_rate",
        "suppression_reason" => nil,
        "pay_rate" => nil,
        "effective_regular_rate" => period_effective_rate,
        "estimated_straight_time_pay" => totals[:straight_time_pay].to_f,
        "estimated_overtime_premium_pay" => totals[:overtime_premium_pay].to_f,
        "estimated_regular_pay" => totals[:regular_pay].to_f,
        "estimated_overtime_pay" => totals[:overtime_pay].to_f,
        "estimated_gross_pay" => totals[:gross_pay].to_f,
        "rate_segments" => rate_segments,
        "workweek_rate_calculations" => workweek_calcs
      }
    end

    def build_rate_segments(resolved_by_ww)
      segments = []
      resolved_by_ww.keys.sort.each do |ww_start|
        grouped = resolved_by_ww[ww_start].select { |entry| entry[:worked_seconds].positive? }
          .group_by { |entry| [ entry[:rate], entry[:label], entry[:employee_wage_rate_id], entry[:old_clock] == true ] }

        grouped.keys.sort_by { |rate, label, id, old_clock| [ rate, label.to_s, id.to_i, old_clock ? 1 : 0 ] }.each do |key|
          rate, label, wage_rate_id, old_clock = key
          entries = grouped.fetch(key)
          ww_seconds = entries.sum { |e| e[:worked_seconds] }
          period_seconds = entries.sum { |e| e[:in_period] ? e[:worked_seconds] : 0 }
          period_overtime_seconds = entries.sum { |e| e[:in_period] ? e[:overtime_seconds] : 0 }
          ww_straight_r = Rational(ww_seconds, 3600) * rate.to_r
          period_straight_r = Rational(period_seconds, 3600) * rate.to_r

          segments << {
            "workweek_started_on" => ww_start.iso8601,
            "rate" => rate.to_f,
            "label" => label,
            "employee_wage_rate_id" => wage_rate_id,
            "workweek_worked_seconds" => ww_seconds,
            "workweek_worked_hours" => seconds_to_hours(ww_seconds),
            "workweek_straight_time_pay" => ww_straight_r.to_d(12).round(2).to_f,
            "period_worked_seconds" => period_seconds,
            "period_worked_hours" => seconds_to_hours(period_seconds),
            "period_overtime_seconds" => period_overtime_seconds,
            "period_straight_time_pay" => period_straight_r.to_d(12).round(2).to_f,
            "dates" => entries.map { |e| e[:work_date].iso8601 }.sort
          }
          # Hours the old payroll paid: they set the week's rate, nothing more.
          segments.last["old_clock"] = true if old_clock
        end
      end
      segments
    end

    def build_workweek_rate_calculations(resolved_by_ww:, pay_period:, mixed_workweek_starts:, contractor: false)
      calculations = []
      total_straight_d = 0.to_d
      total_ot_premium_d = 0.to_d
      total_regular_d = 0.to_d
      total_overtime_d = 0.to_d
      total_gross_d = 0.to_d

      resolved_by_ww.keys.sort.each do |ww_start|
        entries = resolved_by_ww[ww_start]
        is_mixed_ww = mixed_workweek_starts.include?(ww_start)
        before_entries = entries.select { |e| e[:work_date] < pay_period.start_date }
        # Cents carry over only from a payroll this clock priced. The old
        # payroll rounded its own pay, so its hours leave these cents alone.
        carried_entries = before_entries.reject { |e| e[:old_clock] }
        in_entries = entries.select { |e| e[:in_period] }

        ww_worked_sec = entries.sum { |e| e[:worked_seconds] }
        ww_ot_sec = entries.sum { |e| e[:overtime_seconds] }
        ww_straight_r = entries.sum(0r) { |e| Rational(e[:worked_seconds], 3600) * e[:rate].to_r }
        ww_effective_rate_r = ww_worked_sec.positive? ? (ww_straight_r / Rational(ww_worked_sec, 3600)) : 0r

        period_ww_worked_sec = in_entries.sum { |e| e[:worked_seconds] }
        period_ww_reg_sec = in_entries.sum { |e| e[:regular_seconds] }
        period_ww_ot_sec = in_entries.sum { |e| e[:overtime_seconds] }

        # Conserve cents across period-spanning workweeks via cumulative rounding:
        # round(prior + in_period) - round(prior) guarantees Period 1 + Period 2 == full workweek.
        before_straight_r = carried_entries.sum(0r) { |e| Rational(e[:worked_seconds], 3600) * e[:rate].to_r }
        in_straight_r = in_entries.sum(0r) { |e| Rational(e[:worked_seconds], 3600) * e[:rate].to_r }
        period_ww_straight_d = ((before_straight_r + in_straight_r).to_d(12).round(2) - before_straight_r.to_d(12).round(2)).round(2)

        before_ot_sec = before_entries.sum { |e| e[:overtime_seconds] }
        carried_ot_sec = carried_entries.sum { |e| e[:overtime_seconds] }
        prior_period_ot_hours = nil
        prior_period_partial_rate = nil
        prior_period_ot_true_up = nil

        if is_mixed_ww
          before_ot_prem_r = Rational(1, 2) * ww_effective_rate_r * Rational(carried_ot_sec, 3600)
          in_ot_prem_r = Rational(1, 2) * ww_effective_rate_r * Rational(period_ww_ot_sec, 3600)
          period_ww_ot_premium_d = ((before_ot_prem_r + in_ot_prem_r).to_d(12).round(2) - before_ot_prem_r.to_d(12).round(2)).round(2)
          period_ww_gross_d = (period_ww_straight_d + period_ww_ot_premium_d).round(2)

          # Regular pay is each regular hour at its own rate, and overtime pay
          # the rest (each overtime hour at its own rate plus the premium), as
          # Payroll time prices the paycheck's rate buckets.
          before_reg_pay_r = carried_entries.sum(0r) { |e| Rational(e[:regular_seconds], 3600) * e[:rate].to_r }
          in_reg_pay_r = in_entries.sum(0r) { |e| Rational(e[:regular_seconds], 3600) * e[:rate].to_r }
          period_ww_reg_pay_d = ((before_reg_pay_r + in_reg_pay_r).to_d(12).round(2) - before_reg_pay_r.to_d(12).round(2)).round(2)
          period_ww_ot_pay_d = (period_ww_gross_d - period_ww_reg_pay_d).round(2)

          if ww_start < pay_period.start_date && before_ot_sec.positive?
            before_worked_sec = before_entries.sum { |e| e[:worked_seconds] }
            before_worked_straight_r = before_entries.sum(0r) { |e| Rational(e[:worked_seconds], 3600) * e[:rate].to_r }
            before_partial_rate_r = before_worked_sec.positive? ? (before_worked_straight_r / Rational(before_worked_sec, 3600)) : nil
            if before_partial_rate_r && before_partial_rate_r != ww_effective_rate_r
              before_partial_ot_prem_d = (Rational(1, 2) * before_partial_rate_r * Rational(before_ot_sec, 3600)).to_d(12).round(2)
              before_final_ot_prem_d = (Rational(1, 2) * ww_effective_rate_r * Rational(before_ot_sec, 3600)).to_d(12).round(2)
              prior_period_ot_hours = seconds_to_hours(before_ot_sec)
              prior_period_partial_rate = before_partial_rate_r.to_d(12).round(4).to_f
              prior_period_ot_true_up = (before_final_ot_prem_d - before_partial_ot_prem_d).round(2).to_f
            end
          end
        else
          before_reg_sec = carried_entries.sum { |e| e[:regular_seconds] }
          before_reg_pay_r = Rational(before_reg_sec, 3600) * ww_effective_rate_r
          in_reg_pay_r = Rational(period_ww_reg_sec, 3600) * ww_effective_rate_r
          period_ww_reg_pay_d = ((before_reg_pay_r + in_reg_pay_r).to_d(12).round(2) - before_reg_pay_r.to_d(12).round(2)).round(2)

          before_ot_pay_r = Rational(3, 2) * ww_effective_rate_r * Rational(carried_ot_sec, 3600)
          in_ot_pay_r = Rational(3, 2) * ww_effective_rate_r * Rational(period_ww_ot_sec, 3600)
          period_ww_ot_pay_d = ((before_ot_pay_r + in_ot_pay_r).to_d(12).round(2) - before_ot_pay_r.to_d(12).round(2)).round(2)

          period_ww_gross_d = (period_ww_reg_pay_d + period_ww_ot_pay_d).round(2)
          period_ww_ot_premium_d = (period_ww_gross_d - period_ww_straight_d).round(2)
        end

        total_straight_d += period_ww_straight_d
        total_ot_premium_d += period_ww_ot_premium_d
        total_regular_d += period_ww_reg_pay_d
        total_overtime_d += period_ww_ot_pay_d
        total_gross_d += period_ww_gross_d

        calculation_method = if !is_mixed_ww
          "single_rate"
        elsif contractor
          "contractor_straight_time"
        else
          "weighted_average_29_cfr_778_115"
        end
        calc = {
          "workweek_started_on" => ww_start.iso8601,
          "workweek_ended_on" => (ww_start + 6.days).iso8601,
          "calculation_method" => calculation_method,
          "workweek_worked_seconds" => ww_worked_sec,
          "workweek_worked_hours" => seconds_to_hours(ww_worked_sec),
          "workweek_overtime_seconds" => ww_ot_sec,
          "workweek_overtime_hours" => seconds_to_hours(ww_ot_sec),
          "workweek_straight_time_pay" => ww_straight_r.to_d(12).round(2).to_f,
          "effective_regular_rate" => ww_worked_sec.positive? ? ww_effective_rate_r.to_d(12).round(4).to_f : nil,
          "period_worked_seconds" => period_ww_worked_sec,
          "period_worked_hours" => seconds_to_hours(period_ww_worked_sec),
          "period_overtime_seconds" => period_ww_ot_sec,
          "period_overtime_hours" => seconds_to_hours(period_ww_ot_sec),
          "period_straight_time_pay" => period_ww_straight_d.to_f,
          "period_overtime_premium_pay" => period_ww_ot_premium_d.to_f,
          "period_regular_pay" => period_ww_reg_pay_d.to_f,
          "period_overtime_pay" => period_ww_ot_pay_d.to_f,
          "period_gross_pay" => period_ww_gross_d.to_f
        }
        if prior_period_ot_true_up
          calc["prior_period_overtime_hours"] = prior_period_ot_hours
          calc["prior_period_partial_regular_rate"] = prior_period_partial_rate
          calc["prior_period_ot_true_up"] = prior_period_ot_true_up
          calc["prior_period_ot_true_up_applied_to_gross"] = false
        end
        calculations << calc
      end

      totals = {
        straight_time_pay: total_straight_d.round(2),
        overtime_premium_pay: total_ot_premium_d.round(2),
        regular_pay: total_regular_d.round(2),
        overtime_pay: total_overtime_d.round(2),
        gross_pay: total_gross_d.round(2)
      }

      [ calculations, totals ]
    end

    def difference(
      code:,
      category:,
      severity:,
      summary:,
      work_date: nil,
      workweek_started_on: nil,
      compensable_preserved: true,
      payable_impact: "included_in_compensable_hours",
      details: {}
    )
      {
        "code" => code,
        "category" => category,
        "severity" => severity,
        "work_date" => work_date,
        "workweek_started_on" => workweek_started_on,
        "compensable_preserved" => compensable_preserved,
        "payable_impact" => payable_impact,
        "summary" => summary,
        "details" => details
      }
    end

    def build_differences(days_payload:, workweek_summaries:, relevant_workweeks:, compensable_hours:, pay_preview:, split_shift_pairs_by_date: {})
      differences = []
      seen_split_shift_pairs = Set.new

      days_payload.each do |day|
        next unless %w[approved_projected approved_unprojected].include?(day["status"])

        work_date = day["work_date"]
        ww_start_str = day["workweek_started_on"]
        ww_summary = workweek_summaries[Date.iso8601(ww_start_str)]
        crosses_cutoff = ww_summary&.fetch("crosses_period_boundary", false) == true

        breaks = day["break_summary"] || {}
        paid_rest_sec = breaks["paid_rest_seconds"].to_i
        if paid_rest_sec.positive?
          differences << difference(
            code: "paid_rest_included_as_work",
            category: "paid_break",
            severity: "info",
            work_date: work_date,
            workweek_started_on: ww_start_str,
            summary: "Paid rest (#{(paid_rest_sec / 60.0).round}m) counted as compensable worked time (not deducted).",
            details: {
              "paid_rest_seconds" => paid_rest_sec,
              "paid_rest_minutes" => (paid_rest_sec / 60.0).round
            }
          )
        end

        on_duty_meal_sec = breaks["on_duty_meal_seconds"].to_i
        if on_duty_meal_sec.positive?
          differences << difference(
            code: "on_duty_meal_included_as_work",
            category: "paid_break",
            severity: "info",
            work_date: work_date,
            workweek_started_on: ww_start_str,
            summary: "On-duty meal (#{(on_duty_meal_sec / 60.0).round}m) counted as compensable worked time (not deducted).",
            details: {
              "on_duty_meal_seconds" => on_duty_meal_sec,
              "on_duty_meal_minutes" => (on_duty_meal_sec / 60.0).round
            }
          )
        end

        waiver = day["meal_waiver"]
        if waiver && waiver["status"] != "none"
          case waiver["status"]
          when "qualifying_effective"
            differences << difference(
              code: "meal_waiver_eligible_effective",
              category: "meal_waiver",
              severity: "info",
              work_date: work_date,
              workweek_started_on: ww_start_str,
              summary: "Documented mutual meal waiver verified for workday <= 6h; full worked time preserved.",
              details: {
                "status" => waiver["status"],
                "worked_seconds" => day["worked_seconds"],
                "worked_hours" => day["worked_hours"]
              }
            )
          when "ineligible_over_6h"
            differences << difference(
              code: "meal_waiver_ineligible_over_6h",
              category: "meal_waiver",
              severity: "exception",
              work_date: work_date,
              workweek_started_on: ww_start_str,
              summary: "Meal waiver attempted on workday over 6h is ineligible; exception flagged while compensable worked time remains preserved.",
              details: {
                "status" => waiver["status"],
                "worked_seconds" => day["worked_seconds"],
                "worked_hours" => day["worked_hours"]
              }
            )
          else
            differences << difference(
              code: "meal_waiver_incomplete",
              category: "meal_waiver",
              severity: "warning",
              work_date: work_date,
              workweek_started_on: ww_start_str,
              summary: "Meal waiver documentation incomplete (#{waiver['status']}); compensable worked time remains preserved.",
              details: {
                "status" => waiver["status"],
                "worked_seconds" => day["worked_seconds"],
                "worked_hours" => day["worked_hours"]
              }
            )
          end
        elsif waiver && waiver["meal_required"] && waiver["status"] == "none" &&
              breaks["qualifying_unpaid_meal_count"].to_i.zero? &&
              breaks["on_duty_meal_seconds"].to_i.zero? &&
              breaks["paid_meal_seconds"].to_i.zero?
          differences << difference(
            code: "missed_meal_break_no_waiver",
            category: "meal_waiver",
            severity: "warning",
            work_date: work_date,
            workweek_started_on: ww_start_str,
            summary: "Workday exceeded 5h without a qualifying meal break or documented meal waiver; compensable worked time remains preserved.",
            details: {
              "worked_seconds" => day["worked_seconds"],
              "worked_hours" => day["worked_hours"]
            }
          )
        end

        split_pairs = Array(split_shift_pairs_by_date[work_date])
        if split_pairs.any?
          split_pairs.each do |pair|
            pair_key = [ pair["first_shift_id"], pair["second_shift_id"] ]
            next unless seen_split_shift_pairs.add?(pair_key)

            span_seconds = pair["span_seconds"]
            span_hours = span_seconds ? seconds_to_hours(span_seconds) : nil
            overnight = pair["overnight"] == true

            if pair["exceeds_14_hours"]
              approved = pair["emergency_approved"] == true
              code = if overnight
                approved ? "overnight_split_shift_emergency_approved" : "overnight_split_shift_over_14h_unattested"
              else
                approved ? "split_shift_over_14h_emergency_approved" : "split_shift_over_14h_unattested"
              end
              label = overnight ? "Overnight split shift" : "Split shift"
              summary = if approved
                "#{label} exceeded 14h span (#{span_hours}h) with documented extraordinary emergency attestation; compensable worked time preserved."
              else
                "#{label} exceeded 14h span (#{span_hours}h) without approved extraordinary emergency attestation; compensable worked time preserved."
              end

              differences << difference(
                code: code,
                category: "split_shift",
                severity: approved ? "warning" : "exception",
                work_date: work_date,
                workweek_started_on: ww_start_str,
                summary: summary,
                details: {
                  "first_shift_id" => pair["first_shift_id"],
                  "second_shift_id" => pair["second_shift_id"],
                  "overnight" => overnight,
                  "span_seconds" => span_seconds,
                  "span_hours" => span_hours,
                  "exceeds_14_hours" => true,
                  "emergency_recorded" => pair["emergency_recorded"] == true,
                  "emergency_approved" => approved
                }
              )
            elsif overnight
              differences << difference(
                code: "overnight_split_shift_within_14h",
                category: "split_shift",
                severity: "info",
                work_date: work_date,
                workweek_started_on: ww_start_str,
                summary: "Overnight split shift spanning Guam dates within 14h span (#{span_hours}h); compensable worked time preserved.",
                details: {
                  "first_shift_id" => pair["first_shift_id"],
                  "second_shift_id" => pair["second_shift_id"],
                  "overnight" => true,
                  "span_seconds" => span_seconds,
                  "span_hours" => span_hours,
                  "exceeds_14_hours" => false
                }
              )
            end
          end
        end

        ot_disp = day["overtime_disposition"]
        day_has_or_may_have_ot = !day["allocation_complete"] || day["overtime_seconds"].to_i.positive?
        if ot_disp && ot_disp["any_pending"] && day_has_or_may_have_ot
          cutoff_note = crosses_cutoff ? " across pay-period cutoff" : ""
          differences << difference(
            code: "overtime_authorization_pending_preserved",
            category: "overtime_authorization",
            severity: "warning",
            work_date: work_date,
            workweek_started_on: ww_start_str,
            summary: "Overtime authorization is pending#{cutoff_note}; known compensable overtime remains included for payment by deadline.",
            details: {
              "overtime_authorization_status" => "pending",
              "overtime_seconds" => day["overtime_seconds"],
              "overtime_hours" => day["overtime_hours"],
              "crosses_period_boundary" => crosses_cutoff
            }
          )
        end

        if ot_disp && ot_disp["any_denied_unauthorized"] && day_has_or_may_have_ot
          cutoff_note = crosses_cutoff ? " across pay-period cutoff" : ""
          differences << difference(
            code: "overtime_authorization_denied_preserved",
            category: "overtime_authorization",
            severity: "exception",
            work_date: work_date,
            workweek_started_on: ww_start_str,
            summary: "Overtime authorization was denied as unauthorized#{cutoff_note}; known compensable overtime remains included for payment by deadline.",
            details: {
              "overtime_authorization_status" => "denied_unauthorized",
              "overtime_seconds" => day["overtime_seconds"],
              "overtime_hours" => day["overtime_hours"],
              "crosses_period_boundary" => crosses_cutoff
            }
          )
        end
      end

      relevant_workweeks.each do |ww|
        next unless ww["allocation_complete"] && ww["daily_overtime_threshold_hours"].present? && ww["daily_overtime_seconds"].to_i.positive?

        differences << difference(
          code: "daily_overtime_applied",
          category: "overtime_threshold",
          severity: "info",
          workweek_started_on: ww["workweek_started_on"],
          summary: "Configured #{ww['daily_overtime_threshold_hours']}h daily / #{ww['weekly_overtime_threshold_hours']}h weekly overtime thresholds applied without pyramiding " \
                   "(#{ww['daily_overtime_hours']}h daily OT + #{ww['weekly_overtime_hours']}h weekly OT = #{ww['overtime_hours']}h total OT counted once).",
          details: {
            "daily_overtime_threshold_hours" => ww["daily_overtime_threshold_hours"],
            "weekly_overtime_threshold_hours" => ww["weekly_overtime_threshold_hours"],
            "daily_overtime_seconds" => ww["daily_overtime_seconds"],
            "weekly_overtime_seconds" => ww["weekly_overtime_seconds"],
            "total_overtime_seconds" => ww["overtime_seconds"],
            "daily_overtime_hours" => ww["daily_overtime_hours"],
            "weekly_overtime_hours" => ww["weekly_overtime_hours"],
            "total_overtime_hours" => ww["overtime_hours"],
            "overtime_counted_once" => ww["overtime_counted_once"]
          }
        )
      end

      if pay_preview["rate_profile_status"] == "verified_mixed_rate_weighted"
        ww_calcs = Array(pay_preview["workweek_rate_calculations"])
        rate_summary = if pay_preview["effective_regular_rate"].present?
          "$#{format('%.4f', pay_preview['effective_regular_rate'].to_f)}/hr"
        else
          per_ww = ww_calcs.filter_map do |calc|
            next unless calc["effective_regular_rate"]

            "#{calc['workweek_started_on']} $#{format('%.4f', calc['effective_regular_rate'].to_f)}/hr"
          end
          "per-workweek rates (#{per_ww.join(', ')})"
        end

        differences << difference(
          code: "mixed_rate_weighted_average_applied",
          category: "wage_rate",
          severity: "info",
          payable_impact: "weighted_regular_rate_applied",
          summary: "Verified mixed-rate workweek evaluated using 29 CFR §778.115 weighted average regular rate (#{rate_summary}).",
          details: {
            "effective_regular_rate" => pay_preview["effective_regular_rate"],
            "calculation_method" => pay_preview["calculation_method"],
            "segment_count" => Array(pay_preview["rate_segments"]).length,
            "workweek_count" => ww_calcs.length,
            "estimated_straight_time_pay" => pay_preview["estimated_straight_time_pay"],
            "estimated_overtime_premium_pay" => pay_preview["estimated_overtime_premium_pay"],
            "estimated_gross_pay" => pay_preview["estimated_gross_pay"]
          }
        )

        differences << difference(
          code: "mixed_rate_pay_path_dependency",
          category: "wage_rate",
          severity: "info",
          payable_impact: "weighted_exact_pay_applied",
          summary: "Applying Payroll time pays this weighted average pay exactly: each rate's hours go on the paycheck with " \
                   "their exact cents, so the paycheck matches this preview to the cent.",
          details: {
            "calculation_method" => pay_preview["calculation_method"],
            "live_payroll_item_supported" => true
          }
        )

        ww_calcs.each do |calc|
          true_up = calc["prior_period_ot_true_up"]
          next if true_up.nil? || true_up.zero?

          differences << difference(
            code: "weighted_rate_boundary_true_up",
            category: "wage_rate",
            severity: "warning",
            workweek_started_on: calc["workweek_started_on"],
            payable_impact: "boundary_weighted_rate_true_up",
            summary: "Boundary workweek #{calc['workweek_started_on']} had #{calc['prior_period_overtime_hours']}h OT before cutoff " \
                     "(partial-week regular rate $#{format('%.4f', calc['prior_period_partial_regular_rate'].to_f)}/hr vs final " \
                     "$#{format('%.4f', calc['effective_regular_rate'].to_f)}/hr; prior-period OT premium delta $#{format('%.2f', true_up)}).",
            details: {
              "prior_period_overtime_hours" => calc["prior_period_overtime_hours"],
              "prior_period_partial_regular_rate" => calc["prior_period_partial_regular_rate"],
              "final_effective_regular_rate" => calc["effective_regular_rate"],
              "prior_period_ot_true_up" => true_up,
              "prior_period_ot_true_up_applied_to_gross" => calc["prior_period_ot_true_up_applied_to_gross"]
            }
          )
        end
      elsif !pay_preview["supported"]
        differences << difference(
          code: "pay_preview_suppressed_hours_preserved",
          category: "wage_rate",
          severity: "warning",
          payable_impact: "pay_preview_suppressed_hours_preserved",
          summary: "Pay preview suppressed (#{pay_preview['rate_profile_status']}): #{pay_preview['suppression_reason']} " \
                   "Compensable worked hours remain preserved for review and payment.",
          details: {
            "rate_profile_status" => pay_preview["rate_profile_status"],
            "suppression_reason" => pay_preview["suppression_reason"],
            "preserved_total_hours" => compensable_hours["total_hours"],
            "preserved_regular_hours" => compensable_hours["regular_hours"],
            "preserved_overtime_hours" => compensable_hours["overtime_hours"]
          }
        )
      end

      differences.sort_by do |d|
        [
          d["work_date"].to_s,
          d["workweek_started_on"].to_s,
          d["category"],
          d["code"],
          d.dig("details", "first_shift_id").to_i,
          d.dig("details", "second_shift_id").to_i
        ]
      end
    end

    # The rates a day's shifts pay at, for a worker with more than one active
    # rate that day. Each shift's time on the day is split by its work
    # category: the clock-in choice and any mid-shift switches
    # (CategorySwitches.day_shares, so midnight, corrections and unpaid breaks
    # are respected). Each category is matched to a rate the way the AIRE
    # import matches its categories (TimeTracking::CategoryRateMatcher: the
    # company's category mapping, then an earning named like the category),
    # so native time and imported time land on the same rate. Time with no
    # category, or whose category matches no single active rate, holds the
    # estimate rather than guessing. Returns { rates: [[rate, label, id,
    # seconds], ...] } or { problem: [status, reason] }.
    def category_rate_shares(company_id:, employee:, work_date:, entry:, rates:, now:)
      refs = Array(entry[:projection_evidence]&.dig("contributing_shifts"))
        .select { |shift| shift["day_worked_seconds"].to_i.positive? }
      if refs.empty?
        primary = rates.find(&:is_primary) || rates.first
        return { rates: [ [ primary.rate.to_d, primary.label, primary.id, 1 ] ] }
      end

      matcher = category_rate_matcher(company_id, employee.id)
      return { problem: matcher } if matcher.is_a?(Array)

      shifts = shifts_for_rates(company_id, refs.map { |ref| ref["shift_id"] })
      label = work_date.strftime("%b %-d")
      missing = { problem: [ "missing_work_category", "#{employee.full_name} has more than one pay rate and time on " \
        "#{label} has no work category. Record the shift with its category so Payroll knows which rate pays it." ] }
      by_rate = {}
      refs.sort_by { |ref| ref["shift_id"] }.each do |ref|
        shift = shifts[ref["shift_id"]]
        pieces = shift ? Timekeeping::CategorySwitches.day_shares(shift, work_date: work_date, now: now) : []
        return missing if pieces.empty? || pieces.any? { |category_id, _name, _weight| category_id.nil? }

        parts = split_seconds(ref["day_worked_seconds"].to_i, pieces.map(&:last))
        shift_rates = Set.new
        pieces.each_with_index do |(category_id, snapshot_name, _weight), index|
          next unless parts[index].positive?

          current_name, code = work_categories(company_id)[category_id]
          category_name = current_name.presence || snapshot_name
          rate = category_rate(matcher, category_name, code, rates, employee.id)
          unless rate
            return { problem: [ "unmapped_work_category", "#{category_name} on #{label} does not match exactly one of " \
              "#{employee.full_name}'s active pay rates. Map the category to a pay rate, then refresh the preview." ] }
          end

          shift_rates << rate.id
          by_rate[rate.id] ||= [ rate.rate.to_d, rate.label, rate.id, 0 ]
          by_rate[rate.id][3] += parts[index]
        end
        # A correction's unpaid time with no recorded interval can't be put on
        # one rate when the shift's time on the day is paid at more than one.
        if shift_rates.many? && Timekeeping::CategorySwitches.unplaced_unpaid_seconds(shift).positive?
          return { problem: [ "unplaced_unpaid_time", "A correction to #{employee.full_name}'s shift on #{label} takes " \
            "off unpaid time without recording when it was taken, and the shift is paid at more than one rate. Record " \
            "the meal or break times in the correction, then refresh the preview." ] }
        end
      end
      { rates: by_rate.values.sort_by { |_rate, _label, id, _seconds| id } }
    end

    # One matcher per worker, reading the company's reviewed AIRE category
    # mappings: the active AIRE source's, or after cutover turned it off, the
    # latest one's. More than one active AIRE source leaves the mapping
    # ambiguous, so it holds the estimate.
    def category_rate_matcher(company_id, employee_id)
      (@category_rate_matchers ||= {})[[ company_id, employee_id ]] ||= begin
        sources = TimeTrackingSource.where(company_id: company_id, source_type: "aire_services").order(:id).to_a
        active = sources.select(&:active?)
        if active.many?
          [ "ambiguous_category_mapping", "This company has more than one active AIRE source, so a work category " \
            "can't be matched to one pay rate. Turn off the extra source, then refresh the preview." ]
        else
          TimeTracking::CategoryRateMatcher.new(source: active.first || sources.last, employee_ids: [ employee_id ])
        end
      end
    end

    def shifts_for_rates(company_id, shift_ids)
      cache = (@rate_shifts_by_id ||= {})
      missing = shift_ids.uniq.reject { |id| cache.key?(id) }
      if missing.any?
        found = TimekeepingShift.where(company_id: company_id, id: missing)
          .includes(:work_choice_record, :corrections, :breaks, :work_category_switches).index_by(&:id)
        missing.each { |id| cache[id] = found[id] }
      end
      cache.slice(*shift_ids)
    end

    # Current names and codes, so a renamed category still matches its rate;
    # a switch or choice keeps its own snapshot name when the category is gone.
    def work_categories(company_id)
      (@work_categories ||= {})[company_id] ||= TimekeepingWorkCategory.where(company_id: company_id)
        .pluck(:id, :name, :code).to_h { |id, name, code| [ id, [ name, code ] ] }
    end

    # A category's code is matched first, since reviewed AIRE mappings are
    # keyed by AIRE's own category slug (for example "maintenance" for
    # Aircraft Maintenance). A mapping found by code decides even when no rate
    # fits it; only when the code matches nothing is the name tried.
    def category_rate(matcher, name, code, rates, employee_id)
      if code.present?
        rate, method = matcher.call({ "key" => code, "name" => name }, rates, employee_id: employee_id)
        return rate if rate || method == "company_category_mapping"
      end
      matcher.call({ "name" => name }, rates, employee_id: employee_id).first
    end

    # Splits whole seconds across weights by largest remainder, in order, so
    # the parts always add back to the total.
    def split_seconds(total, weights)
      total = total.to_i
      weight_sum = weights.sum
      return weights.map.with_index { |_weight, index| index.zero? ? total : 0 } unless weight_sum.positive?

      exact = weights.map { |weight| Rational(total * weight, weight_sum) }
      parts = exact.map(&:floor)
      remainder = total - parts.sum
      exact.each_with_index.sort_by { |value, index| [ -(value - value.floor), index ] }.first(remainder)
        .each { |_value, index| parts[index] += 1 }
      parts
    end

    def suppressed_pay_preview(status, reason)
      {
        "supported" => false,
        "rate_profile_status" => status,
        "calculation_method" => nil,
        "suppression_reason" => reason,
        "pay_rate" => nil,
        "effective_regular_rate" => nil,
        "estimated_straight_time_pay" => nil,
        "estimated_overtime_premium_pay" => nil,
        "estimated_regular_pay" => nil,
        "estimated_overtime_pay" => nil,
        "estimated_gross_pay" => nil,
        "rate_segments" => [],
        "workweek_rate_calculations" => []
      }
    end

    # Hourly employees (nonexempt) and hourly 1099 contractors, each on a
    # matching work profile.
    def hourly_pay_basis?(comp, work_profile)
      return false if work_profile.exempt?

      (comp.employment_type == "hourly" && work_profile.pay_basis == "hourly") ||
        (comp.employment_type == "contractor" && comp.contractor_pay_type == "hourly" && contractor_profile?(work_profile))
    end

    # A contractor earns the contract rate for every hour (ContractorPayrollCalculator),
    # so their time allocates like exempt time: all regular, no overtime.
    def straight_time_profile?(profile)
      profile.exempt? || contractor_profile?(profile)
    end

    def contractor_profile?(profile)
      profile&.pay_basis == "contractor"
    end

    def company_workweek_for(company_id, date)
      cache = (@company_workweek_cache ||= {})
      key = [ company_id, date ]
      return cache[key] if cache.key?(key)

      cache[key] = CompanyWorkweek.for_date(company_id, date)
    end

    def employee_work_profile_for(employee_id, date)
      cache = (@employee_work_profile_cache ||= {})
      key = [ employee_id, date ]
      return cache[key] if cache.key?(key)

      cache[key] = if @employee_work_profiles_by_employee_id
        Array(@employee_work_profiles_by_employee_id[employee_id]).find do |profile|
          profile.effective_on <= date && (profile.ends_on.nil? || profile.ends_on >= date)
        end
      else
        EmployeeWorkProfile.for_date(employee_id, date)
      end
    end

    def workweek_start_for(company_id, date)
      ww = company_workweek_for(company_id, date)
      start_weekday = ww&.starts_on_weekday || 0
      date - ((date.wday - start_weekday) % 7).days
    end

    def seconds_to_hours(seconds)
      (seconds.to_d / 3600).round(2).to_f
    end

    def parse_required_positive_id!(raw, code, message)
      str = raw.to_s.strip
      raise Timekeeping::ShiftReview::ValidationError.new(code, message) unless str.match?(/\A[1-9]\d*\z/)

      str.to_i
    end

    def parse_optional_positive_id!(raw, code, message)
      return nil if raw.blank?

      parse_required_positive_id!(raw, code, message)
    end
  end
end
