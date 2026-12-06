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
    MANIFEST_VERSION = 3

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

      DailyTimeRecord.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = Organization.lock("FOR SHARE").find(company.organization_id)
            locked_company = Company.lock("FOR SHARE").find(company.id)
            unless locked_company.organization_id == locked_organization.id &&
                locked_organization.active? && locked_company.active? &&
                locked_company.operating? && !locked_company.practice_copy? &&
                locked_company.demo?
              raise Timekeeping::ShiftReview::ForbiddenError
            end

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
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

              probed_subject_ids = probed_pairs.map(&:first).compact.uniq.sort
              probed_employee_ids = probed_pairs.map(&:last).compact.uniq.sort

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

              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              locked_company.company_assignments.where(user_id: fresh_actor&.id).order(:id).lock("FOR SHARE").load
              fresh_actor.association(:organization).target = locked_organization if fresh_actor&.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor&.company_id == locked_company.id

              unless Timekeeping::ShiftReview.can_review_company?(
                user: fresh_actor,
                company: locked_company,
                request_method: request_method,
                action_name: action_name,
                controller_path: CONTROLLER_PATH
              ) && StaffRolePolicy.allowed?(fresh_actor, :payroll_operations)
                raise Timekeeping::ShiftReview::ForbiddenError.new(
                  "review_unauthorized",
                  "You are not authorized to preview native timekeeping hours for this company."
                )
              end

              assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(
                company: locked_company,
                actor: fresh_actor,
                lock: "FOR SHARE"
              )
              if assigned_group_ids.empty?
                raise Timekeeping::ShiftReview::ForbiddenError.new(
                  "reviewer_scope_required",
                  "You are not assigned to any timekeeping review group for this company."
                )
              end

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
        end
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
        workweek_confirmed = ww_rows.all? { |row| row&.confirmed? == true && row.starts_at_minutes.to_i.zero? } &&
          ww_rows.map(&:starts_on_weekday).uniq.size == 1
        ww_starts_on_weekday = ww_rows.first&.starts_on_weekday || 0
        ww_confirmation_status = workweek_confirmed ? "confirmed" : "needs_confirmation"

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
          cumulative_exact = 0r
          ww_regular_total = 0
          ww_overtime_total = 0
          ww_exact_overtime = false

          ww_entries.each do |work_date, entry|
            exact_sec = entry[:exact_seconds]
            reported_sec = entry[:reported_seconds]
            exempt = entry[:work_profile_exempt] == true

            if exempt
              reg_exact = exact_sec
              ot_exact = 0r
            else
              reg_exact = [ [ WEEKLY_OVERTIME_THRESHOLD_SECONDS.to_r - cumulative_exact, 0r ].max, exact_sec ].min
              ot_exact = [ exact_sec - reg_exact, 0r ].max
            end

            cumulative_exact += exact_sec
            reported_ot = ot_exact.round
            reported_reg = [ reported_sec - reported_ot, 0 ].max
            ww_exact_overtime ||= ot_exact.positive?

            ww_regular_total += reported_reg
            ww_overtime_total += reported_ot

            day_split_by_date[work_date] = {
              allocation_complete: true,
              worked_seconds: reported_sec,
              regular_seconds: reported_reg,
              overtime_seconds: reported_ot,
              exact_overtime: ot_exact.positive?
            }
          end

          workweek_summaries[ww_start] = {
            "workweek_started_on" => ww_start.iso8601,
            "workweek_ended_on" => ww_end.iso8601,
            "starts_on_weekday" => ww_starts_on_weekday,
            "confirmation_status" => ww_confirmation_status,
            "allocation_complete" => true,
            "incomplete_reason" => nil,
            "worked_seconds" => ww_worked_total,
            "regular_seconds" => ww_regular_total,
            "overtime_seconds" => ww_overtime_total,
            "worked_hours" => seconds_to_hours(ww_worked_total),
            "regular_hours" => seconds_to_hours(ww_regular_total),
            "overtime_hours" => seconds_to_hours(ww_overtime_total),
            "exact_overtime" => ww_exact_overtime,
            "crosses_period_boundary" => ww_start < pay_period.start_date || ww_end > pay_period.end_date
          }
        else
          ww_entries.each do |work_date, entry|
            day_split_by_date[work_date] = {
              allocation_complete: false,
              worked_seconds: entry[:reported_seconds],
              regular_seconds: nil,
              overtime_seconds: nil,
              exact_overtime: nil
            }
          end

          workweek_summaries[ww_start] = {
            "workweek_started_on" => ww_start.iso8601,
            "workweek_ended_on" => ww_end.iso8601,
            "starts_on_weekday" => ww_starts_on_weekday,
            "confirmation_status" => ww_confirmation_status,
            "allocation_complete" => false,
            "incomplete_reason" => incomplete_reason,
            "worked_seconds" => ww_worked_total,
            "regular_seconds" => nil,
            "overtime_seconds" => nil,
            "worked_hours" => seconds_to_hours(ww_worked_total),
            "regular_hours" => nil,
            "overtime_hours" => nil,
            "exact_overtime" => nil,
            "crosses_period_boundary" => ww_start < pay_period.start_date || ww_end > pay_period.end_date
          }
        end
      end

      relevant_workweeks = period_workweek_starts.filter_map { |ww| workweek_summaries[ww] }
      all_workweeks_complete = relevant_workweeks.any? && relevant_workweeks.all? { |ww| ww["allocation_complete"] == true }
      first_incomplete_reason = relevant_workweeks.find { |ww| ww["allocation_complete"] == false }&.fetch("incomplete_reason")

      period_regular_seconds = 0
      period_overtime_seconds = 0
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
            "worked_hours" => seconds_to_hours(split[:worked_seconds]),
            "regular_hours" => split[:regular_seconds] ? seconds_to_hours(split[:regular_seconds]) : nil,
            "overtime_hours" => split[:overtime_seconds] ? seconds_to_hours(split[:overtime_seconds]) : nil,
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
            "worked_hours" => 0.0,
            "regular_hours" => nil,
            "overtime_hours" => nil,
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
        "total_seconds" => period_worked_seconds,
        "regular_hours" => allocation_complete ? seconds_to_hours(period_regular_seconds) : nil,
        "overtime_hours" => allocation_complete ? seconds_to_hours(period_overtime_seconds) : nil,
        "total_hours" => seconds_to_hours(period_worked_seconds)
      }

      pay_preview = build_pay_preview(
        employee: employee,
        worked_dates: period_workweek_starts.flat_map { |week| projected_by_ww[week].map(&:first) },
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

      manifest_employee_evidence = {
        "employee_id" => employee.id,
        "compensable_hours" => compensable_hours,
        "pay_preview" => pay_preview,
        "review_disposition" => review_disposition,
        "workweeks" => relevant_workweeks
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
          "days" => days_payload
        },
        manifest_revisions: manifest_revisions,
        manifest_boundary_revisions: manifest_boundary_revisions,
        manifest_pending_days: manifest_pending_days,
        manifest_held_days: manifest_held_days,
        manifest_employee_evidence: manifest_employee_evidence
      }
    end

    def build_pay_preview(employee:, worked_dates:, allocation_complete:, incomplete_reason:, regular_seconds:, overtime_seconds:)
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

      effective_rates = []
      worked_dates.each do |work_date|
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
            "Preview pay estimate is only available for single-rate nonexempt hourly workers."
          )
        end

        active_rates_on_date = employee.wage_rates_on(work_date)
        if active_rates_on_date.size > 1
          return suppressed_pay_preview(
            "unsupported_mixed_rate",
            "Unverified mixed-rate profile is not supported in Phase 1 native hours preview."
          )
        end

        rate_on_date = if active_rates_on_date.one?
          active_rates_on_date.first.rate.to_d
        else
          comp.pay_rate.to_d
        end

        if rate_on_date <= 0
          return suppressed_pay_preview(
            "missing_hourly_rate",
            "No verified hourly rate is configured for preview pay calculation."
          )
        end

        effective_rates << rate_on_date
      end

      distinct_rates = effective_rates.uniq
      if distinct_rates.size > 1
        return suppressed_pay_preview(
          "unsupported_mixed_rate",
          "Multiple effective hourly rates in the previewed workweeks are not supported in Phase 1."
        )
      end

      rate = distinct_rates.first
      regular_pay = ((regular_seconds.to_d / 3600) * rate).round(2)
      overtime_pay = ((overtime_seconds.to_d / 3600) * rate * 1.5.to_d).round(2)
      gross_pay = (regular_pay + overtime_pay).round(2)

      {
        "supported" => true,
        "rate_profile_status" => "verified_single_rate",
        "suppression_reason" => nil,
        "pay_rate" => rate.to_f,
        "estimated_regular_pay" => regular_pay.to_f,
        "estimated_overtime_pay" => overtime_pay.to_f,
        "estimated_gross_pay" => gross_pay.to_f
      }
    end

    def suppressed_pay_preview(status, reason)
      {
        "supported" => false,
        "rate_profile_status" => status,
        "suppression_reason" => reason,
        "pay_rate" => nil,
        "estimated_regular_pay" => nil,
        "estimated_overtime_pay" => nil,
        "estimated_gross_pay" => nil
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
