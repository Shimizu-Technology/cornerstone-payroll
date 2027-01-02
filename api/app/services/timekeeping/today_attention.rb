# frozen_string_literal: true

require "set"

module Timekeeping
  # Today attention and live Who's Working workspace payload (p3.08, #881).
  #
  # Aggregates actionable timekeeping items for the current company strictly
  # within the viewer's authorized role, capabilities, and review groups:
  #   1. open_clocks               — active open shifts (highlighting stale / auto-clockout risk)
  #   2. pending_time_and_overtime — pending shift approvals, auto-closed/exception shifts, pending OT
  #   3. missing_work_categories   — time entries missing a required/expected work category
  #   4. cutoff_problems           — approaching/overdue effective cutoff with pending approvals or unacknowledged notice
  #   5. leave                     — pending leave requests awaiting decision
  #   6. locked_pins               — locked kiosk worker PINs (and paused kiosks) needing help
  #   7. statement_requests        — open kiosk pay-stub delivery requests
  #
  # Privacy & authorization guarantees:
  # - Every row links ONLY to a review path the viewer is authorized to open.
  # - A firm owner or admin also sees people outside their review groups on the
  #   live board, view only (TeamActivity.whole_team_viewer?). Those people never
  #   count in an attention category.
  # - Employer self-review policy is enforced across every actionable category
  #   (a viewer's own pending shifts, leave requests, PINs, and statement requests
  #   are never presented as self-actionable).
  # - Strictly hours, status, dates, counts, and worker names only — never pay
  #   rates, wages, tax details, sensitive identifiers, PDFs, tokens, or emails.
  # - Open wherever the phone clock is on. The Phase 3 categories (cutoff, leave,
  #   statement requests) keep their own Timekeeping::RealCompanyRollout gates, so
  #   a real company with only the phone clock sees who's working and its shifts.
  class TodayAttention
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    STAFF_CONTROLLER_PATH = "api/v1/admin/timekeeping_today"
    STAFF_SCOPE = :staff
    SUPERVISOR_SCOPE = :supervisor
    SCOPES = [ STAFF_SCOPE, SUPERVISOR_SCOPE ].freeze

    # An active, operating company, not a practice copy, with the phone clock
    # switch open. Who is clocked in doesn't depend on Cutoff notices; each Phase 3
    # category below checks that rollout itself and is left out where it's off.
    def self.available?(company)
      company.is_a?(Company) && company.active? && company.operating? &&
        !company.practice_copy? && ModuleSwitch.on?(company, SWITCH_KEY)
    end

    PENDING_LOOKBACK_DAYS = 90
    SHIFT_SCAN_LIMIT = 500
    # A batch undo (p3.09) returns a shift to waiting with a "pending" decision,
    # so undecided means no decision or a pending one.
    DIRECT_ACTIONABLE_SQL = <<~SQL.squish.freeze
      (
        ta_latest_dec.id IS NULL
        OR ta_latest_dec.review_status IN ('pending', 'needs_correction')
        OR (ta_latest_dec.review_status = 'approved' AND ta_latest_dec.overtime_authorization_status = 'pending')
        OR ta_latest_dec.target_source_revision != COALESCE(ta_latest_corr.revision_number, 0)
        OR ta_latest_dec.shift_correction_id IS DISTINCT FROM ta_latest_corr.id
      )
    SQL
    STALE_DECISION_SQL = <<~SQL.squish.freeze
      (
        timekeeping_shifts.updated_at > ta_latest_dec.decided_at
        OR EXISTS (
          SELECT 1 FROM timekeeping_shift_exceptions ex
          WHERE ex.company_id = timekeeping_shifts.company_id
            AND ex.clock_subject_id = timekeeping_shifts.clock_subject_id
            AND ex.recorded_at > ta_latest_dec.decided_at
            AND (
              ex.shift_id = timekeeping_shifts.id
              OR ex.related_shift_id = timekeeping_shifts.id
              OR (ex.work_date >= ta_window.window_from AND ex.work_date <= ta_window.window_to)
            )
        )
        OR EXISTS (
          SELECT 1 FROM timekeeping_shifts ns
          WHERE ns.company_id = timekeeping_shifts.company_id
            AND ns.clock_subject_id = timekeeping_shifts.clock_subject_id
            AND ns.id != timekeeping_shifts.id
            AND ns.updated_at > ta_latest_dec.decided_at
            AND ns.clock_in_work_date <= ta_window.window_to
            AND (
              ns.clock_out_work_date >= ta_window.window_from
              OR (ns.clock_out_work_date IS NULL AND ns.clock_in_work_date >= (ta_window.window_from - 2))
            )
        )
        OR EXISTS (
          SELECT 1 FROM timekeeping_shift_corrections nc
          INNER JOIN timekeeping_shifts ncs
            ON ncs.id = nc.shift_id AND ncs.company_id = nc.company_id
          LEFT JOIN timekeeping_shift_corrections ncp
            ON ncp.id = nc.supersedes_correction_id AND ncp.company_id = nc.company_id
          WHERE nc.company_id = timekeeping_shifts.company_id
            AND nc.clock_subject_id = timekeeping_shifts.clock_subject_id
            AND nc.recorded_at > ta_latest_dec.decided_at
            AND (
              (nc.corrected_clock_in_work_date <= ta_window.window_to AND nc.corrected_clock_out_work_date >= ta_window.window_from)
              OR (ncs.clock_in_work_date <= ta_window.window_to AND COALESCE(ncs.clock_out_work_date, ncs.clock_in_work_date) >= ta_window.window_from)
              OR (ncp.id IS NOT NULL AND ncp.corrected_clock_in_work_date <= ta_window.window_to AND ncp.corrected_clock_out_work_date >= ta_window.window_from)
            )
        )
        OR EXISTS (
          SELECT 1 FROM employee_work_profiles ewp
          WHERE ewp.company_id = timekeeping_shifts.company_id
            AND ewp.employee_id = timekeeping_clock_subjects.employee_id
            AND ewp.updated_at > ta_latest_dec.decided_at
            AND ewp.effective_on <= ta_window.eff_in
            AND (ewp.ends_on IS NULL OR ewp.ends_on >= ta_window.eff_in)
        )
        OR EXISTS (
          SELECT 1 FROM company_workweeks cw
          WHERE cw.company_id = timekeeping_shifts.company_id
            AND cw.updated_at > ta_latest_dec.decided_at
            AND cw.effective_on <= ta_window.window_to
            AND (cw.ends_on IS NULL OR cw.ends_on >= ta_window.window_from)
        )
      )
    SQL
    CANDIDATE_ACTIONABLE_SQL = "(#{DIRECT_ACTIONABLE_SQL} OR #{STALE_DECISION_SQL})".freeze
    CANDIDATE_PRIORITY_ORDER_SQL = "CASE WHEN #{DIRECT_ACTIONABLE_SQL} THEN 0 ELSE 1 END ASC".freeze
    SEVERITY_RANK = { "critical" => 0, "warning" => 1, "info" => 2 }.freeze
    CATEGORY_ORDER = %w[
      cutoff_problems
      open_clocks
      pending_time_and_overtime
      missing_work_categories
      locked_pins
      leave
      statement_requests
    ].freeze

    Error = Timekeeping::ShiftReview::Error
    ForbiddenError = Timekeeping::ShiftReview::ForbiddenError

    def payload(company:, actor:, scope:, now: Time.current.floor(6))
      assert_scope!(scope)
      authorize_viewer!(company: company, actor: actor, scope: scope, action_name: "show")

      ActiveRecord::Base.uncached do
        assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
        self_employee_ids = EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
        can_manage_admin = staff?(scope) && StaffRolePolicy.allowed?(actor, :manage_client_administration, company: company)

        whos_working = Timekeeping::TeamActivity.new.whos_working_for_groups(
          company: company,
          assigned_group_ids: assigned_group_ids,
          whole_team: whole_team?(actor, scope),
          actor: actor,
          now: now
        )

        categories = build_categories(
          company: company,
          actor: actor,
          scope: scope,
          assigned_group_ids: assigned_group_ids,
          self_employee_ids: self_employee_ids,
          can_manage_admin: can_manage_admin,
          whos_working: whos_working,
          now: now
        )

        attention_items = categories
          .select { |entry| entry["count"].positive? }
          .sort_by { |entry| [ SEVERITY_RANK.fetch(entry["severity"], 9), CATEGORY_ORDER.index(entry["category"]) || 99 ] }

        {
          "company_id" => company.id,
          "scope" => staff?(scope) ? "staff" : "supervisor",
          "timezone" => PayrollBusinessClock::TIME_ZONE,
          "as_of" => now.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
          "work_date" => PayrollBusinessClock.date_for(now).iso8601,
          "review_groups_assigned" => assigned_group_ids.any?,
          "attention_count" => attention_items.sum { |entry| entry["count"] },
          "attention_items" => attention_items,
          "categories" => categories,
          "whos_working" => whos_working
        }
      end
    end

    def whos_working_payload(company:, actor:, scope:, now: Time.current.floor(6))
      assert_scope!(scope)
      authorize_viewer!(company: company, actor: actor, scope: scope, action_name: "whos_working")

      assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
      Timekeeping::TeamActivity.new.whos_working_for_groups(
        company: company,
        assigned_group_ids: assigned_group_ids,
        whole_team: whole_team?(actor, scope),
        actor: actor,
        now: now
      )
    end

    private

    def whole_team?(actor, scope)
      staff?(scope) && Timekeeping::TeamActivity.whole_team_viewer?(actor)
    end

    def assert_scope!(scope)
      raise ArgumentError, "Unknown scope: #{scope.inspect}" unless SCOPES.include?(scope)
    end

    def staff?(scope)
      scope == STAFF_SCOPE
    end

    def authorize_viewer!(company:, actor:, scope:, action_name: "show")
      raise ModuleSwitch::Off, SWITCH_KEY unless self.class.available?(company)

      if staff?(scope)
        unless !actor&.time_supervisor? && Timekeeping::ShiftReview.can_review_company?(
          user: actor,
          company: company,
          request_method: "GET",
          action_name: action_name,
          controller_path: STAFF_CONTROLLER_PATH
        )
          raise ForbiddenError.new("today_unauthorized", "You are not authorized to view Today attention for this company.")
        end
      else
        allowed = actor.is_a?(User) &&
          actor.active? &&
          actor.time_supervisor? &&
          actor.payroll_access_allowed?(deactivate_closed_practice: false) &&
          Current.view_as_grant.blank? &&
          company.active? &&
          company.operating? &&
          !company.practice_copy? &&
          Timekeeping::ShiftReview.supervisor_can_review_company?(user: actor, company: company)
        raise ForbiddenError.new("today_unauthorized", "You are not authorized to view Today attention for this company.") unless allowed
      end
    end

    def build_categories(company:, actor:, scope:, assigned_group_ids:, self_employee_ids:, can_manage_admin:, whos_working:, now:)
      items = []
      if assigned_group_ids.any?
        items << open_clocks_category(
          company: company,
          scope: scope,
          whos_working: whos_working,
          self_employee_ids: self_employee_ids
        )
      end

      pending_entry, shift_missing_entry = shift_queue_categories(
        company: company,
        actor: actor,
        scope: scope,
        assigned_group_ids: assigned_group_ids,
        # A named self-approver's own shifts count in their queues (Timekeeping::SelfApproval);
        # open clocks and leave still leave them out.
        self_employee_ids: SelfApproval.blocked_employee_ids(company: company, actor: actor),
        now: now
      )
      items << pending_entry if pending_entry
      items << shift_missing_entry if shift_missing_entry

      cutoff_entry = cutoff_problems_category(
        company: company,
        actor: actor,
        scope: scope,
        assigned_group_ids: assigned_group_ids,
        now: now
      )
      items << cutoff_entry if cutoff_entry

      leave_entry = leave_category(
        company: company,
        actor: actor,
        scope: scope,
        assigned_group_ids: assigned_group_ids,
        self_employee_ids: self_employee_ids,
        now: now
      )
      items << leave_entry if leave_entry

      pin_entry = locked_pins_category(
        company: company,
        actor: actor,
        scope: scope,
        assigned_group_ids: assigned_group_ids,
        can_manage_admin: can_manage_admin
      )
      items << pin_entry if pin_entry

      statement_entry = statement_requests_category(
        company: company,
        actor: actor,
        scope: scope,
        assigned_group_ids: assigned_group_ids
      )
      items << statement_entry if statement_entry

      items
    end

    # 1. Open clocks (active shifts in viewer's review groups, highlighting stale / auto-clockout risk).
    # Excludes the viewer's own open shifts from actionable attention counts/items while
    # preserving read-only visibility on the Who's Working board.
    def open_clocks_category(company:, scope:, whos_working:, self_employee_ids: Set.new)
      working = Array(whos_working["working"]).reject do |row|
        row["view_only"] || (row["employee_id"].present? && self_employee_ids.include?(row["employee_id"].to_i))
      end
      open_count = working.size
      overdue_count = working.count { |row| row["stale_reason"] == "overdue_auto_close" }
      stale_count = working.count { |row| row["stale"] }
      on_break_count = working.count { |row| row["status"] == "on_break" }

      severity = if stale_count.positive?
        "critical"
      else
        "info"
      end

      review_path, review_label = if staff?(scope)
        if overdue_count.positive?
          [ "/companies/#{company.id}/timekeeping-review?flag=stuck", "Review stuck clocks" ]
        else
          [ "/companies/#{company.id}/timekeeping-team", "Open Who's Working" ]
        end
      elsif overdue_count.positive?
        [ "/supervisor?flag=stuck", "Review stuck clocks" ]
      else
        [ "/supervisor/today#whos-working", "View Who's Working" ]
      end

      summary = if open_count.zero?
        "No open clocks right now."
      elsif stale_count.positive?
        "#{pluralize(open_count, 'open clock')} (#{stale_count} stale or nearing auto-clock-out)"
      elsif on_break_count.positive?
        "#{pluralize(open_count, 'worker')} clocked in (#{on_break_count} on break)"
      else
        "#{pluralize(open_count, 'worker')} currently clocked in"
      end

      {
        "category" => "open_clocks",
        "title" => "Open clocks",
        "count" => open_count,
        "severity" => severity,
        "summary" => summary,
        "review_path" => review_path,
        "review_label" => review_label,
        "details" => {
          "open_count" => open_count,
          "stale_count" => stale_count,
          "overdue_count" => overdue_count,
          "on_break_count" => on_break_count
        }
      }
    end

    # 2 & 3. Pending time and overtime + Missing work categories
    def shift_queue_categories(company:, actor:, scope:, assigned_group_ids:, self_employee_ids:, now:)
      return [ nil, nil ] if assigned_group_ids.empty?

      today = PayrollBusinessClock.date_for(now)
      since_date = today - PENDING_LOOKBACK_DAYS
      shift_review = Timekeeping::ShiftReview.new

      # Scope by authorized review groups, exclude self-review shifts (self-review
      # shifts remain visible as read-only self_review_blocked rows in ShiftReview,
      # but are never counted as viewer-actionable in Today attention), and filter
      # to candidate actionable / workweek-bounded stale shifts in SQL BEFORE limit.
      scope_rel = shift_review.authorized_shifts_scope(
        company_id: company.id,
        target_group_ids: assigned_group_ids,
        from_date: since_date,
        to_date: today
      ).where(status: "completed")
        .joins(:clock_subject)
        .where.not(timekeeping_clock_subjects: { employee_id: nil })

      if self_employee_ids.any?
        scope_rel = scope_rel.where.not(timekeeping_clock_subjects: { employee_id: self_employee_ids.to_a })
      end

      scoped_shifts = filter_candidate_actionable_shifts(scope_rel)
        .includes(
          :breaks,
          :punches,
          :recovery_events,
          :shift_exceptions,
          :auto_closure,
          :corrections,
          :review_decisions,
          :work_category_switches,
          { work_choice_record: %i[site work_category schedule review_group] },
          { clock_subject: :employee }
        )
        .order(Arel.sql(CANDIDATE_PRIORITY_ORDER_SQL))
        .recent_first
        .limit(SHIFT_SCAN_LIMIT)
        .to_a

      review_states = scoped_shifts.empty? ? {} : shift_review.current_review_states_for(
        company: company,
        shifts: scoped_shifts,
        now: now
      )

      pending_entry = build_pending_time_category(
        company: company,
        scope: scope,
        shift_review: shift_review,
        assigned_group_ids: assigned_group_ids,
        scoped_shifts: scoped_shifts,
        review_states: review_states,
        now: now
      )

      # Evaluate missing categories over the exact same candidate to-do shift set so counts align 1:1 with ShiftReview ?status=needs_review&flag=missing_category.
      missing_entry = build_missing_work_categories_category(
        company: company,
        actor: actor,
        scope: scope,
        scoped_completed_shifts: scoped_shifts,
        review_states: review_states
      )

      [ pending_entry, missing_entry ]
    end

    def filter_candidate_actionable_shifts(scope_rel)
      scope_rel
        .joins(
          "LEFT JOIN LATERAL (" \
          "  SELECT c.id, c.revision_number, " \
          "         c.corrected_clock_in_work_date, c.corrected_clock_out_work_date, " \
          "         c.corrected_workweek_started_on " \
          "  FROM timekeeping_shift_corrections c " \
          "  WHERE c.company_id = timekeeping_shifts.company_id " \
          "    AND c.shift_id = timekeeping_shifts.id " \
          "  ORDER BY c.revision_number DESC, c.id DESC " \
          "  LIMIT 1" \
          ") ta_latest_corr ON TRUE"
        )
        .joins(
          "LEFT JOIN LATERAL (" \
          "  SELECT d.id, d.review_status, d.overtime_authorization_status, " \
          "         d.target_source_revision, d.shift_correction_id, d.decided_at " \
          "  FROM timekeeping_shift_review_decisions d " \
          "  WHERE d.company_id = timekeeping_shifts.company_id " \
          "    AND d.shift_id = timekeeping_shifts.id " \
          "  ORDER BY d.decision_number DESC, d.id DESC " \
          "  LIMIT 1" \
          ") ta_latest_dec ON TRUE"
        )
        .joins(
          "CROSS JOIN LATERAL (" \
          "  SELECT eff_in, eff_out, " \
          "         LEAST(eff_ww, eff_in - 1) AS window_from, " \
          "         CASE WHEN eff_out > (eff_ww + 6) THEN eff_out + 6 " \
          "              ELSE GREATEST(eff_ww + 6, eff_out + 1) END AS window_to " \
          "  FROM (" \
          "    SELECT " \
          "      COALESCE(ta_latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date) AS eff_in, " \
          "      COALESCE(ta_latest_corr.corrected_clock_out_work_date, timekeeping_shifts.clock_out_work_date, " \
          "               ta_latest_corr.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date) AS eff_out, " \
          "      COALESCE(ta_latest_corr.corrected_workweek_started_on, timekeeping_shifts.workweek_started_on) AS eff_ww" \
          "  ) ta_eff_dates" \
          ") ta_window"
        )
        .where(CANDIDATE_ACTIONABLE_SQL)
    end

    def build_pending_time_category(company:, scope:, shift_review:, assigned_group_ids:, scoped_shifts:, review_states:, now:)
      pending_only_ids = Set.new
      needs_correction_ids = Set.new
      approved_ot_pending_ids = Set.new
      pending_approval_ids = Set.new
      overtime_pending_ids = Set.new
      auto_closed_ids = Set.new
      exception_ids = Set.new

      scoped_shifts.each do |shift|
        state = review_states[shift.id]
        next unless state

        review_status = state[:review_status]
        next if review_status == "denied"

        decision = state[:decision]
        overtime_flagged = state[:overtime_flagged] == true
        needs_approval = review_status == "pending" || review_status == "needs_correction"
        ot_explicit_pending = CutoffPendingApprovals.overtime_waiting?(
          review_status: review_status, overtime_status: decision&.overtime_authorization_status
        )
        ot_pending = ot_explicit_pending || (needs_approval && overtime_flagged)
        next unless needs_approval || ot_pending

        pending_only_ids << shift.id if review_status == "pending"
        needs_correction_ids << shift.id if review_status == "needs_correction"
        approved_ot_pending_ids << shift.id if ot_explicit_pending
        pending_approval_ids << shift.id if needs_approval
        overtime_pending_ids << shift.id if ot_pending
        auto_closed_ids << shift.id if shift.auto_closure.present?
        exception_ids << shift.id if shift.shift_exceptions.any?
      end

      actionable_ids = pending_approval_ids | overtime_pending_ids
      projected_overtime_hours = compute_projected_overtime_hours(
        company: company,
        shift_review: shift_review,
        assigned_group_ids: assigned_group_ids,
        scoped_shifts: scoped_shifts,
        actionable_ids: actionable_ids,
        overtime_pending_ids: overtime_pending_ids,
        review_states: review_states,
        now: now
      )

      total_count = actionable_ids.size

      severity = if auto_closed_ids.any? || overtime_pending_ids.any? || exception_ids.any?
        "critical"
      elsif total_count.positive?
        "warning"
      else
        "info"
      end

      base_review_path = staff?(scope) ? "/companies/#{company.id}/timekeeping-review" : "/supervisor"
      query = if approved_ot_pending_ids.any?
        "status=needs_review"
      elsif needs_correction_ids.any? && pending_only_ids.empty?
        "status=needs_correction"
      elsif needs_correction_ids.any?
        "status=needs_review"
      else
        "status=pending"
      end
      review_path = "#{base_review_path}?#{query}"

      parts = []
      parts << "#{pluralize(pending_approval_ids.size, 'shift')} awaiting approval" if pending_approval_ids.any?
      if overtime_pending_ids.any?
        ot_summary = "#{pluralize(overtime_pending_ids.size, 'overtime item')} pending"
        ot_summary = "#{ot_summary} (#{format_hours_compact(projected_overtime_hours)} projected)" if projected_overtime_hours&.positive?
        parts << ot_summary
      end
      parts << "#{auto_closed_ids.size} auto-closed" if auto_closed_ids.any?
      parts << "#{pluralize(exception_ids.size, 'exception')}" if exception_ids.any?
      summary = parts.empty? ? "No pending shifts or overtime items." : parts.join(" · ")

      {
        "category" => "pending_time_and_overtime",
        "title" => "Pending time and overtime",
        "count" => total_count,
        "severity" => severity,
        "summary" => summary,
        "review_path" => review_path,
        "review_label" => "Review shifts",
        "details" => {
          "pending_approval_count" => pending_approval_ids.size,
          "needs_correction_count" => needs_correction_ids.size,
          "overtime_pending_count" => overtime_pending_ids.size,
          "projected_overtime_hours" => projected_overtime_hours,
          "auto_closed_count" => auto_closed_ids.size,
          "exception_count" => exception_ids.size
        }
      }
    end

    # Projects pending overtime hours strictly from shifts visible within the
    # viewer's authorized review groups (Timekeeping::ReviewVisibility), never
    # disclosing out-of-group hours, pay rates, or wages. Returns nil when the
    # calculation is incomplete (truncated shift scan, midweek workweek change
    # on any pending/visible workweek, mixed exemption within a workweek, or an
    # ambiguous cross-date unpaid meal discovered while loading additional
    # week-context shifts for the projection; pre-existing
    # ShiftReview#current_review_states_for validation on scoped_shifts is
    # unchanged).
    def compute_projected_overtime_hours(company:, shift_review:, assigned_group_ids:, scoped_shifts:, actionable_ids:, overtime_pending_ids:, review_states:, now:)
      return nil if scoped_shifts.size >= SHIFT_SCAN_LIMIT

      actionable_shifts = scoped_shifts.select { |shift| actionable_ids.include?(shift.id) }
      return 0.0 if actionable_shifts.empty?

      workweeks = CompanyWorkweek.where(company_id: company.id).order(effective_on: :desc).to_a
      earliest_ww_effective_on = workweeks.map(&:effective_on).min
      workweek_cache = {}
      workweek_for = lambda do |work_date|
        workweek_cache[work_date] ||= begin
          row = workweeks.find { |ww| ww.effective_on <= work_date && (ww.ends_on.nil? || ww.ends_on >= work_date) }
          start_weekday = row&.starts_on_weekday || 0
          {
            row: row,
            started_on: work_date - ((work_date.wday - start_weekday) % 7).days
          }
        end
      end

      midweek_change_cache = {}
      midweek_change_for = lambda do |ww_start|
        midweek_change_cache[ww_start] ||= begin
          ww_rows = (ww_start..(ww_start + 6.days)).each_with_object([]) do |d, acc|
            row = workweek_for.call(d)[:row]
            next if row.nil? && earliest_ww_effective_on && d < earliest_ww_effective_on

            acc << row
          end
          first_ww_row = ww_rows.first
          first_thresholds = CompanyWorkweek.overtime_thresholds_for(first_ww_row)
          ww_rows.map { |r| r&.starts_on_weekday || 0 }.uniq.size > 1 ||
            ww_rows.any? { |r| CompanyWorkweek.overtime_thresholds_for(r) != first_thresholds }
        end
      end

      # Check every visible pending/actionable workweek for midweek rule changes
      # before filtering by overtime_pending_ids, since ShiftReview suppresses
      # overtime_flagged on midweek-changed workweeks and cannot prove 0h OT.
      target_workweeks_by_subject = Hash.new { |h, k| h[k] = Set.new }
      min_date = nil
      max_date = nil

      actionable_shifts.each do |shift|
        latest_corr = review_states[shift.id]&.dig(:latest_correction)
        shift_breaks = shift.breaks.reject(&:undone?).sort_by { |b| [ b.started_at, b.id ] }
        proxy = Timekeeping::ShiftReview.effective_shift_proxy_for(shift, latest_corr, breaks: shift_breaks)
        dates = Timekeeping::PolicyEvaluator.affected_work_dates(proxy, now: now, breaks: shift_breaks)
        is_ot_pending = overtime_pending_ids.include?(shift.id)

        dates.each do |date|
          ww_start = workweek_for.call(date)[:started_on]
          return nil if midweek_change_for.call(ww_start)
          next unless is_ot_pending

          target_workweeks_by_subject[shift.clock_subject_id] << ww_start
          min_date = ww_start if min_date.nil? || ww_start < min_date
          ww_end = ww_start + 6.days
          max_date = ww_end if max_date.nil? || ww_end > max_date
        end
      end

      return 0.0 if overtime_pending_ids.empty? || target_workweeks_by_subject.empty?

      ot_shifts = actionable_shifts.select { |shift| overtime_pending_ids.include?(shift.id) }

      # Load all visible workweek shifts for the affected workers strictly within
      # the viewer's authorized review groups (zero out-of-group visibility leak).
      context_shifts = shift_review.authorized_shifts_scope(
        company_id: company.id,
        target_group_ids: assigned_group_ids,
        from_date: min_date - 1.day,
        to_date: max_date + 1.day
      ).where(clock_subject_id: target_workweeks_by_subject.keys)
        .includes(:breaks, :corrections, :shift_exceptions, :work_choice_record, clock_subject: :employee)
        .to_a

      shifts_by_subject = context_shifts.group_by(&:clock_subject_id)
      ot_shifts.each do |shift|
        list = shifts_by_subject[shift.clock_subject_id] ||= []
        list << shift unless list.any? { |existing| existing.id == shift.id }
      end

      employee_ids = ot_shifts.filter_map { |shift| shift.clock_subject&.employee_id }.uniq
      profiles_by_employee = if employee_ids.any?
        EmployeeWorkProfile.where(company_id: company.id, employee_id: employee_ids)
          .order(effective_on: :desc)
          .to_a
          .group_by(&:employee_id)
      else
        {}
      end

      total_projected_ot_seconds = 0r

      target_workweeks_by_subject.each do |subject_id, ww_starts|
        subject_shifts = shifts_by_subject[subject_id] || []
        employee_id = subject_shifts.first&.clock_subject&.employee_id

        ww_starts.each do |ww_start|
          return nil if midweek_change_for.call(ww_start)

          first_ww_row = (ww_start..(ww_start + 6.days)).lazy
            .map { |d| [ d, workweek_for.call(d)[:row] ] }
            .reject { |d, row| row.nil? && earliest_ww_effective_on && d < earliest_ww_effective_on }
            .map(&:last)
            .first
          first_thresholds = CompanyWorkweek.overtime_thresholds_for(first_ww_row)

          weekly_threshold_r = first_thresholds[:weekly_overtime_threshold_hours].to_r * 3600
          daily_threshold_r = first_thresholds[:daily_overtime_threshold_hours] ? (first_thresholds[:daily_overtime_threshold_hours].to_r * 3600) : nil

          all_day_exact = Hash.new(0r)
          all_day_reported = Hash.new(0r)
          decided_day_exact = Hash.new(0r)
          decided_day_reported = Hash.new(0r)

          subject_shifts.each do |other|
            other_latest = other.corrections.max_by { |c| [ c.revision_number, c.id ] }
            other_breaks = other.breaks.reject(&:undone?).sort_by { |b| [ b.started_at, b.id ] }
            other_proxy = Timekeeping::ShiftReview.effective_shift_proxy_for(other, other_latest, breaks: other_breaks)
            other_dates = Timekeeping::PolicyEvaluator.affected_work_dates(other_proxy, now: now, breaks: other_breaks)
            is_pending_ot = overtime_pending_ids.include?(other.id)

            other_dates.each do |date|
              next unless workweek_for.call(date)[:started_on] == ww_start

              slice = Timekeeping::PolicyEvaluator.shift_compensable_time_on_day(
                other_proxy,
                work_date: date,
                now: now,
                breaks: other_breaks
              )
              all_day_exact[date] += slice.exact_seconds
              all_day_reported[date] += slice.reported_seconds
              unless is_pending_ot
                decided_day_exact[date] += slice.exact_seconds
                decided_day_reported[date] += slice.reported_seconds
              end
            end
          end

          next if all_day_exact.empty?

          exempt_flags = all_day_exact.keys.map do |date|
            profile = employee_id ? (profiles_by_employee[employee_id] || []).find { |p| p.effective_on <= date && (p.ends_on.nil? || p.ends_on >= date) } : nil
            profile&.confirmed? == true && profile.exempt? == true
          end.uniq
          return nil if exempt_flags.size > 1

          exempt = exempt_flags.first == true
          all_entries = all_day_exact.keys.sort.map do |work_date|
            { work_date: work_date, exact_seconds: all_day_exact[work_date], reported_seconds: all_day_reported[work_date] }
          end
          decided_entries = decided_day_exact.keys.sort.map do |work_date|
            { work_date: work_date, exact_seconds: decided_day_exact[work_date], reported_seconds: decided_day_reported[work_date] }
          end

          all_alloc = Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
            day_entries: all_entries,
            weekly_threshold_seconds: weekly_threshold_r,
            daily_threshold_seconds: daily_threshold_r,
            exempt: exempt
          )
          decided_alloc = Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
            day_entries: decided_entries,
            weekly_threshold_seconds: weekly_threshold_r,
            daily_threshold_seconds: daily_threshold_r,
            exempt: exempt
          )

          pending_ww_ot = [ all_alloc[:exact_overtime_seconds] - decided_alloc[:exact_overtime_seconds], 0r ].max
          total_projected_ot_seconds += pending_ww_ot
        end
      end

      (total_projected_ot_seconds / 3600r).round(2).to_f
    rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
      nil
    end

    def build_missing_work_categories_category(company:, actor:, scope:, scoped_completed_shifts:, review_states:)
      work_lines_count = 0
      work_lines_shift_ids = Set.new

      # Practice work details (Unassigned) is a staff-only route; never expose or link supervisors to it.
      if staff?(scope) && Timekeeping::WorkLines.enabled?(company)
        wl_payload = Timekeeping::WorkLines::Review.new.workspace_payload(company: company, actor: actor)
        unassigned = Array(wl_payload["unassigned"]).reject { |item| item["self_review_blocked"] }
        unassigned.each do |item|
          next unless Array(item["issues"]).include?("missing_details")

          work_lines_count += 1
          work_lines_shift_ids << item["shift_id"].to_i if item["shift_id"].present?
        end
      end

      candidate_missing = scoped_completed_shifts.select do |shift|
        state = review_states[shift.id]
        next false unless state && CutoffPendingApprovals.to_do?(
          review_status: state[:review_status], overtime_status: state[:decision]&.overtime_authorization_status
        )
        next false if work_lines_shift_ids.include?(shift.id)
        next false if shift.work_choice_record&.work_category_id.present?
        next false if shift.work_category_switches.any?

        true
      end

      shift_missing_count = 0
      if candidate_missing.any?
        subject_ids = candidate_missing.map(&:clock_subject_id).uniq
        subjects_with_active_categories = TimekeepingWorkerAssignment.active
          .where(company_id: company.id, clock_subject_id: subject_ids)
          .joins(:work_categories)
          .where(timekeeping_work_categories: { company_id: company.id, status: "active" })
          .distinct
          .pluck(:clock_subject_id)
          .to_set

        shift_missing_count = candidate_missing.count { |shift| subjects_with_active_categories.include?(shift.clock_subject_id) }
      end

      total_count = work_lines_count + shift_missing_count

      review_path, review_label = if staff?(scope) && work_lines_count.positive?
        [ "/companies/#{company.id}/timekeeping-work-details", "Review work details" ]
      elsif staff?(scope)
        [ "/companies/#{company.id}/timekeeping-review?status=needs_review&flag=missing_category", "Review shifts" ]
      else
        [ "/supervisor?status=needs_review&flag=missing_category", "Review shifts" ]
      end

      summary = if total_count.zero?
        "No entries missing a work category."
      elsif work_lines_count.positive? && shift_missing_count.positive?
        "#{pluralize(work_lines_count, 'entry')} missing work details · #{pluralize(shift_missing_count, 'shift')} missing a work category"
      elsif work_lines_count.positive?
        "#{pluralize(work_lines_count, 'time entry')} missing required client, category, or task details"
      else
        "#{pluralize(shift_missing_count, 'shift')} missing a work category"
      end

      {
        "category" => "missing_work_categories",
        "title" => "Missing work categories",
        "count" => total_count,
        "severity" => total_count.positive? ? "warning" : "info",
        "summary" => summary,
        "review_path" => review_path,
        "review_label" => review_label,
        "details" => {
          "work_details_missing_count" => work_lines_count,
          "shift_category_missing_count" => shift_missing_count
        }
      }
    end

    # 4. Cutoff problems (p3.06)
    def cutoff_problems_category(company:, actor:, scope:, assigned_group_ids:, now:)
      return nil unless Timekeeping::Cutoff.enabled?(company)
      can_manage_cutoff = staff?(scope) && Timekeeping::CutoffControl.can_manage?(user: actor, company: company)
      return nil if !can_manage_cutoff && assigned_group_ids.empty?

      view = Timekeeping::CutoffManagerView.payload(company: company, viewer: actor, now: now)
      cutoff = view[:cutoff]
      notice = view[:notice]

      review_path = staff?(scope) ? "/companies/#{company.id}/timekeeping-review?status=needs_review" : "/supervisor?status=needs_review"

      if cutoff.nil?
        return {
          "category" => "cutoff_problems",
          "title" => "Cutoff problems",
          "count" => 0,
          "severity" => "info",
          "summary" => "No active payroll cutoff issues.",
          "review_path" => review_path,
          "review_label" => "Review cutoff",
          "details" => { "stage" => "none", "pending_approval_count" => 0, "unacknowledged_notice" => false }
        }
      end

      stage = cutoff[:stage].to_s
      state = cutoff[:state].to_s
      pending_count = cutoff[:pending_approval_count].to_i
      unacknowledged = notice.present? && !notice[:acknowledged]

      has_problem = stage != "none" && (pending_count.positive? || unacknowledged)
      count = if !has_problem
        0
      elsif pending_count.positive?
        pending_count
      else
        1
      end

      severity = if !has_problem
        "info"
      elsif stage == "locked" || (stage == "4h" && pending_count.positive?)
        "critical"
      else
        "warning"
      end

      summary = if !has_problem
        "No active payroll cutoff issues."
      elsif stage == "locked"
        parts = [ "Cutoff passed" ]
        parts << "#{pluralize(pending_count, 'shift')} still pending approval" if pending_count.positive?
        parts << "cutoff notice needs acknowledgment" if unacknowledged
        parts.join(" · ")
      else
        window_label = stage == "4h" ? "within 4 hours" : "within 24 hours"
        parts = [ "Cutoff approaching (#{window_label})" ]
        parts << "#{pluralize(pending_count, 'shift')} pending approval" if pending_count.positive?
        parts << "notice unacknowledged" if unacknowledged
        parts.join(" · ")
      end

      {
        "category" => "cutoff_problems",
        "title" => "Cutoff problems",
        "count" => count,
        "severity" => severity,
        "summary" => summary,
        "review_path" => review_path,
        "review_label" => "Review cutoff",
        "details" => {
          "state" => state,
          "stage" => stage,
          "cutoff_at" => cutoff[:cutoff_at],
          "pending_approval_count" => pending_count,
          "unacknowledged_notice" => unacknowledged
        }
      }
    end

    # 5. Leave requests (p3.05)
    def leave_category(company:, actor:, scope:, assigned_group_ids:, self_employee_ids:, now:)
      return nil unless Timekeeping::LeaveRequests.available?(company)
      return nil if !staff?(scope) && assigned_group_ids.empty?

      requests = TimekeepingLeaveRequest.where(company_id: company.id, status: "pending")
      if !staff?(scope)
        employee_ids = TimekeepingWorkerAssignment.active
          .where(company_id: company.id, review_group_id: assigned_group_ids)
          .distinct.pluck(:employee_id)
        requests = employee_ids.empty? ? requests.none : requests.where(employee_id: employee_ids)
      end

      requests = requests.where.not(requested_by_user_id: actor.id)
      requests = requests.where.not(employee_id: self_employee_ids.to_a) if self_employee_ids.any?

      today = PayrollBusinessClock.date_for(now)
      pending_rows = requests.select(:id, :start_date, :end_date).to_a
      pending_count = pending_rows.size
      upcoming_soon = pending_rows.count { |row| row.start_date.between?(today, today + 7.days) }
      past = pending_rows.select { |row| row.end_date < today }

      review_path = staff?(scope) ? "/companies/#{company.id}/timekeeping-leave" : "/supervisor/leave"

      summary = if pending_count.zero?
        "No leave requests waiting for review."
      else
        waiting = "#{pluralize(pending_count, 'leave request')} waiting for a decision"
        waiting += " (#{upcoming_soon} starting within 7 days)" if upcoming_soon.positive?
        if past.any?
          past_days = past.map(&:start_date).min == past.map(&:end_date).max ? "a day that has passed" : "days that have passed"
          waiting += ". #{past.size} #{past.one? ? 'is' : 'are'} for #{past_days}."
        end
        waiting
      end

      {
        "category" => "leave",
        "title" => "Leave requests",
        "count" => pending_count,
        "severity" => pending_count.positive? ? "warning" : "info",
        "summary" => summary,
        "review_path" => review_path,
        "review_label" => "Review leave",
        "details" => {
          "pending_count" => pending_count,
          "upcoming_soon_count" => upcoming_soon
        }
      }
    end

    # 6. Locked PINs (p3.04)
    def locked_pins_category(company:, actor:, scope:, assigned_group_ids:, can_manage_admin:)
      return nil if staff?(scope) && !can_manage_admin
      return nil if !staff?(scope) && assigned_group_ids.empty?
      return nil unless Timekeeping::KioskPinHelp.manageable_while_paused?(company)

      help = begin
        Timekeeping::KioskPinHelp.new.help_payload(company: company, actor: actor, scope: scope)
      rescue ModuleSwitch::Off
        return nil
      end
      locked_count = help[:locked_count].to_i
      pauses = help[:kiosk_pauses].is_a?(Hash) ? help[:kiosk_pauses] : {}
      paused_count = pauses[:paused_device_count].to_i + (pauses[:company_paused] ? 1 : 0)
      total_count = locked_count + paused_count

      review_path = staff?(scope) ? "/companies/#{company.id}/timekeeping-kiosks" : "/supervisor/kiosk-pins"

      summary = if total_count.zero?
        "No locked kiosk PINs."
      elsif locked_count.positive? && paused_count.positive?
        "#{pluralize(locked_count, 'locked worker PIN')} · #{pluralize(paused_count, 'paused kiosk')}"
      elsif locked_count.positive?
        "#{pluralize(locked_count, 'worker')} with a locked kiosk PIN"
      else
        "#{pluralize(paused_count, 'kiosk')} paused after too many failed sign-ins"
      end

      {
        "category" => "locked_pins",
        "title" => "Locked PINs",
        "count" => total_count,
        "severity" => total_count.positive? ? "critical" : "info",
        "summary" => summary,
        "review_path" => review_path,
        "review_label" => "Unlock PINs",
        "details" => {
          "locked_worker_count" => locked_count,
          "paused_kiosk_count" => paused_count
        }
      }
    end

    # 7. Statement requests (p3.07)
    def statement_requests_category(company:, actor:, scope:, assigned_group_ids:)
      return nil unless WorkerStatements.available?(company)
      return nil if !staff?(scope) && assigned_group_ids.empty?

      help = WorkerStatements::Delivery.new.help_payload(company: company, actor: actor, scope: scope)
      open_count = help[:open_request_count].to_i

      review_path = staff?(scope) ? "/companies/#{company.id}/timekeeping-pay-stubs" : "/supervisor/pay-stubs"

      summary = if open_count.zero?
        "No open pay stub requests."
      else
        "#{pluralize(open_count, 'pay stub request')} from the kiosk waiting to be sent"
      end

      {
        "category" => "statement_requests",
        "title" => "Pay stub requests",
        "count" => open_count,
        "severity" => open_count.positive? ? "warning" : "info",
        "summary" => summary,
        "review_path" => review_path,
        "review_label" => "Review requests",
        "details" => {
          "open_request_count" => open_count
        }
      }
    end

    def format_hours_compact(hours)
      formatted = format("%.2f", hours).sub(/\.?0+\z/, "")
      "#{formatted}h"
    end

    def pluralize(count, singular, plural = nil)
      word = count == 1 ? singular : (plural || "#{singular}s")
      "#{count} #{word}"
    end
  end
end
