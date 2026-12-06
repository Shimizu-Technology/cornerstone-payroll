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
  #   Organization (FOR SHARE) -> Company (FOR SHARE, demo-only) ->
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
    WEEKLY_OVERTIME_THRESHOLD_SECONDS = 40 * 3600
    MANIFEST_VERSION = 4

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

        probed_pairs = TimekeepingShift.where(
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

        _fresh_actor, assigned_group_ids = Timekeeping::NativeDayProjection.authorize_preview_actor!(
          organization: locked_organization,
          company: locked_company,
          actor: actor,
          request_method: request_method,
          action_name: action_name
        )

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
            inaccessible_dates: result.inaccessible_dates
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
          "demo_only" => true,
          "persisted" => persist,
          "company_id" => locked_company.id,
          "pay_period_id" => pay_period.id,
          "pay_period_start_date" => pay_period.start_date.iso8601,
          "pay_period_end_date" => pay_period.end_date.iso8601,
          "timezone" => PayrollBusinessClock::TIME_ZONE,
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
        }
      end
    end

    private

    def build_employee_preview_row(company:, employee:, pay_period:, projected_days:, held_days:, inaccessible_dates:)
      period_range = pay_period.start_date..pay_period.end_date
      period_dates = (projected_days.keys + held_days.keys).select { |d| period_range.cover?(d) }.uniq.sort
      return nil if period_dates.empty?

      period_workweek_starts = period_dates.map { |d| workweek_start_for(company.id, d) }.uniq.sort

      day_split_by_date = {}
      workweek_summaries = {}

      projected_by_ww = Hash.new { |h, k| h[k] = [] }
      projected_days.each do |work_date, entry|
        projected_by_ww[entry[:workweek_started_on]] << [ work_date, entry ]
      end

      held_dates_by_ww = Hash.new { |h, k| h[k] = [] }
      held_days.each_key do |work_date|
        held_dates_by_ww[workweek_start_for(company.id, work_date)] << work_date
      end

      inaccessible_dates_by_ww = Hash.new { |h, k| h[k] = [] }
      Array(inaccessible_dates).each do |work_date|
        inaccessible_dates_by_ww[workweek_start_for(company.id, work_date)] << work_date
      end

      period_workweek_starts.each do |ww_start|
        ww_end = ww_start + 6.days
        ww_entries = projected_by_ww[ww_start].sort_by(&:first)

        ww_rows = (ww_start..ww_end).map { |d| CompanyWorkweek.for_date(company.id, d) }
        first_ww_row = ww_rows.first
        workweek_confirmed = ww_rows.all? { |row| row&.confirmed? == true && row.starts_at_minutes.to_i.zero? } &&
          ww_rows.map(&:starts_on_weekday).uniq.size == 1 &&
          ww_rows.all? { |row| row.same_overtime_thresholds_as?(first_ww_row) }
        ww_starts_on_weekday = first_ww_row&.starts_on_weekday || 0
        ww_confirmation_status = workweek_confirmed ? "confirmed" : "needs_confirmation"
        weekly_threshold_hours = first_ww_row&.effective_weekly_overtime_threshold_hours || CompanyWorkweek::DEFAULT_WEEKLY_OVERTIME_THRESHOLD_HOURS
        daily_threshold_hours = first_ww_row&.daily_overtime_threshold_hours&.to_d

        all_profiles_confirmed = ww_entries.all? { |_date, entry| entry[:work_profile_confirmed] == true }
        has_held_or_inaccessible = held_dates_by_ww[ww_start].any? || inaccessible_dates_by_ww[ww_start].any?

        incomplete_reason = if !workweek_confirmed
          "unconfirmed_workweek"
        elsif !all_profiles_confirmed
          "unconfirmed_work_profile"
        elsif has_held_or_inaccessible
          "incomplete_workweek_context"
        end

        ww_worked_total = ww_entries.sum { |_date, entry| entry[:reported_seconds] }

        if incomplete_reason.nil?
          alloc = Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
            day_entries: ww_entries.map do |work_date, entry|
              {
                work_date: work_date,
                exact_seconds: entry[:exact_seconds],
                reported_seconds: entry[:reported_seconds],
                exempt: entry[:work_profile_exempt] == true
              }
            end,
            weekly_threshold_seconds: weekly_threshold_hours.to_r * 3600,
            daily_threshold_seconds: daily_threshold_hours ? (daily_threshold_hours.to_r * 3600) : nil
          )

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
            "overtime_counted_once" => true,
            "crosses_period_boundary" => ww_start < pay_period.start_date || ww_end > pay_period.end_date
          }
        end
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
      manifest_boundary_revisions = projected_days.filter_map do |date, entry|
        next if period_range.cover?(date) || !period_workweek_starts.include?(entry[:workweek_started_on])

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
        projected_by_ww: projected_by_ww,
        day_split_by_date: day_split_by_date,
        allocation_complete: allocation_complete,
        incomplete_reason: first_incomplete_reason,
        regular_seconds: period_regular_seconds,
        overtime_seconds: period_overtime_seconds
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

      differences = build_differences(
        days_payload: days_payload,
        workweek_summaries: workweek_summaries,
        relevant_workweeks: relevant_workweeks,
        compensable_hours: compensable_hours,
        pay_preview: pay_preview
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
      projected_by_ww:,
      day_split_by_date:,
      allocation_complete:,
      incomplete_reason:,
      regular_seconds:,
      overtime_seconds:
    )
      unless allocation_complete
        status = incomplete_reason || "incomplete_workweek_context"
        reason = case status
        when "unconfirmed_workweek"
          "Company workweek must be confirmed before calculating overtime or preview pay."
        when "unconfirmed_work_profile"
          "Employee work profile must be confirmed before calculating overtime or preview pay."
        else
          "Weekly overtime allocation and preview pay are unavailable while the workweek has unapproved or out-of-scope time."
        end
        return suppressed_pay_preview(status, reason)
      end

      period_range = pay_period.start_date..pay_period.end_date
      resolved_by_ww = {}
      all_resolved_entries = []

      period_workweek_starts.each do |ww_start|
        ww_entries = projected_by_ww[ww_start].sort_by(&:first)
        resolved_by_ww[ww_start] = []

        ww_entries.each do |work_date, _entry|
          work_profile = EmployeeWorkProfile.for_date(employee.id, work_date)
          unless work_profile&.confirmed? && work_profile.overtime_status != "needs_review"
            return suppressed_pay_preview(
              "unconfirmed_work_profile",
              "Employee work profile must be confirmed before calculating preview pay."
            )
          end

          comp = employee.payroll_compensation_on(work_date)
          if comp.employment_type != "hourly" || work_profile.pay_basis != "hourly" || work_profile.exempt?
            return suppressed_pay_preview(
              "unsupported_pay_basis",
              "Preview pay estimate is only available for nonexempt hourly workers with verified rate profiles."
            )
          end

          active_rates_on_date = employee.wage_rates_on(work_date)
          if active_rates_on_date.size > 1
            return suppressed_pay_preview(
              "unsupported_mixed_rate",
              "Unverified mixed-rate profile is not supported in Phase 1 native hours preview."
            )
          end

          if active_rates_on_date.one?
            active_rate = active_rates_on_date.first
            rate_on_date = active_rate.rate.to_d
            rate_label = active_rate.label
            wage_rate_id = active_rate.id
          else
            rate_on_date = comp.pay_rate.to_d
            rate_label = "Base Hourly"
            wage_rate_id = nil
          end

          if rate_on_date <= 0
            return suppressed_pay_preview(
              "missing_hourly_rate",
              "No verified hourly rate is configured for preview pay calculation."
            )
          end

          split = day_split_by_date.fetch(work_date)
          resolved = {
            work_date: work_date,
            workweek_started_on: ww_start,
            in_period: period_range.cover?(work_date),
            rate: rate_on_date,
            label: rate_label,
            employee_wage_rate_id: wage_rate_id,
            worked_seconds: split[:worked_seconds],
            regular_seconds: split[:regular_seconds],
            overtime_seconds: split[:overtime_seconds]
          }
          resolved_by_ww[ww_start] << resolved
          all_resolved_entries << resolved
        end
      end

      worked_entries = all_resolved_entries.select { |entry| entry[:worked_seconds].positive? }
      distinct_rates = (worked_entries.any? ? worked_entries : all_resolved_entries).map { |entry| entry[:rate] }.uniq

      rate_segments = build_rate_segments(resolved_by_ww)
      workweek_calcs, total_period_straight_r, total_period_ot_premium_r = build_workweek_rate_calculations(resolved_by_ww)

      if distinct_rates.size <= 1
        rate = distinct_rates.first || 0.to_d
        regular_pay = ((regular_seconds.to_d / 3600) * rate).round(2)
        overtime_pay = ((overtime_seconds.to_d / 3600) * rate * 1.5.to_d).round(2)
        straight_time_pay = (((regular_seconds + overtime_seconds).to_d / 3600) * rate).round(2)
        ot_premium_pay = ((overtime_seconds.to_d / 3600) * rate * 0.5.to_d).round(2)
        gross_pay = (regular_pay + overtime_pay).round(2)

        return {
          "supported" => true,
          "rate_profile_status" => "verified_single_rate",
          "calculation_method" => "single_rate",
          "suppression_reason" => nil,
          "pay_rate" => rate.to_f,
          "effective_regular_rate" => rate.to_f,
          "estimated_straight_time_pay" => straight_time_pay.to_f,
          "estimated_overtime_premium_pay" => ot_premium_pay.to_f,
          "estimated_regular_pay" => regular_pay.to_f,
          "estimated_overtime_pay" => overtime_pay.to_f,
          "estimated_gross_pay" => gross_pay.to_f,
          "rate_segments" => rate_segments,
          "workweek_rate_calculations" => workweek_calcs
        }
      end

      # Covered mixed-rate profile: 29 CFR §778.115 weighted average weekly regular rate.
      # Period pay = exact straight-time earnings for period days + 0.5x workweek weighted
      # regular rate on period overtime hours, rounded to cents at final aggregation.
      straight_time_pay = total_period_straight_r.to_d(12).round(2)
      ot_premium_pay = total_period_ot_premium_r.to_d(12).round(2)
      gross_pay = (straight_time_pay + ot_premium_pay).round(2)

      period_total_seconds = regular_seconds + overtime_seconds
      effective_regular_rate = if workweek_calcs.one?
        workweek_calcs.first["effective_regular_rate"]
      elsif period_total_seconds.positive?
        (total_period_straight_r / Rational(period_total_seconds, 3600)).to_d(12).round(4).to_f
      end

      {
        "supported" => true,
        "rate_profile_status" => "verified_mixed_rate_weighted",
        "calculation_method" => "weighted_average_29_cfr_778_115",
        "suppression_reason" => nil,
        "pay_rate" => nil,
        "effective_regular_rate" => effective_regular_rate,
        "estimated_straight_time_pay" => straight_time_pay.to_f,
        "estimated_overtime_premium_pay" => ot_premium_pay.to_f,
        "estimated_regular_pay" => straight_time_pay.to_f,
        "estimated_overtime_pay" => ot_premium_pay.to_f,
        "estimated_gross_pay" => gross_pay.to_f,
        "rate_segments" => rate_segments,
        "workweek_rate_calculations" => workweek_calcs
      }
    end

    def build_rate_segments(resolved_by_ww)
      segments = []
      resolved_by_ww.keys.sort.each do |ww_start|
        grouped = resolved_by_ww[ww_start].select { |entry| entry[:worked_seconds].positive? }
          .group_by { |entry| [ entry[:rate], entry[:label], entry[:employee_wage_rate_id] ] }

        grouped.keys.sort_by { |rate, label, id| [ rate, label.to_s, id.to_i ] }.each do |key|
          rate, label, wage_rate_id = key
          entries = grouped.fetch(key)
          ww_seconds = entries.sum { |e| e[:worked_seconds] }
          period_seconds = entries.sum { |e| e[:in_period] ? e[:worked_seconds] : 0 }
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
            "period_straight_time_pay" => period_straight_r.to_d(12).round(2).to_f,
            "dates" => entries.map { |e| e[:work_date].iso8601 }.sort
          }
        end
      end
      segments
    end

    def build_workweek_rate_calculations(resolved_by_ww)
      calculations = []
      total_period_straight_r = 0r
      total_period_ot_premium_r = 0r

      resolved_by_ww.keys.sort.each do |ww_start|
        entries = resolved_by_ww[ww_start]
        ww_worked_sec = entries.sum { |e| e[:worked_seconds] }
        ww_ot_sec = entries.sum { |e| e[:overtime_seconds] }
        ww_straight_r = entries.sum(0r) { |e| Rational(e[:worked_seconds], 3600) * e[:rate].to_r }
        ww_effective_rate_r = ww_worked_sec.positive? ? (ww_straight_r / Rational(ww_worked_sec, 3600)) : 0r

        period_entries = entries.select { |e| e[:in_period] }
        period_ww_worked_sec = period_entries.sum { |e| e[:worked_seconds] }
        period_ww_ot_sec = period_entries.sum { |e| e[:overtime_seconds] }
        period_ww_straight_r = period_entries.sum(0r) { |e| Rational(e[:worked_seconds], 3600) * e[:rate].to_r }
        period_ww_ot_premium_r = Rational(1, 2) * ww_effective_rate_r * Rational(period_ww_ot_sec, 3600)

        total_period_straight_r += period_ww_straight_r
        total_period_ot_premium_r += period_ww_ot_premium_r

        calculations << {
          "workweek_started_on" => ww_start.iso8601,
          "workweek_ended_on" => (ww_start + 6.days).iso8601,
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
          "period_straight_time_pay" => period_ww_straight_r.to_d(12).round(2).to_f,
          "period_overtime_premium_pay" => period_ww_ot_premium_r.to_d(12).round(2).to_f
        }
      end

      [ calculations, total_period_straight_r, total_period_ot_premium_r ]
    end

    def build_differences(days_payload:, workweek_summaries:, relevant_workweeks:, compensable_hours:, pay_preview:)
      differences = []

      days_payload.each do |day|
        next unless %w[approved_projected approved_unprojected].include?(day["status"])

        work_date = day["work_date"]
        ww_start_str = day["workweek_started_on"]
        ww_summary = workweek_summaries[Date.iso8601(ww_start_str)]
        crosses_cutoff = ww_summary&.fetch("crosses_period_boundary", false) == true

        breaks = day["break_summary"] || {}
        paid_rest_sec = breaks["paid_rest_seconds"].to_i
        if paid_rest_sec.positive?
          differences << {
            "code" => "paid_rest_included_as_work",
            "category" => "paid_break",
            "severity" => "info",
            "work_date" => work_date,
            "workweek_started_on" => ww_start_str,
            "compensable_preserved" => true,
            "payable_impact" => "included_in_compensable_hours",
            "summary" => "Paid rest (#{(paid_rest_sec / 60.0).round}m) counted as compensable worked time (not deducted).",
            "details" => {
              "paid_rest_seconds" => paid_rest_sec,
              "paid_rest_minutes" => (paid_rest_sec / 60.0).round
            }
          }
        end

        on_duty_meal_sec = breaks["on_duty_meal_seconds"].to_i
        if on_duty_meal_sec.positive?
          differences << {
            "code" => "on_duty_meal_included_as_work",
            "category" => "paid_break",
            "severity" => "info",
            "work_date" => work_date,
            "workweek_started_on" => ww_start_str,
            "compensable_preserved" => true,
            "payable_impact" => "included_in_compensable_hours",
            "summary" => "On-duty meal (#{(on_duty_meal_sec / 60.0).round}m) counted as compensable worked time (not deducted).",
            "details" => {
              "on_duty_meal_seconds" => on_duty_meal_sec,
              "on_duty_meal_minutes" => (on_duty_meal_sec / 60.0).round
            }
          }
        end

        waiver = day["meal_waiver"]
        if waiver && waiver["status"] != "none"
          case waiver["status"]
          when "qualifying_effective"
            differences << {
              "code" => "meal_waiver_eligible_effective",
              "category" => "meal_waiver",
              "severity" => "info",
              "work_date" => work_date,
              "workweek_started_on" => ww_start_str,
              "compensable_preserved" => true,
              "payable_impact" => "included_in_compensable_hours",
              "summary" => "Documented mutual meal waiver verified for workday <= 6h; full worked time preserved.",
              "details" => {
                "status" => waiver["status"],
                "worked_seconds" => day["worked_seconds"],
                "worked_hours" => day["worked_hours"]
              }
            }
          when "ineligible_over_6h"
            differences << {
              "code" => "meal_waiver_ineligible_over_6h",
              "category" => "meal_waiver",
              "severity" => "exception",
              "work_date" => work_date,
              "workweek_started_on" => ww_start_str,
              "compensable_preserved" => true,
              "payable_impact" => "included_in_compensable_hours",
              "summary" => "Meal waiver attempted on workday over 6h is ineligible; exception flagged while compensable worked time remains preserved.",
              "details" => {
                "status" => waiver["status"],
                "worked_seconds" => day["worked_seconds"],
                "worked_hours" => day["worked_hours"]
              }
            }
          else
            differences << {
              "code" => "meal_waiver_incomplete",
              "category" => "meal_waiver",
              "severity" => "warning",
              "work_date" => work_date,
              "workweek_started_on" => ww_start_str,
              "compensable_preserved" => true,
              "payable_impact" => "included_in_compensable_hours",
              "summary" => "Meal waiver documentation incomplete (#{waiver['status']}); compensable worked time remains preserved.",
              "details" => {
                "status" => waiver["status"],
                "worked_seconds" => day["worked_seconds"],
                "worked_hours" => day["worked_hours"]
              }
            }
          end
        end

        split_shift = day["split_shift"]
        if split_shift && split_shift["detected"]
          span_seconds = split_shift["span_seconds"]
          span_hours = span_seconds ? seconds_to_hours(span_seconds) : nil
          overnight = split_shift["overnight"] == true

          if split_shift["exceeds_14_hours"]
            approved = split_shift["emergency_approved"] == true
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

            differences << {
              "code" => code,
              "category" => "split_shift",
              "severity" => approved ? "warning" : "exception",
              "work_date" => work_date,
              "workweek_started_on" => ww_start_str,
              "compensable_preserved" => true,
              "payable_impact" => "included_in_compensable_hours",
              "summary" => summary,
              "details" => {
                "overnight" => overnight,
                "span_seconds" => span_seconds,
                "span_hours" => span_hours,
                "exceeds_14_hours" => true,
                "emergency_recorded" => split_shift["emergency_recorded"] == true,
                "emergency_approved" => approved
              }
            }
          elsif overnight
            differences << {
              "code" => "overnight_split_shift_within_14h",
              "category" => "split_shift",
              "severity" => "info",
              "work_date" => work_date,
              "workweek_started_on" => ww_start_str,
              "compensable_preserved" => true,
              "payable_impact" => "included_in_compensable_hours",
              "summary" => "Overnight split shift spanning Guam dates within 14h span (#{span_hours}h); compensable worked time preserved.",
              "details" => {
                "overnight" => true,
                "span_seconds" => span_seconds,
                "span_hours" => span_hours,
                "exceeds_14_hours" => false
              }
            }
          end
        end

        ot_disp = day["overtime_disposition"]
        if ot_disp && ot_disp["any_pending"]
          cutoff_note = crosses_cutoff ? " across pay-period cutoff" : ""
          differences << {
            "code" => "overtime_authorization_pending_preserved",
            "category" => "overtime_authorization",
            "severity" => "warning",
            "work_date" => work_date,
            "workweek_started_on" => ww_start_str,
            "compensable_preserved" => true,
            "payable_impact" => "included_in_compensable_hours",
            "summary" => "Overtime authorization is pending#{cutoff_note}; known compensable overtime remains included for payment by deadline.",
            "details" => {
              "overtime_authorization_status" => "pending",
              "overtime_seconds" => day["overtime_seconds"],
              "overtime_hours" => day["overtime_hours"],
              "crosses_period_boundary" => crosses_cutoff
            }
          }
        end

        if ot_disp && ot_disp["any_denied_unauthorized"]
          cutoff_note = crosses_cutoff ? " across pay-period cutoff" : ""
          differences << {
            "code" => "overtime_authorization_denied_preserved",
            "category" => "overtime_authorization",
            "severity" => "exception",
            "work_date" => work_date,
            "workweek_started_on" => ww_start_str,
            "compensable_preserved" => true,
            "payable_impact" => "included_in_compensable_hours",
            "summary" => "Overtime authorization was denied as unauthorized#{cutoff_note}; known compensable overtime remains included for payment by deadline.",
            "details" => {
              "overtime_authorization_status" => "denied_unauthorized",
              "overtime_seconds" => day["overtime_seconds"],
              "overtime_hours" => day["overtime_hours"],
              "crosses_period_boundary" => crosses_cutoff
            }
          }
        end
      end

      relevant_workweeks.each do |ww|
        next unless ww["allocation_complete"] && ww["daily_overtime_threshold_hours"].present? && ww["daily_overtime_seconds"].to_i.positive?

        differences << {
          "code" => "daily_overtime_applied",
          "category" => "overtime_threshold",
          "severity" => "info",
          "work_date" => nil,
          "workweek_started_on" => ww["workweek_started_on"],
          "compensable_preserved" => true,
          "payable_impact" => "included_in_compensable_hours",
          "summary" => "Configured #{ww['daily_overtime_threshold_hours']}h daily / #{ww['weekly_overtime_threshold_hours']}h weekly overtime thresholds applied without pyramiding " \
                       "(#{ww['daily_overtime_hours']}h daily OT + #{ww['weekly_overtime_hours']}h weekly OT = #{ww['overtime_hours']}h total OT counted once).",
          "details" => {
            "daily_overtime_threshold_hours" => ww["daily_overtime_threshold_hours"],
            "weekly_overtime_threshold_hours" => ww["weekly_overtime_threshold_hours"],
            "daily_overtime_seconds" => ww["daily_overtime_seconds"],
            "weekly_overtime_seconds" => ww["weekly_overtime_seconds"],
            "total_overtime_seconds" => ww["overtime_seconds"],
            "daily_overtime_hours" => ww["daily_overtime_hours"],
            "weekly_overtime_hours" => ww["weekly_overtime_hours"],
            "total_overtime_hours" => ww["overtime_hours"],
            "overtime_counted_once" => true
          }
        }
      end

      if pay_preview["rate_profile_status"] == "verified_mixed_rate_weighted"
        differences << {
          "code" => "mixed_rate_weighted_average_applied",
          "category" => "wage_rate",
          "severity" => "info",
          "work_date" => nil,
          "workweek_started_on" => nil,
          "compensable_preserved" => true,
          "payable_impact" => "weighted_regular_rate_applied",
          "summary" => "Verified mixed-rate workweek evaluated using 29 CFR §778.115 weighted average regular rate " \
                       "($#{format('%.4f', pay_preview['effective_regular_rate'].to_f)}/hr).",
          "details" => {
            "effective_regular_rate" => pay_preview["effective_regular_rate"],
            "calculation_method" => pay_preview["calculation_method"],
            "segment_count" => Array(pay_preview["rate_segments"]).length,
            "estimated_straight_time_pay" => pay_preview["estimated_straight_time_pay"],
            "estimated_overtime_premium_pay" => pay_preview["estimated_overtime_premium_pay"],
            "estimated_gross_pay" => pay_preview["estimated_gross_pay"]
          }
        }
      elsif !pay_preview["supported"]
        differences << {
          "code" => "pay_preview_suppressed_hours_preserved",
          "category" => "wage_rate",
          "severity" => "warning",
          "work_date" => nil,
          "workweek_started_on" => nil,
          "compensable_preserved" => true,
          "payable_impact" => "pay_preview_suppressed_hours_preserved",
          "summary" => "Pay preview suppressed (#{pay_preview['rate_profile_status']}): #{pay_preview['suppression_reason']} " \
                       "Compensable worked hours remain preserved for review and payment.",
          "details" => {
            "rate_profile_status" => pay_preview["rate_profile_status"],
            "suppression_reason" => pay_preview["suppression_reason"],
            "preserved_total_hours" => compensable_hours["total_hours"],
            "preserved_regular_hours" => compensable_hours["regular_hours"],
            "preserved_overtime_hours" => compensable_hours["overtime_hours"]
          }
        }
      end

      differences.sort_by { |d| [ d["work_date"].to_s, d["workweek_started_on"].to_s, d["category"], d["code"] ] }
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

    def workweek_start_for(company_id, date)
      ww = CompanyWorkweek.for_date(company_id, date)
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
