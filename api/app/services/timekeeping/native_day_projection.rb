# frozen_string_literal: true

require "digest"
require "set"

module Timekeeping
  # Projects reviewed, approved native timekeeping shifts for a single clock
  # subject onto DailyTimeRecord rows under the explicit `native_clock` ledger
  # key and `native_clock` source marker.
  #
  # Invariants:
  # - Demo-only and gated behind ModuleSwitch `timekeeping.phone_clock`.
  # - Canonical lock hierarchy (matches #914 ShiftReview and PhoneClock):
  #   Organization (FOR SHARE) -> Company (FOR SHARE) ->
  #   ModuleSwitch.with_open! (FOR SHARE) -> Employee (FOR SHARE, ordered by id) ->
  #   User & CompanyAssignment & Reviewer grants (FOR SHARE) ->
  #   TimekeepingClockSubject (FOR UPDATE when persisting, FOR SHARE when read-only).
  # - Fails closed on missing/nil/empty reviewer scope.
  # - Stored DailyTimeRecord projection_evidence and projection_fingerprint are
  #   global, actor-independent approved facts so different reviewers never
  #   alternate revisions; returned actor_evidence is always projected through
  #   ReviewVisibility against the caller's authorized shift set.
  # - Only completed shifts whose latest review decision is `approved` and
  #   covers the shift's current #914 material evidence fingerprint can project.
  # - Idempotent replay: unchanged approved evidence returns the existing
  #   current DailyTimeRecord without superseding or incrementing revision.
  # - Revised day: changed approved evidence supersedes the current row once
  #   and inserts revision + 1 with pinned contributing revision IDs and facts.
  # - Never touches PayrollItem, PayrollTimeAllocation, or any payable path.
  class NativeDayProjection
    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY
    CONTROLLER_PATH = "api/v1/admin/timekeeping_native_hours_previews"
    SCHEMA_VERSION = 1

    Result = Data.define(
      :clock_subject_id,
      :employee_id,
      :projected_days,
      :held_days,
      :inaccessible_dates,
      :accessible_shift_ids
    )

    def initialize(shift_review: Timekeeping::ShiftReview.new)
      @shift_review = shift_review
    end

    def project_subject_days!(
      company:,
      actor:,
      clock_subject_id:,
      start_date:,
      end_date:,
      request_method: "POST",
      action_name: "create",
      persist: true,
      now: Time.current.floor(6)
    )
      raise Timekeeping::ShiftReview::ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      range = start_date.to_date..end_date.to_date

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
              probed_employee_id = TimekeepingClockSubject.where(
                company_id: locked_company.id,
                id: clock_subject_id
              ).pick(:employee_id)

              locked_employee = if probed_employee_id.present?
                Employee.lock("FOR SHARE").find_by(id: probed_employee_id, company_id: locked_company.id)
              end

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

              subject = TimekeepingClockSubject.lock(persist ? "FOR UPDATE" : "FOR SHARE").find_by!(
                id: clock_subject_id,
                company_id: locked_company.id
              )
              if subject.employee_id.present? && locked_employee&.id != subject.employee_id
                raise Timekeeping::ShiftReview::ConflictError.new(
                  "clock_subject_changed",
                  "Clock subject assignment changed; retry preview."
                )
              end

              if subject.employee_id.blank? || locked_employee.nil?
                next Result.new(
                  clock_subject_id: subject.id,
                  employee_id: nil,
                  projected_days: {},
                  held_days: {},
                  inaccessible_dates: [],
                  accessible_shift_ids: Set.new
                )
              end

              project_locked_subject!(
                company: locked_company,
                activation: activation,
                subject: subject,
                employee: locked_employee,
                range: range,
                assigned_group_ids: assigned_group_ids,
                persist: persist,
                now: now
              )
            end
          end
        end
      end
    end

    # Caller must already hold the canonical locks:
    # Organization -> Company -> ModuleSwitch -> Employee -> User/grants -> TimekeepingClockSubject.
    def project_locked_subject!(
      company:,
      activation:,
      subject:,
      employee:,
      range:,
      assigned_group_ids:,
      persist: true,
      now: Time.current.floor(6)
    )
      unless assigned_group_ids.is_a?(Array) && assigned_group_ids.any? &&
          assigned_group_ids.all? { |id| id.is_a?(Integer) && id.positive? }
        raise Timekeeping::ShiftReview::ForbiddenError.new(
          "reviewer_scope_required",
          "You are not assigned to any timekeeping review group for this company."
        )
      end

      group_id_set = assigned_group_ids.to_set

      window_start, = Timekeeping::PolicyEvaluator.guam_day_bounds(range.begin - 2.days)
      _, window_end = Timekeeping::PolicyEvaluator.guam_day_bounds(range.end + 2.days)

      candidate_shifts = TimekeepingShift.where(
        company_id: company.id,
        clock_subject_id: subject.id
      ).overlapping_raw_or_effective_interval(window_start, window_end)
        .includes(:work_choice_record)
        .order(:clocked_in_at, :id)
        .to_a

      snapshots_by_shift_id = {}
      group_id_by_shift_id = {}
      accessible_shift_ids = Set.new

      candidate_shifts.each do |shift|
        snapshot = @shift_review.effective_review_snapshot_for_shift(
          company: company,
          shift: shift,
          now: now
        )
        snapshots_by_shift_id[shift.id] = snapshot

        resolve_and_record_group!(
          shift: shift,
          group_id_by_shift_id: group_id_by_shift_id,
          group_id_set: group_id_set,
          accessible_shift_ids: accessible_shift_ids
        )

        # Also resolve review group for any neighbor shift in the 24h split/workday context
        # so ReviewVisibility can accurately gate cross-day split-shift pairs.
        Array(snapshot[:subject_shifts]).each do |related_shift|
          next if group_id_by_shift_id.key?(related_shift.id)

          resolve_and_record_group!(
            shift: related_shift,
            group_id_by_shift_id: group_id_by_shift_id,
            group_id_set: group_id_set,
            accessible_shift_ids: accessible_shift_ids
          )
        end
      end

      shifts_by_date = Hash.new { |hash, key| hash[key] = [] }
      candidate_shifts.each do |shift|
        snapshot = snapshots_by_shift_id.fetch(shift.id)
        group_id = group_id_by_shift_id[shift.id]
        in_scope = accessible_shift_ids.include?(shift.id)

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
      inaccessible_dates = []

      shifts_by_date.keys.sort.each do |work_date|
        entries = shifts_by_date[work_date].sort_by { |e| e[:shift].id }
        if entries.any? { |e| !e[:in_scope] }
          inaccessible_dates << work_date
          visible_entries = entries.select { |e| e[:in_scope] }
          if visible_entries.any?
            held_days[work_date] = {
              work_date: work_date,
              status: "held_incomplete_scope",
              hold_reasons: [ "incomplete_review_scope" ],
              contributing_shifts: visible_entries.map { |entry| serialize_shift_ref(entry) }
            }
          end
          next
        end

        hold_reasons = collect_hold_reasons(entries)
        if hold_reasons.any?
          held_days[work_date] = build_held_day(work_date: work_date, entries: entries, hold_reasons: hold_reasons)
          next
        end

        projected_days[work_date] = resolve_day_projection!(
          company: company,
          activation: activation,
          subject: subject,
          employee: employee,
          work_date: work_date,
          entries: entries,
          accessible_shift_ids: accessible_shift_ids,
          persist: persist,
          now: now
        )
      end

      Result.new(
        clock_subject_id: subject.id,
        employee_id: employee.id,
        projected_days: projected_days,
        held_days: held_days,
        inaccessible_dates: inaccessible_dates.sort,
        accessible_shift_ids: accessible_shift_ids
      )
    end

    private

    def resolve_and_record_group!(shift:, group_id_by_shift_id:, group_id_set:, accessible_shift_ids:)
      group_id = Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
      group_id_by_shift_id[shift.id] = group_id
      accessible_shift_ids.add(shift.id) if group_id.present? && group_id_set.include?(group_id)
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

    def resolve_day_projection!(company:, activation:, subject:, employee:, work_date:, entries:, accessible_shift_ids:, persist:, now:)
      exact_seconds = entries.sum(0r) { |e| e[:slice].exact_seconds }
      worked_seconds = entries.sum { |e| e[:slice].reported_seconds.round }.clamp(0, 86_400)
      worked_hours = (worked_seconds.to_d / 3600).round(2).clamp(0.to_d, 24.to_d)

      workweek_row = CompanyWorkweek.for_date(company.id, work_date)
      workweek_confirmed = workweek_row&.confirmed? == true && workweek_row.starts_at_minutes.to_i.zero?
      start_weekday = workweek_row&.starts_on_weekday || 0
      workweek_started_on = work_date - ((work_date.wday - start_weekday) % 7).days

      work_profile = EmployeeWorkProfile.for_date(employee.id, work_date)
      work_profile_confirmed = work_profile&.confirmed? == true && work_profile.overtime_status != "needs_review"
      exempt = work_profile_confirmed && work_profile.exempt? == true

      break_summary = aggregate_break_summary(entries, work_date: work_date)
      meal_waiver = extract_meal_waiver_trace(entries, work_date: work_date)
      global_split_shift = extract_split_shift_trace(entries)
      actor_split_shift = extract_actor_split_shift_trace(
        entries: entries,
        global_split_shift: global_split_shift,
        accessible_shift_ids: accessible_shift_ids,
        now: now
      )
      overtime_disposition = extract_overtime_disposition(entries)
      contributing_shifts = entries.map { |entry| serialize_shift_ref(entry) }

      # Global, actor-independent evidence stored on DailyTimeRecord so
      # different reviewers never alternate revisions.
      evidence = {
        "schema_version" => SCHEMA_VERSION,
        "clock_subject_id" => subject.id,
        "module_switch_id" => activation.id,
        "work_date" => work_date.iso8601,
        "workweek_started_on" => workweek_started_on.iso8601,
        "workweek_starts_on_weekday" => start_weekday,
        "workweek_confirmation_status" => workweek_row&.confirmation_status || "needs_confirmation",
        "exact_worked_seconds_rational" => "#{exact_seconds.numerator}/#{exact_seconds.denominator}",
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
        "split_shift" => global_split_shift,
        "overtime_disposition" => overtime_disposition
      }

      actor_evidence = evidence.merge("split_shift" => actor_split_shift)
      revision_evidence = evidence.merge(
        "contributing_shifts" => contributing_shifts.map { |trace| trace.except("reviewer_name") }
      )
      fingerprint = Digest::SHA256.hexdigest(JSON.generate(revision_evidence))

      current = DailyTimeRecord.current.find_by(
        company_id: company.id,
        employee_id: employee.id,
        work_date: work_date,
        ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY
      )

      base_result = {
        projection_fingerprint: fingerprint,
        projection_evidence: evidence,
        actor_evidence: actor_evidence,
        workweek_started_on: workweek_started_on,
        workweek_starts_on_weekday: start_weekday,
        workweek_confirmed: workweek_confirmed,
        work_profile_confirmed: work_profile_confirmed,
        work_profile_exempt: exempt,
        exact_seconds: exact_seconds,
        reported_seconds: worked_seconds
      }

      if !persist
        if current && current.projection_fingerprint == fingerprint
          return base_result.merge(
            record: current,
            existing_record: current,
            changed: false,
            replayed: true,
            persisted: true,
            pending_projection: false
          )
        else
          return base_result.merge(
            record: nil,
            existing_record: current,
            changed: false,
            replayed: false,
            persisted: false,
            pending_projection: true
          )
        end
      end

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
        base_result.merge(record: record, existing_record: nil, changed: true, replayed: false, persisted: true, pending_projection: false)
      elsif current.projection_fingerprint == fingerprint
        base_result.merge(record: current, existing_record: current, changed: false, replayed: true, persisted: true, pending_projection: false)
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
        base_result.merge(record: replacement, existing_record: current, changed: true, replayed: false, persisted: true, pending_projection: false)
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

    # Projects split-shift trace through ReviewVisibility so hidden cross-day
    # neighbors never leak shift IDs, overnight spans, or emergency flags.
    def extract_actor_split_shift_trace(entries:, global_split_shift:, accessible_shift_ids:, now:)
      has_inaccessible = entries.any? do |entry|
        Timekeeping::ReviewVisibility.inaccessible_split_context?(
          full_split: entry[:snapshot][:full_split],
          accessible_shift_ids: accessible_shift_ids
        )
      end

      unless has_inaccessible
        return global_split_shift.merge(
          "related_shift_ids" => Array(global_split_shift["related_shift_ids"]).select { |id| accessible_shift_ids.include?(id) }
        )
      end

      scoped_summaries = []
      scoped_related_ids = []

      entries.each do |entry|
        snap = entry[:snapshot]
        accessible_proxies = Array(snap[:all_subject_proxies]).select { |proxy| accessible_shift_ids.include?(proxy.id) }
        accessible_exceptions = Array(snap[:exceptions]).select do |exc|
          Timekeeping::ReviewVisibility.exception_accessible?(exc, accessible_shift_ids: accessible_shift_ids)
        end

        scoped_split = Timekeeping::PolicyEvaluator.split_shift_analysis(
          shift: snap[:effective_proxy],
          related_shifts: accessible_proxies,
          now: now
        )
        scoped_related_ids.concat(scoped_split[:pairs].map { |pair| pair[:related_shift_id] })

        scoped_summaries << Timekeeping::PolicyEvaluator.shift_policy_summary(
          shift: snap[:effective_proxy],
          breaks: snap[:breaks],
          exceptions: accessible_exceptions,
          related_shifts: accessible_proxies,
          now: now,
          extra_exceptions: snap[:dated_meal_waivers]
        )
      end

      {
        "detected" => scoped_summaries.any? { |s| s["split_shift_detected"] },
        "overnight" => scoped_summaries.any? { |s| s["overnight_split_shift"] },
        "span_seconds" => scoped_summaries.filter_map { |s| s["split_shift_span_seconds"] }.max,
        "exceeds_14_hours" => scoped_summaries.any? { |s| s["split_shift_exceeds_14_hours"] },
        "emergency_recorded" => scoped_summaries.any? { |s| s["split_shift_emergency_recorded"] },
        "emergency_approved" => scoped_summaries.any? { |s| s["split_shift_emergency_approved"] },
        "emergency_pending_approval" => scoped_summaries.any? { |s| s["split_shift_emergency_pending_approval"] },
        "related_shift_ids" => scoped_related_ids.compact.uniq.sort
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
