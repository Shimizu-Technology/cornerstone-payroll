# frozen_string_literal: true

require "digest"

module Timekeeping
  # Preview-only internal source adapter for the existing Payroll Hours
  # Worksheet. Reads and projects approved native timekeeping days onto
  # DailyTimeRecord (`ledger_key: "native_clock"`, `source: "native_clock"`)
  # and returns an immutable revision manifest with day-level policy traces.
  #
  # Strictly non-payable: never mutates PayrollItem, PayrollTimeAllocation,
  # PayPeriod, partner connectors, exports, or payment paths.
  class NativeHoursWorksheetPreview
    ADAPTER_KEY = "native_clock_preview"
    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY
    WEEKLY_OVERTIME_THRESHOLD_SECONDS = 40 * 3600
    MANIFEST_VERSION = 1

    def initialize(projection: Timekeeping::NativeDayProjection.new)
      @projection = projection
    end

    def preview(company:, actor:, pay_period_id:, employee_id: nil, now: Time.current.floor(6))
      raise Timekeeping::ShiftReview::ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      parsed_pay_period_id = parse_required_positive_id!(pay_period_id, "invalid_pay_period_id", "Supply a valid pay period ID.")
      parsed_employee_id = parse_optional_positive_id!(employee_id, "invalid_employee_id", "Supply a valid employee ID.")

      context = authorize_and_resolve_context!(
        company: company,
        actor: actor,
        pay_period_id: parsed_pay_period_id,
        employee_id: parsed_employee_id
      )

      locked_company = context[:company]
      pay_period = context[:pay_period]
      assigned_group_ids = context[:assigned_group_ids]
      expanded_start = context[:expanded_start]
      expanded_end = context[:expanded_end]
      subject_ids = context[:subject_ids]

      employee_rows = []
      manifest_revisions = []
      manifest_held_days = []

      subject_ids.each do |subject_id|
        result = @projection.project_subject_days!(
          company: locked_company,
          clock_subject_id: subject_id,
          start_date: expanded_start,
          end_date: expanded_end,
          assigned_group_ids: assigned_group_ids,
          now: now
        )
        next unless result.employee_id

        employee = Employee.where(company_id: locked_company.id)
          .includes(:employee_wage_rates)
          .find_by(id: result.employee_id)
        next unless employee

        row = build_employee_preview_row(
          employee: employee,
          pay_period: pay_period,
          projected_days: result.projected_days,
          held_days: result.held_days
        )
        next unless row

        employee_rows << row[:payload]
        manifest_revisions.concat(row[:manifest_revisions])
        manifest_held_days.concat(row[:manifest_held_days])
      end

      employee_rows.sort_by! { |r| [ r["employee_name"].downcase, r["employee_id"] ] }
      manifest_revisions.sort_by! { |r| [ r["employee_id"], r["work_date"], r["daily_time_record_id"] ] }
      manifest_held_days.sort_by! { |r| [ r["employee_id"], r["work_date"] ] }

      manifest_digest = Digest::SHA256.hexdigest(JSON.generate({
        adapter_key: ADAPTER_KEY,
        manifest_version: MANIFEST_VERSION,
        company_id: locked_company.id,
        pay_period_id: pay_period.id,
        pay_period_start_date: pay_period.start_date.iso8601,
        pay_period_end_date: pay_period.end_date.iso8601,
        daily_time_record_revisions: manifest_revisions,
        held_days: manifest_held_days
      }))

      {
        "adapter_key" => ADAPTER_KEY,
        "preview_only" => true,
        "payable" => false,
        "authority_level" => "preview_only",
        "demo_only" => true,
        "company_id" => locked_company.id,
        "pay_period_id" => pay_period.id,
        "pay_period_start_date" => pay_period.start_date.iso8601,
        "pay_period_end_date" => pay_period.end_date.iso8601,
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "manifest" => {
          "manifest_version" => MANIFEST_VERSION,
          "manifest_digest" => manifest_digest,
          "projected_day_count" => manifest_revisions.length,
          "held_day_count" => manifest_held_days.length,
          "daily_time_record_revisions" => manifest_revisions,
          "held_days" => manifest_held_days,
          "generated_at" => now.utc.iso8601(6)
        },
        "employees" => employee_rows
      }
    end

    private

    def authorize_and_resolve_context!(company:, actor:, pay_period_id:, employee_id:)
      PayPeriod.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = Organization.lock("FOR SHARE").find(company.organization_id)
            locked_company = Company.lock("FOR SHARE").find(company.id)
            unless locked_company.organization_id == locked_organization.id &&
                locked_organization.active? && locked_company.active? &&
                locked_company.operating? && !locked_company.practice_copy?
              raise Timekeeping::ShiftReview::ForbiddenError
            end

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |_activation|
              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              locked_company.company_assignments.where(user_id: fresh_actor&.id).lock("FOR SHARE").load
              fresh_actor.association(:organization).target = locked_organization if fresh_actor&.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor&.company_id == locked_company.id

              unless Timekeeping::ShiftReview.can_review_company?(
                user: fresh_actor,
                company: locked_company,
                request_method: "GET",
                action_name: "show",
                controller_path: "api/v1/admin/timekeeping_native_hours_previews"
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

              pay_period = PayPeriod.where(company_id: locked_company.id).find_by(id: pay_period_id)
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
              subjects_scope = subjects_scope.where(employee_id: employee_id) if employee_id.present?

              subject_ids_with_shifts = TimekeepingShift.where(
                company_id: locked_company.id,
                clock_subject_id: subjects_scope.select(:id)
              ).overlapping_raw_or_effective_interval(window_start, window_end)
                .distinct
                .pluck(:clock_subject_id)
                .sort

              {
                company: locked_company,
                pay_period: pay_period,
                assigned_group_ids: assigned_group_ids,
                expanded_start: expanded_start,
                expanded_end: expanded_end,
                subject_ids: subject_ids_with_shifts
              }
            end
          end
        end
      end
    end

    def build_employee_preview_row(employee:, pay_period:, projected_days:, held_days:)
      period_range = pay_period.start_date..pay_period.end_date

      # Allocate regular vs overtime seconds per Guam workweek across the full
      # expanded workweeks so overtime across a Guam workweek boundary is exact.
      day_split_by_date = {}
      workweek_summaries = {}

      records_by_workweek = projected_days.values
        .map { |entry| entry[:record] }
        .sort_by(&:work_date)
        .group_by(&:workweek_started_on)

      records_by_workweek.keys.sort.each do |ww_start|
        ww_records = records_by_workweek[ww_start]
        cumulative = 0
        ww_worked_total = 0
        ww_regular_total = 0
        ww_overtime_total = 0
        ww_starts_on_weekday = ww_records.first.projection_evidence["workweek_starts_on_weekday"] || 0

        ww_records.each do |record|
          evidence = record.projection_evidence || {}
          worked_sec = evidence["worked_seconds"].to_i
          exempt = evidence.dig("work_profile", "exempt") == true

          if exempt
            reg_sec = worked_sec
            ot_sec = 0
          else
            reg_sec = [ [ WEEKLY_OVERTIME_THRESHOLD_SECONDS - cumulative, 0 ].max, worked_sec ].min
            ot_sec = [ worked_sec - reg_sec, 0 ].max
          end

          cumulative += worked_sec
          ww_worked_total += worked_sec
          ww_regular_total += reg_sec
          ww_overtime_total += ot_sec

          day_split_by_date[record.work_date] = {
            worked_seconds: worked_sec,
            regular_seconds: reg_sec,
            overtime_seconds: ot_sec
          }
        end

        ww_end = ww_start + 6.days
        workweek_summaries[ww_start] = {
          "workweek_started_on" => ww_start.iso8601,
          "workweek_ended_on" => ww_end.iso8601,
          "starts_on_weekday" => ww_starts_on_weekday,
          "worked_seconds" => ww_worked_total,
          "regular_seconds" => ww_regular_total,
          "overtime_seconds" => ww_overtime_total,
          "worked_hours" => seconds_to_hours(ww_worked_total),
          "regular_hours" => seconds_to_hours(ww_regular_total),
          "overtime_hours" => seconds_to_hours(ww_overtime_total),
          "crosses_period_boundary" => ww_start < pay_period.start_date || ww_end > pay_period.end_date
        }
      end

      period_dates = (projected_days.keys + held_days.keys).select { |d| period_range.cover?(d) }.uniq.sort
      return nil if period_dates.empty?

      period_regular_seconds = 0
      period_overtime_seconds = 0
      period_worked_seconds = 0
      ot_statuses = []
      days_payload = []
      manifest_revisions = []
      manifest_held_days = []

      period_dates.each do |work_date|
        if projected_days.key?(work_date)
          entry = projected_days[work_date]
          record = entry[:record]
          evidence = record.projection_evidence || {}
          split = day_split_by_date.fetch(work_date)

          period_worked_seconds += split[:worked_seconds]
          period_regular_seconds += split[:regular_seconds]
          period_overtime_seconds += split[:overtime_seconds]

          day_ot_statuses = Array(evidence.dig("overtime_disposition", "statuses"))
          ot_statuses.concat(day_ot_statuses)

          days_payload << {
            "work_date" => work_date.iso8601,
            "workweek_started_on" => record.workweek_started_on.iso8601,
            "status" => "approved_projected",
            "daily_time_record_id" => record.id,
            "revision" => record.revision,
            "supersedes_id" => record.supersedes_id,
            "ledger_key" => record.ledger_key,
            "source" => record.source,
            "projection_fingerprint" => record.projection_fingerprint,
            "replayed" => entry[:replayed],
            "worked_seconds" => split[:worked_seconds],
            "regular_seconds" => split[:regular_seconds],
            "overtime_seconds" => split[:overtime_seconds],
            "worked_hours" => seconds_to_hours(split[:worked_seconds]),
            "regular_hours" => seconds_to_hours(split[:regular_seconds]),
            "overtime_hours" => seconds_to_hours(split[:overtime_seconds]),
            "break_summary" => evidence["break_summary"],
            "meal_waiver" => evidence["meal_waiver"],
            "split_shift" => evidence["split_shift"],
            "overtime_disposition" => evidence["overtime_disposition"],
            "contributing_shifts" => evidence["contributing_shifts"]
          }

          manifest_revisions << {
            "employee_id" => employee.id,
            "work_date" => work_date.iso8601,
            "daily_time_record_id" => record.id,
            "revision" => record.revision,
            "supersedes_id" => record.supersedes_id,
            "projection_fingerprint" => record.projection_fingerprint
          }
        elsif held_days.key?(work_date)
          held = held_days[work_date]
          days_payload << {
            "work_date" => work_date.iso8601,
            "workweek_started_on" => workweek_start_for(employee.company_id, work_date).iso8601,
            "status" => held[:status],
            "hold_reasons" => held[:hold_reasons],
            "daily_time_record_id" => nil,
            "revision" => nil,
            "supersedes_id" => nil,
            "ledger_key" => DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
            "source" => DailyTimeRecord::NATIVE_CLOCK_SOURCE,
            "projection_fingerprint" => nil,
            "replayed" => false,
            "worked_seconds" => 0,
            "regular_seconds" => 0,
            "overtime_seconds" => 0,
            "worked_hours" => 0.0,
            "regular_hours" => 0.0,
            "overtime_hours" => 0.0,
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
      pay_preview = build_pay_preview(
        employee: employee,
        regular_seconds: period_regular_seconds,
        overtime_seconds: period_overtime_seconds
      )

      period_workweek_starts = period_dates.map { |d| workweek_start_for(employee.company_id, d) }.uniq.sort
      relevant_workweeks = period_workweek_starts.filter_map { |ww| workweek_summaries[ww] }

      {
        payload: {
          "employee_id" => employee.id,
          "employee_name" => employee.full_name,
          "employment_type" => employee.employment_type,
          "compensable_hours" => {
            "regular_seconds" => period_regular_seconds,
            "overtime_seconds" => period_overtime_seconds,
            "total_seconds" => period_worked_seconds,
            "regular_hours" => seconds_to_hours(period_regular_seconds),
            "overtime_hours" => seconds_to_hours(period_overtime_seconds),
            "total_hours" => seconds_to_hours(period_worked_seconds)
          },
          "pay_preview" => pay_preview,
          "review_disposition" => {
            "all_days_approved" => manifest_held_days.empty?,
            "approved_day_count" => manifest_revisions.length,
            "held_day_count" => manifest_held_days.length,
            "overtime_authorization_statuses" => distinct_ot_statuses,
            "has_pending_overtime_authorization" => distinct_ot_statuses.include?("pending"),
            "has_denied_overtime_authorization" => distinct_ot_statuses.include?("denied_unauthorized")
          },
          "workweeks" => relevant_workweeks,
          "days" => days_payload
        },
        manifest_revisions: manifest_revisions,
        manifest_held_days: manifest_held_days
      }
    end

    def build_pay_preview(employee:, regular_seconds:, overtime_seconds:)
      active_wage_rates = employee.employee_wage_rates.select(&:active?)

      if active_wage_rates.size > 1
        return {
          "supported" => false,
          "rate_profile_status" => "unsupported_mixed_rate",
          "suppression_reason" => "Unverified mixed-rate profile is not supported in Phase 1 native hours preview.",
          "pay_rate" => nil,
          "estimated_regular_pay" => nil,
          "estimated_overtime_pay" => nil,
          "estimated_gross_pay" => nil
        }
      end

      if employee.employment_type != "hourly"
        return {
          "supported" => false,
          "rate_profile_status" => "unsupported_pay_basis",
          "suppression_reason" => "Preview pay estimate is only available for single-rate hourly workers.",
          "pay_rate" => nil,
          "estimated_regular_pay" => nil,
          "estimated_overtime_pay" => nil,
          "estimated_gross_pay" => nil
        }
      end

      rate = if active_wage_rates.one?
        active_wage_rates.first.rate.to_d
      else
        employee.pay_rate.to_d
      end

      if rate <= 0
        return {
          "supported" => false,
          "rate_profile_status" => "missing_hourly_rate",
          "suppression_reason" => "No verified hourly rate is configured for preview pay calculation.",
          "pay_rate" => nil,
          "estimated_regular_pay" => nil,
          "estimated_overtime_pay" => nil,
          "estimated_gross_pay" => nil
        }
      end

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
