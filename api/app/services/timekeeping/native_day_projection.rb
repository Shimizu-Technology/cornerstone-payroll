# frozen_string_literal: true

require "digest"
require "set"

module Timekeeping
  # Projects reviewed, approved native timekeeping shifts for a single clock
  # subject onto DailyTimeRecord rows under the explicit `native_clock` ledger
  # key and `native_clock` source marker.
  #
  # Invariants:
  # - Gated behind ModuleSwitch `timekeeping.phone_clock` (off by default; real
  #   companies turn it on once its go-live gates pass). Preview only: payable
  #   native hours stay demo-only (NativePayApply, NativePayOwnership).
  # - Canonical lock hierarchy (matches #914 ShiftReview and PhoneClock):
  #   Organization (FOR SHARE) -> Company (FOR SHARE) ->
  #   ModuleSwitch.with_open! (FOR SHARE) -> Employee (FOR SHARE, ordered by id) ->
  #   User & CompanyAssignment & Reviewer grants (FOR SHARE) ->
  #   TimekeepingClockSubject (FOR UPDATE when persisting, FOR SHARE when read-only).
  # - Fails closed on missing/nil/empty reviewer scope.
  # - Stored DailyTimeRecord projection_evidence and projection_fingerprint are
  #   global, actor-independent approved facts so different reviewers never
  #   alternate revisions; returned actor_evidence is always projected through
  #   the caller's authorized shift set.
  # - Only completed shifts whose latest review decision is `approved` and
  #   covers the shift's current #914 material evidence fingerprint can project.
  #   A shift whose current decision is `denied` is settled as unpaid: it adds
  #   no time and never holds its day.
  # - Idempotent replay: unchanged approved evidence returns the existing
  #   current DailyTimeRecord without superseding or incrementing revision.
  # - Revised day: changed approved evidence supersedes the current row once
  #   and inserts revision + 1 with pinned contributing revision IDs and facts.
  #   When an approved correction removes all work from a previously projected
  #   day, the stale current row is superseded with a traceable 0h revision;
  #   unapproved or out-of-scope corrections hold the day instead of clearing it.
  # - Never touches PayrollItem, PayrollTimeAllocation, or any payable path.
  class NativeDayProjection
    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY
    CONTROLLER_PATH = "api/v1/admin/timekeeping_native_hours_previews"
    SCHEMA_VERSION = 1
    # Payroll staff bring every worker's approved hours into a pay run, whoever
    # reviews them, including shifts in no review group.
    EVERY_GROUP = :every_group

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

    def self.with_locked_preview_company(company)
      raise Timekeeping::ShiftReview::ForbiddenError unless company.is_a?(Company)

      DailyTimeRecord.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR SHARE").find(company.id)
            unless locked_company.organization_id == locked_organization.id &&
                locked_organization.active? && locked_company.active? &&
                locked_company.operating? && !locked_company.practice_copy?
              raise Timekeeping::ShiftReview::ForbiddenError
            end

            locked_company.association(:organization).target = locked_organization

            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |activation|
              yield locked_organization, locked_company, activation
            end
          end
        end
      end
    end

    # Firm staff who may run this client's payroll. This opens approved hours to
    # the preview and apply only: approving, denying or editing a shift still
    # takes a review group of one's own (Timekeeping::ShiftReview), and neither
    # a time supervisor nor anyone at the client passes here.
    def self.payroll_staff?(user:, company:, request_method:, action_name:)
      return false if Current.view_as_grant.present?
      return false unless user.is_a?(User) && company.is_a?(Company)
      return false unless user.active? && user.payroll_access_allowed?(deactivate_closed_practice: false)
      return false unless company.active? && company.operating? && !company.practice_copy?
      return false unless StaffRolePolicy.allowed?(user, :staff_workspace) && StaffRolePolicy.allowed?(user, :payroll_operations)
      return false unless user.can_access_company?(company.id)
      if (user.manager? || user.accountant?) && !user.company_assignments.active_access.exists?(company_id: company.id)
        return false
      end

      TestWorkspaceAccessPolicy.allowed?(user: user, company: company, request_method: request_method,
        capability: :payroll_operations, controller_path: CONTROLLER_PATH, action_name: action_name)
    end

    # Returns the locked, freshly read actor and the review groups whose shifts
    # they may project: every group, for payroll staff.
    def self.authorize_preview_actor!(organization:, company:, actor:, request_method:, action_name:)
      fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
      company.company_assignments.where(user_id: fresh_actor&.id).order(:id).lock("FOR SHARE").load
      fresh_actor.association(:organization).target = organization if fresh_actor&.organization_id == organization.id
      fresh_actor.association(:company).target = company if fresh_actor&.company_id == company.id

      unless payroll_staff?(user: fresh_actor, company: company, request_method: request_method, action_name: action_name)
        raise Timekeeping::ShiftReview::ForbiddenError.new(
          "review_unauthorized",
          "You are not authorized to preview native timekeeping hours for this company."
        )
      end

      [ fresh_actor, EVERY_GROUP ]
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

      self.class.with_locked_preview_company(company) do |locked_organization, locked_company, activation|
        probed_employee_id = TimekeepingClockSubject.where(
          company_id: locked_company.id,
          id: clock_subject_id
        ).pick(:employee_id)

        locked_employee = if probed_employee_id.present?
          Employee.lock("FOR SHARE").find_by(id: probed_employee_id, company_id: locked_company.id)
        end

        _fresh_actor, assigned_group_ids = self.class.authorize_preview_actor!(
          organization: locked_organization,
          company: locked_company,
          actor: actor,
          request_method: request_method,
          action_name: action_name
        )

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
      every_group = assigned_group_ids == EVERY_GROUP
      unless every_group || (assigned_group_ids.is_a?(Array) && assigned_group_ids.any? &&
          assigned_group_ids.all? { |id| id.is_a?(Integer) && id.positive? })
        raise Timekeeping::ShiftReview::ForbiddenError.new(
          "reviewer_scope_required",
          "You are not assigned to any timekeeping review group for this company."
        )
      end

      group_id_set = every_group ? nil : assigned_group_ids.to_set
      # The dated period ownership fence (p3.16, #889): the whole range is
      # read, so overtime sees the full workweek, but a native record is only
      # written or superseded for a date native timekeeping owns. With a fence,
      # dates before its native_effective_on belong to the external writer.
      # FOR SHARE, as every native writer reads it, under the caller's locks.
      native_from = Timekeeping::PeriodOwnershipFence.fence_for(company, lock: "FOR SHARE")&.native_effective_on
      persist_on = ->(work_date) { persist && (native_from.nil? || work_date >= native_from) }

      window_start, = Timekeeping::PolicyEvaluator.guam_day_bounds(range.begin - 2.days)
      _, window_end = Timekeeping::PolicyEvaluator.guam_day_bounds(range.end + 2.days)

      candidate_shifts = TimekeepingShift.not_undone.where(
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
        # so cross-day split-shift pairs use the same review-group scope.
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

        # A currently denied shift was resolved as unpaid: it adds no time and
        # never reaches the day's evidence. A day left with only denied shifts
        # projects nothing, or clears an earlier projection with a 0h revision.
        payable_entries = entries.reject { |entry| denied_current?(entry) }
        cleared_shift_ids = []
        if payable_entries.empty?
          next unless DailyTimeRecord.current.exists?(
            company_id: company.id,
            employee_id: employee.id,
            work_date: work_date,
            ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY
          )

          cleared_shift_ids = entries.map { |entry| entry[:shift].id }
        end

        projected_days[work_date] = resolve_day_projection!(
          company: company,
          activation: activation,
          subject: subject,
          employee: employee,
          work_date: work_date,
          entries: payable_entries,
          accessible_shift_ids: accessible_shift_ids,
          cleared_shift_ids: cleared_shift_ids,
          persist: persist_on.call(work_date),
          now: now
        )
      end

      supersede_stale_days!(
        company: company,
        activation: activation,
        subject: subject,
        employee: employee,
        range: range,
        shifts_by_date: shifts_by_date,
        snapshots_by_shift_id: snapshots_by_shift_id,
        group_id_by_shift_id: group_id_by_shift_id,
        group_id_set: group_id_set,
        accessible_shift_ids: accessible_shift_ids,
        projected_days: projected_days,
        held_days: held_days,
        inaccessible_dates: inaccessible_dates,
        persist_on: persist_on,
        now: now
      )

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

    ZERO_DAY_SLICE = Data.define(:exact_seconds, :reported_seconds).new(exact_seconds: 0r, reported_seconds: 0)

    def supersede_stale_days!(
      company:,
      activation:,
      subject:,
      employee:,
      range:,
      shifts_by_date:,
      snapshots_by_shift_id:,
      group_id_by_shift_id:,
      group_id_set:,
      accessible_shift_ids:,
      projected_days:,
      held_days:,
      inaccessible_dates:,
      persist_on:,
      now:
    )
      stale_current_records = DailyTimeRecord.current.where(
        company_id: company.id,
        employee_id: employee.id,
        work_date: range,
        ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY
      ).where.not(work_date: shifts_by_date.keys).order(:work_date, :id).to_a

      stale_current_records.each do |stale_record|
        prior_shift_ids = (
          Array(stale_record.projection_evidence&.dig("contributing_shifts")).filter_map { |trace| trace["shift_id"] } +
          Array(stale_record.projection_evidence&.dig("cleared_shift_ids"))
        ).compact.uniq.sort

        if prior_shift_ids.empty?
          inaccessible_dates << stale_record.work_date
          next
        end

        prior_shifts = TimekeepingShift.not_undone.where(company_id: company.id, id: prior_shift_ids).order(:id).to_a
        prior_in_scope = prior_shifts.length == prior_shift_ids.length && prior_shifts.all? do |prior_shift|
          group_id = group_id_by_shift_id.fetch(prior_shift.id) do
            Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: prior_shift, lock: "FOR SHARE")
          end
          in_group_scope?(group_id, group_id_set)
        end
        unless prior_in_scope
          inaccessible_dates << stale_record.work_date
          next
        end

        # Never clear an approved day based on an unapproved or stale correction.
        prior_entries = prior_shifts.map do |prior_shift|
          snapshot = snapshots_by_shift_id[prior_shift.id]
          unless snapshot
            held_days[stale_record.work_date] = {
              work_date: stale_record.work_date,
              status: "held_stale_review",
              hold_reasons: [ "stale_review_evidence" ],
              contributing_shifts: []
            }
            break nil
          end
          { shift: prior_shift, snapshot: snapshot, slice: ZERO_DAY_SLICE }
        end
        next if prior_entries.nil?

        hold_reasons = collect_hold_reasons(prior_entries)
        if hold_reasons.any?
          held_days[stale_record.work_date] = build_held_day(
            work_date: stale_record.work_date,
            entries: prior_entries,
            hold_reasons: hold_reasons
          )
          next
        end

        projected_days[stale_record.work_date] = resolve_day_projection!(
          company: company,
          activation: activation,
          subject: subject,
          employee: employee,
          work_date: stale_record.work_date,
          entries: [],
          accessible_shift_ids: accessible_shift_ids,
          cleared_shift_ids: prior_shift_ids,
          persist: persist_on.call(stale_record.work_date),
          now: now
        )
      end
    end

    def resolve_and_record_group!(shift:, group_id_by_shift_id:, group_id_set:, accessible_shift_ids:)
      group_id = Timekeeping::ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
      group_id_by_shift_id[shift.id] = group_id
      accessible_shift_ids.add(shift.id) if in_group_scope?(group_id, group_id_set)
    end

    # A nil set is every group, shifts in no group included.
    def in_group_scope?(group_id, group_id_set)
      group_id_set.nil? || (group_id.present? && group_id_set.include?(group_id))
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
        elsif !decision.review_status.in?(%w[approved denied])
          reasons << decision.review_status
        end
      end
      reasons.uniq.sort
    end

    # A completed shift whose current decision denies it: settled as unpaid,
    # so it neither holds the day nor adds time to it.
    def denied_current?(entry)
      entry[:shift].completed? && entry[:snapshot][:decision_current] &&
        entry[:snapshot][:latest_decision]&.review_status == "denied"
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

    def resolve_day_projection!(company:, activation:, subject:, employee:, work_date:, entries:, accessible_shift_ids:, persist:, now:, cleared_shift_ids: [])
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
      global_split_shift, global_split_shift_pairs = extract_split_shift_trace(entries, now: now)
      if global_split_shift.fetch("related_shift_ids").all? { |id| accessible_shift_ids.include?(id) }
        actor_split_shift = global_split_shift
        actor_split_shift_pairs = global_split_shift_pairs
      else
        actor_split_shift, actor_split_shift_pairs = extract_split_shift_trace(
          entries,
          now: now,
          accessible_shift_ids: accessible_shift_ids
        )
      end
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
      # Only include custom overtime thresholds in evidence/fingerprint when non-default
      # so existing default-threshold DailyTimeRecords keep byte-identical fingerprints.
      if (custom_thresholds = CompanyWorkweek.overtime_thresholds_evidence(workweek_row))
        evidence["workweek_weekly_overtime_threshold_hours"] = custom_thresholds["weekly_overtime_threshold_hours"]
        evidence["workweek_daily_overtime_threshold_hours"] = custom_thresholds["daily_overtime_threshold_hours"]
      end
      evidence["cleared_shift_ids"] = cleared_shift_ids if entries.empty? && cleared_shift_ids.any?

      actor_evidence = evidence.merge("split_shift" => actor_split_shift)
      # Exclude volatile activation row ID and mutable reviewer display names from
      # the revision fingerprint so off/on switch cycles and reviewer renames do
      # not churn unchanged ledger revisions.
      revision_evidence = evidence.except("module_switch_id").merge(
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
        actor_split_shift_pairs: actor_split_shift_pairs,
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
      # ShiftReview's fingerprint for a worksheet day (the one the decision
      # matched), so an unchanged day keeps its revision when only a set-aside
      # later shift arrives or changes.
      fingerprint = snap[:projection_material_evidence_fingerprint] || snap[:material_evidence_fingerprint]

      ref = {
        "shift_id" => shift.id,
        "correction_id" => correction&.id,
        "correction_revision" => snap[:correction_revision],
        "decision_id" => decision&.id,
        "decision_number" => snap[:decision_number],
        "review_status" => decision&.review_status || "unreviewed",
        "overtime_authorization_status" => decision&.overtime_authorization_status || "not_applicable",
        "decision_current" => snap[:decision_current],
        "reviewer_user_id" => decision&.actor_user_id,
        "reviewer_name" => decision&.auto_approval? ? "System (auto-approval)" : decision&.actor_user&.name,
        "decided_at" => decision&.decided_at&.utc&.iso8601(6),
        "material_evidence_fingerprint" => fingerprint,
        "revision_token" => "s#{shift.id}:c#{snap[:correction_revision]}:d#{snap[:decision_number]}:e#{fingerprint[0, 32]}",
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
      # Only when present, so existing day records keep byte-identical fingerprints.
      meal_intervals = snap[:effective_proxy].corrected_unpaid_meal_intervals
      ref["unpaid_meal_intervals"] = meal_intervals.map(&:as_stored) if meal_intervals.any?
      ref
    end

    def aggregate_break_summary(entries, work_date:)
      day_start, day_end = Timekeeping::PolicyEvaluator.guam_day_bounds(work_date)
      summaries = entries.map do |entry|
        effective_break_summary_for_day(entry[:snapshot], day_start: day_start, day_end: day_end)
      end
      keys = %w[
        paid_rest_seconds paid_meal_seconds on_duty_meal_seconds unpaid_meal_seconds
        qualifying_unpaid_meal_seconds qualifying_unpaid_meal_count paid_break_seconds unpaid_break_seconds
      ]
      keys.index_with do |key|
        values = summaries.map { |summary| summary[key] }
        values.sum(&:round) unless values.any?(&:nil?)
      end
    end

    def effective_break_summary_for_day(snapshot, day_start:, day_end:)
      shift = snapshot[:effective_proxy]
      shift_start = shift.clocked_in_at
      shift_end = shift.clocked_out_at
      starts_at = [ shift_start, day_start ].max
      ends_at = [ shift_end, day_end ].min
      full_shift = starts_at == shift_start && ends_at == shift_end
      breaks = snapshot[:breaks].select { |brk| brk.completed? && brk.started_at && brk.ended_at }
      paid, unpaid = breaks.partition(&:paid?)
      corrected = shift.corrected?

      # A correction can replace an aggregate without attributing it to named
      # break intervals. Keep the original intervals in the contributing trace.
      if corrected
        # Breaks replaced by real meal intervals leave both comparisons first (spec 8.13);
        # matching_corrected_unpaid_breaks adds the intervals as qualifying meals.
        paid = Timekeeping::PolicyEvaluator.without_replaced_breaks(paid, shift)
        unpaid = Timekeeping::PolicyEvaluator.without_replaced_breaks(unpaid, shift)
        paid_seconds = paid.sum do |brk|
          break_overlap_seconds(brk, shift_start, shift_end, recorded_duration: true)
        end.round
        paid_total = shift.paid_break_seconds.to_i
        if paid_seconds != paid_total
          paid = []
          corrected_paid = paid_total if full_shift || paid_total.zero?
          paid_total_replaced = true
        end

        unpaid = Timekeeping::PolicyEvaluator.matching_corrected_unpaid_breaks(shift, shift_end: shift_end, breaks: unpaid)
        unpaid_total = shift.unpaid_break_seconds.to_i
        if unpaid.sum { |brk| brk.duration_seconds.to_i } != unpaid_total
          unpaid = []
          corrected_unpaid = unpaid_total if full_shift || unpaid_total.zero?
          unpaid_total_replaced = true
        end
      end

      summary = Hash.new(0r)
      paid.each do |brk|
        key = if brk.paid_rest?
          "paid_rest_seconds"
        elsif brk.on_duty_meal?
          "on_duty_meal_seconds"
        else
          "paid_meal_seconds"
        end
        summary[key] += break_overlap_seconds(brk, starts_at, ends_at, recorded_duration: corrected)
      end

      unpaid.each do |brk|
        seconds = break_overlap_seconds(brk, starts_at, ends_at, recorded_duration: corrected)
        summary["unpaid_meal_seconds"] += seconds
        if seconds.positive? && brk.qualifying_unpaid_meal?
          summary["qualifying_unpaid_meal_seconds"] += seconds
          # Counts the meals the 5-hour rule accepts (PolicyEvaluator::MEAL_PERIOD_SECONDS); a shorter lunch is unpaid but isn't one.
          summary["qualifying_unpaid_meal_count"] += 1 if PolicyEvaluator.meal_period?(brk)
        end
      end

      summary.transform_values!(&:round)
      summary["paid_break_seconds"] = if paid_total_replaced
        corrected_paid
      else
        summary.values_at("paid_rest_seconds", "paid_meal_seconds", "on_duty_meal_seconds").sum.round
      end
      summary["unpaid_break_seconds"] = unpaid_total_replaced ? corrected_unpaid : summary["unpaid_meal_seconds"].round
      summary
    end

    def break_overlap_seconds(brk, starts_at, ends_at, recorded_duration:)
      break_end = recorded_duration ? brk.started_at + brk.duration_seconds.to_i : brk.ended_at
      left = [ brk.started_at, starts_at ].max
      right = [ break_end, ends_at ].min
      [ right.to_r - left.to_r, 0r ].max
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

    # Only closed pairs have a stable span to include in an approved day revision.
    # Evaluates emergency attestation per exact shift pair so an attested pair
    # can never mark a separate unattested >14h pair as attested.
    def extract_split_shift_trace(entries, now:, accessible_shift_ids: nil)
      related_shift_ids = []
      pairs_by_key = {}

      entries.each do |entry|
        snapshot = entry[:snapshot]
        related = snapshot[:all_subject_proxies].select do |shift|
          shift.completed? && shift.clocked_out_at.present? &&
            (accessible_shift_ids.nil? || accessible_shift_ids.include?(shift.id))
        end
        split = Timekeeping::PolicyEvaluator.split_shift_analysis(
          shift: snapshot[:effective_proxy],
          related_shifts: related,
          now: now
        )
        related_shift_ids.concat(split[:pairs].map { |pair| pair[:related_shift_id] })
        next if split[:pairs].empty?

        applicable_exceptions = Timekeeping::PolicyEvaluator.applicable_exceptions_for_shift(
          shift: snapshot[:effective_proxy],
          own_exceptions: snapshot[:exceptions],
          related_shifts: related,
          affected_dates: [],
          split_pairs: split[:pairs]
        )

        split[:pairs].each do |pair|
          pair_key = [ pair[:first_shift].id, pair[:second_shift].id ].compact.sort
          next if pairs_by_key.key?(pair_key)

          exceeds = pair[:exceeds_14_hours] == true
          recorded = exceeds && applicable_exceptions.any? do |exc|
            Timekeeping::PolicyEvaluator.exception_matches_split_pair?(exc, pair: pair)
          end
          approved = exceeds && pair[:completed_pair] && applicable_exceptions.any? do |exc|
            exc.employer_attestation? && Timekeeping::PolicyEvaluator.exception_matches_split_pair?(exc, pair: pair)
          end
          pending_approval = recorded && !approved

          pairs_by_key[pair_key] = {
            "first_shift_id" => pair[:first_shift].id,
            "second_shift_id" => pair[:second_shift].id,
            "span_seconds" => pair[:span_seconds],
            "overnight" => pair[:overnight] == true,
            "exceeds_14_hours" => exceeds,
            "emergency_recorded" => recorded,
            "emergency_approved" => approved,
            "emergency_pending_approval" => pending_approval
          }
        end
      end

      pairs = pairs_by_key.values.sort_by { |p| [ p["first_shift_id"].to_i, p["second_shift_id"].to_i ] }
      exceeding_pairs = pairs.select { |p| p["exceeds_14_hours"] }

      trace = {
        "detected" => pairs.any?,
        "overnight" => pairs.any? { |p| p["overnight"] },
        "span_seconds" => pairs.filter_map { |p| p["span_seconds"] }.max,
        "exceeds_14_hours" => exceeding_pairs.any?,
        "emergency_recorded" => exceeding_pairs.any? && exceeding_pairs.all? { |p| p["emergency_recorded"] },
        "emergency_approved" => exceeding_pairs.any? && exceeding_pairs.all? { |p| p["emergency_approved"] },
        "emergency_pending_approval" => exceeding_pairs.any? { |p| p["emergency_pending_approval"] },
        "related_shift_ids" => related_shift_ids.compact.uniq.sort
      }

      [ trace, pairs ]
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
