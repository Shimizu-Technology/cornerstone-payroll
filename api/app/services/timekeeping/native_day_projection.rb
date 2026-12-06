# frozen_string_literal: true

require "digest"

module Timekeeping
  # Projects reviewed, approved native timekeeping shifts for a single clock
  # subject onto DailyTimeRecord rows under the explicit `native_clock` ledger
  # key and `native_clock` source marker.
  #
  # Invariants:
  # - Demo-only and gated behind ModuleSwitch `timekeeping.phone_clock`.
  # - Lock hierarchy: Organization (FOR SHARE) -> Company (FOR SHARE) ->
  #   ModuleSwitch.with_open! (FOR SHARE) -> TimekeepingClockSubject (FOR UPDATE).
  # - Only completed shifts whose latest review decision is `approved` and
  #   covers the shift's current #914 material evidence fingerprint can project.
  # - Idempotent replay: unchanged approved evidence returns the existing
  #   current DailyTimeRecord without superseding or incrementing revision.
  # - Revised day: changed approved evidence supersedes the current row once
  #   and inserts revision + 1 with pinned contributing revision IDs and facts.
  # - Never touches PayrollItem, PayrollTimeAllocation, or any payable path.
  class NativeDayProjection
    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY
    SCHEMA_VERSION = 1

    Result = Data.define(:clock_subject_id, :employee_id, :projected_days, :held_days)

    def initialize(shift_review: Timekeeping::ShiftReview.new)
      @shift_review = shift_review
    end

    def project_subject_days!(company:, clock_subject_id:, start_date:, end_date:, assigned_group_ids: nil, now: Time.current.floor(6))
      raise Timekeeping::ShiftReview::ForbiddenError unless company.is_a?(Company)

      range = start_date.to_date..end_date.to_date

      DailyTimeRecord.transaction do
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

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by!(
                id: clock_subject_id,
                company_id: locked_company.id
              )
              if subject.employee_id.blank?
                next Result.new(
                  clock_subject_id: subject.id,
                  employee_id: nil,
                  projected_days: {},
                  held_days: {}
                )
              end

              employee = Employee.lock("FOR SHARE").find_by(
                id: subject.employee_id,
                company_id: locked_company.id
              )
              unless employee
                next Result.new(
                  clock_subject_id: subject.id,
                  employee_id: nil,
                  projected_days: {},
                  held_days: {}
                )
              end

              project_locked_subject!(
                company: locked_company,
                activation: activation,
                subject: subject,
                employee: employee,
                range: range,
                assigned_group_ids: assigned_group_ids,
                now: now
              )
            end
          end
        end
      end
    end

    private

    def project_locked_subject!(company:, activation:, subject:, employee:, range:, assigned_group_ids:, now:)
      window_start, = Timekeeping::PolicyEvaluator.guam_day_bounds(range.begin - 2.days)
      _, window_end = Timekeeping::PolicyEvaluator.guam_day_bounds(range.end + 2.days)

      candidate_shifts = TimekeepingShift.where(
        company_id: company.id,
        clock_subject_id: subject.id
      ).overlapping_raw_or_effective_interval(window_start, window_end)
        .includes(:work_choice_record)
        .order(:clocked_in_at, :id)
        .to_a

      shifts_by_date = Hash.new { |hash, key| hash[key] = [] }
      candidate_shifts.each do |shift|
        snapshot = @shift_review.effective_review_snapshot_for_shift(
          company: company,
          shift: shift,
          now: now
        )
        group_id = Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
        in_scope = assigned_group_ids.nil? || (group_id.present? && assigned_group_ids.include?(group_id))

        snapshot[:full_workday_eval][:dates].each do |work_date|
          next unless range.cover?(work_date)

          slice = Timekeeping::PolicyEvaluator.shift_compensable_time_on_day(
            snapshot[:effective_proxy],
            work_date: work_date,
            now: now,
            breaks: snapshot[:breaks]
          )
          next unless slice.exact_seconds.positive? || slice.reported_seconds.positive? ||
            (work_date == snapshot[:effective_calendar][:clock_in_work_date] && snapshot[:effective_calendar][:worked_seconds].to_i.zero?)

          shifts_by_date[work_date] << {
            shift: shift,
            snapshot: snapshot,
            slice: slice,
            review_group_id: group_id,
            in_scope: in_scope
          }
        end
      end

      projected_days = {}
      held_days = {}

      shifts_by_date.keys.sort.each do |work_date|
        entries = shifts_by_date[work_date].sort_by { |e| e[:shift].id }
        next if entries.any? { |e| !e[:in_scope] }

        hold_reasons = collect_hold_reasons(entries)
        if hold_reasons.any?
          held_days[work_date] = build_held_day(work_date: work_date, entries: entries, hold_reasons: hold_reasons)
          next
        end

        projected_days[work_date] = upsert_day_projection!(
          company: company,
          activation: activation,
          subject: subject,
          employee: employee,
          work_date: work_date,
          entries: entries,
          now: now
        )
      end

      Result.new(
        clock_subject_id: subject.id,
        employee_id: employee.id,
        projected_days: projected_days,
        held_days: held_days
      )
    end

    def collect_hold_reasons(entries)
      reasons = []
      entries.each do |entry|
        shift = entry[:shift]
        snap = entry[:snapshot]
        decision = snap[:latest_decision]

        if !shift.completed?
          reasons << "open_shift"
        elsif decision.nil?
          reasons << "unreviewed"
        elsif !snap[:decision_current]
          reasons << "stale_review_evidence"
        elsif decision.review_status != "approved"
          reasons << decision.review_status
        end
      end
      reasons.uniq.sort
    end

    def build_held_day(work_date:, entries:, hold_reasons:)
      status = hold_reasons.include?("stale_review_evidence") ? "held_stale_review" : "held_unapproved"
      {
        work_date: work_date,
        status: status,
        hold_reasons: hold_reasons,
        contributing_shifts: entries.map { |entry| serialize_shift_ref(entry) }
      }
    end

    def upsert_day_projection!(company:, activation:, subject:, employee:, work_date:, entries:, now:)
      worked_seconds = entries.sum { |e| e[:slice].reported_seconds.round }.clamp(0, 86_400)
      worked_hours = (worked_seconds.to_d / 3600).round(2).clamp(0.to_d, 24.to_d)

      workweek_row = CompanyWorkweek.for_date(company.id, work_date)
      start_weekday = workweek_row&.starts_on_weekday || 0
      workweek_started_on = work_date - ((work_date.wday - start_weekday) % 7).days
      work_profile = EmployeeWorkProfile.for_date(employee.id, work_date)
      exempt = work_profile&.confirmed? == true && work_profile.exempt? == true

      break_summary = aggregate_break_summary(entries, work_date: work_date)
      meal_waiver = extract_meal_waiver_trace(entries, work_date: work_date)
      split_shift = extract_split_shift_trace(entries)
      overtime_disposition = extract_overtime_disposition(entries)
      contributing_shifts = entries.map { |entry| serialize_shift_ref(entry) }

      evidence = {
        "schema_version" => SCHEMA_VERSION,
        "clock_subject_id" => subject.id,
        "module_switch_id" => activation.id,
        "work_date" => work_date.iso8601,
        "workweek_started_on" => workweek_started_on.iso8601,
        "workweek_starts_on_weekday" => start_weekday,
        "workweek_confirmation_status" => workweek_row&.confirmation_status || "needs_confirmation",
        "worked_seconds" => worked_seconds,
        "worked_hours_decimal" => worked_hours.to_s("F"),
        "work_profile" => {
          "employee_work_profile_id" => work_profile&.id,
          "pay_basis" => work_profile&.pay_basis,
          "overtime_status" => work_profile&.overtime_status || "needs_review",
          "confirmation_status" => work_profile&.confirmation_status || "needs_confirmation",
          "exempt" => exempt
        },
        "contributing_shifts" => contributing_shifts,
        "break_summary" => break_summary,
        "meal_waiver" => meal_waiver,
        "split_shift" => split_shift,
        "overtime_disposition" => overtime_disposition
      }

      fingerprint = Digest::SHA256.hexdigest(JSON.generate(evidence))

      current = DailyTimeRecord.current.find_by(
        company_id: company.id,
        employee_id: employee.id,
        work_date: work_date,
        ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY
      )

      if current.nil?
        record = DailyTimeRecord.create!(
          company: company,
          employee: employee,
          employee_work_profile: work_profile,
          work_date: work_date,
          workweek_started_on: workweek_started_on,
          scheduled_hours: 0,
          actual_worked_hours: worked_hours,
          pto_hours: 0,
          holiday_hours: 0,
          source: DailyTimeRecord::NATIVE_CLOCK_SOURCE,
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          revision: 1,
          projection_fingerprint: fingerprint,
          projection_evidence: evidence
        )
        { record: record, changed: true, replayed: false }
      elsif current.projection_fingerprint == fingerprint
        { record: current, changed: false, replayed: true }
      else
        current.update!(superseded_at: now)
        replacement = DailyTimeRecord.create!(
          company: company,
          employee: employee,
          employee_work_profile: work_profile,
          work_date: work_date,
          workweek_started_on: workweek_started_on,
          scheduled_hours: 0,
          actual_worked_hours: worked_hours,
          pto_hours: 0,
          holiday_hours: 0,
          source: DailyTimeRecord::NATIVE_CLOCK_SOURCE,
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          revision: current.revision + 1,
          supersedes: current,
          projection_fingerprint: fingerprint,
          projection_evidence: evidence
        )
        { record: replacement, changed: true, replayed: false }
      end
    end

    def serialize_shift_ref(entry)
      shift = entry[:shift]
      snap = entry[:snapshot]
      correction = snap[:latest_correction]
      decision = snap[:latest_decision]
      effective = snap[:effective_calendar]

      {
        "shift_id" => shift.id,
        "correction_id" => correction&.id,
        "correction_revision" => snap[:correction_revision],
        "decision_id" => decision&.id,
        "decision_number" => snap[:decision_number],
        "review_status" => decision&.review_status || "unreviewed",
        "overtime_authorization_status" => decision&.overtime_authorization_status || "not_applicable",
        "decision_current" => snap[:decision_current],
        "reviewer_user_id" => decision&.actor_user_id,
        "reviewer_name" => decision&.actor_user&.name,
        "decided_at" => decision&.decided_at&.utc&.iso8601(6),
        "material_evidence_fingerprint" => snap[:material_evidence_fingerprint],
        "revision_token" => snap[:revision_token],
        "day_worked_seconds" => entry[:slice].reported_seconds.round,
        "effective_clocked_in_at" => effective[:clocked_in_at]&.utc&.iso8601(6),
        "effective_clocked_out_at" => effective[:clocked_out_at]&.utc&.iso8601(6),
        "crosses_midnight" => effective[:clock_out_work_date].present? &&
          effective[:clock_out_work_date] > effective[:clock_in_work_date],
        "breaks" => snap[:breaks].select(&:completed?).sort_by(&:id).map do |brk|
          {
            "id" => brk.id,
            "break_type" => brk.break_type,
            "paid" => brk.paid?,
            "qualifying_unpaid_meal" => brk.qualifying_unpaid_meal?,
            "duration_seconds" => brk.duration_seconds.to_i
          }
        end
      }
    end

    def aggregate_break_summary(entries, work_date:)
      day_start, day_end = Timekeeping::PolicyEvaluator.guam_day_bounds(work_date)
      paid_rest = 0
      on_duty_meal = 0
      unpaid_meal = 0
      qualifying_unpaid_meal = 0
      qualifying_unpaid_meal_count = 0

      entries.each do |entry|
        entry[:snapshot][:breaks].each do |brk|
          next unless brk.completed? && brk.started_at && brk.ended_at

          # Attribute break seconds overlapping this Guam calendar day.
          b_start = [ brk.started_at, day_start ].max
          b_end = [ brk.ended_at, day_end ].min
          next unless b_end > b_start

          overlap_seconds = (b_end.to_r - b_start.to_r).round
          if brk.paid_rest?
            paid_rest += overlap_seconds
          elsif brk.on_duty_meal?
            on_duty_meal += overlap_seconds
          elsif brk.unpaid_meal?
            unpaid_meal += overlap_seconds
            if brk.qualifying_unpaid_meal?
              qualifying_unpaid_meal += overlap_seconds
              qualifying_unpaid_meal_count += 1
            end
          end
        end
      end

      {
        "paid_rest_seconds" => paid_rest,
        "on_duty_meal_seconds" => on_duty_meal,
        "unpaid_meal_seconds" => unpaid_meal,
        "qualifying_unpaid_meal_seconds" => qualifying_unpaid_meal,
        "qualifying_unpaid_meal_count" => qualifying_unpaid_meal_count,
        "paid_break_seconds" => paid_rest + on_duty_meal,
        "unpaid_break_seconds" => unpaid_meal
      }
    end

    def extract_meal_waiver_trace(entries, work_date:)
      date_key = work_date.iso8601
      day_waiver = entries.filter_map { |e| e[:snapshot][:policy_summary].dig("workday_meal_waivers", date_key) }.first
      unless day_waiver
        return {
          "status" => "none",
          "meal_required" => false,
          "meal_waiver_eligible" => true,
          "worker_reported" => false,
          "employer_attested" => false,
          "pending_employer_attestation" => false,
          "effective" => false
        }
      end

      recorded = day_waiver["worker_reported"] || day_waiver["employer_attested"]
      status = if day_waiver["effective"]
        "qualifying_effective"
      elsif recorded && !day_waiver["meal_waiver_eligible"]
        "ineligible_over_6h"
      elsif day_waiver["pending_employer_attestation"]
        "pending_employer_attestation"
      elsif recorded
        "recorded_incomplete"
      else
        "none"
      end

      day_waiver.merge("status" => status)
    end

    def extract_split_shift_trace(entries)
      summaries = entries.map { |e| e[:snapshot][:policy_summary] }
      detected = summaries.any? { |s| s["split_shift_detected"] }
      overnight = summaries.any? { |s| s["overnight_split_shift"] }
      exceeds_14h = summaries.any? { |s| s["split_shift_exceeds_14_hours"] }
      max_span = summaries.filter_map { |s| s["split_shift_span_seconds"] }.max
      emergency_recorded = summaries.any? { |s| s["split_shift_emergency_recorded"] }
      emergency_approved = summaries.any? { |s| s["split_shift_emergency_approved"] }
      emergency_pending = summaries.any? { |s| s["split_shift_emergency_pending_approval"] }
      related_shift_ids = entries.flat_map { |e| e[:snapshot][:full_split][:pairs].map { |p| p[:related_shift_id] } }.compact.uniq.sort

      {
        "detected" => detected,
        "overnight" => overnight,
        "span_seconds" => max_span,
        "exceeds_14_hours" => exceeds_14h,
        "emergency_recorded" => emergency_recorded,
        "emergency_approved" => emergency_approved,
        "emergency_pending_approval" => emergency_pending,
        "related_shift_ids" => related_shift_ids
      }
    end

    def extract_overtime_disposition(entries)
      statuses = entries.map { |e| e[:snapshot][:latest_decision]&.overtime_authorization_status || "not_applicable" }.uniq.sort
      {
        "statuses" => statuses,
        "any_pending" => statuses.include?("pending"),
        "any_denied_unauthorized" => statuses.include?("denied_unauthorized"),
        "all_approved_or_not_applicable" => statuses.all? { |s| s == "approved" || s == "not_applicable" }
      }
    end
  end
end
