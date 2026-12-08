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
  # - Employer self-review policy is enforced across every actionable category
  #   (a viewer's own pending shifts, leave requests, PINs, and statement requests
  #   are never presented as self-actionable).
  # - Strictly hours, status, dates, counts, and worker names only — never pay
  #   rates, wages, tax details, sensitive identifiers, PDFs, tokens, or emails.
  # - Dark-gated behind the per-company timekeeping.phone_clock switch.
  class TodayAttention
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    STAFF_CONTROLLER_PATH = "api/v1/admin/timekeeping_today"
    STAFF_SCOPE = :staff
    SUPERVISOR_SCOPE = :supervisor
    SCOPES = [ STAFF_SCOPE, SUPERVISOR_SCOPE ].freeze

    PENDING_LOOKBACK_DAYS = 90
    MISSING_CATEGORY_LOOKBACK_DAYS = 30
    SHIFT_SCAN_LIMIT = 500
    WEEKLY_OVERTIME_THRESHOLD_SECONDS = 40 * 3600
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
      authorize_viewer!(company: company, actor: actor, scope: scope)

      ActiveRecord::Base.uncached do
        assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
        self_employee_ids = EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
        can_manage_admin = staff?(scope) && StaffRolePolicy.allowed?(actor, :manage_client_administration, company: company)

        whos_working = Timekeeping::TeamActivity.new.whos_working_for_groups(
          company: company,
          assigned_group_ids: assigned_group_ids,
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
      authorize_viewer!(company: company, actor: actor, scope: scope)

      assigned_group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
      Timekeeping::TeamActivity.new.whos_working_for_groups(
        company: company,
        assigned_group_ids: assigned_group_ids,
        now: now
      )
    end

    private

    def assert_scope!(scope)
      raise ArgumentError, "Unknown scope: #{scope.inspect}" unless SCOPES.include?(scope)
    end

    def staff?(scope)
      scope == STAFF_SCOPE
    end

    def authorize_viewer!(company:, actor:, scope:)
      raise ModuleSwitch::Off, SWITCH_KEY unless company && ModuleSwitch.on?(company, SWITCH_KEY)

      if staff?(scope)
        unless !actor&.time_supervisor? && Timekeeping::ShiftReview.can_review_company?(
          user: actor,
          company: company,
          request_method: "GET",
          action_name: "show",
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
      items << open_clocks_category(company: company, scope: scope, whos_working: whos_working) if assigned_group_ids.any?

      pending_entry, shift_missing_entry = shift_queue_categories(
        company: company,
        actor: actor,
        scope: scope,
        assigned_group_ids: assigned_group_ids,
        self_employee_ids: self_employee_ids,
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

    # 1. Open clocks (active shifts in viewer's review groups, highlighting stale / auto-clockout risk)
    def open_clocks_category(company:, scope:, whos_working:)
      working = Array(whos_working["working"])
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
      missing_since_date = today - MISSING_CATEGORY_LOOKBACK_DAYS

      completed_shifts = TimekeepingShift.where(company_id: company.id, status: "completed", clock_in_work_date: since_date..today)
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
        .recent_first
        .limit(SHIFT_SCAN_LIMIT)
        .to_a

      subject_ids = completed_shifts.map(&:clock_subject_id).uniq
      historical_assignments = subject_ids.empty? ? {} : TimekeepingWorkerAssignment
        .where(company_id: company.id, clock_subject_id: subject_ids)
        .to_a.group_by(&:clock_subject_id)

      scoped_shifts = completed_shifts.select do |shift|
        employee_id = shift.clock_subject&.employee_id
        next false if employee_id.nil? || self_employee_ids.include?(employee_id)

        Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
          shift: shift,
          assigned_group_ids: assigned_group_ids,
          historical_assignments_by_subject: historical_assignments
        )
      end

      pending_entry = build_pending_time_category(
        company: company,
        scope: scope,
        scoped_shifts: scoped_shifts,
        assigned_group_ids: assigned_group_ids,
        historical_assignments: historical_assignments,
        now: now
      )

      missing_entry = build_missing_work_categories_category(
        company: company,
        actor: actor,
        scope: scope,
        scoped_completed_shifts: scoped_shifts.select { |s| s.clock_in_work_date >= missing_since_date },
        assigned_group_ids: assigned_group_ids,
        self_employee_ids: self_employee_ids
      )

      [ pending_entry, missing_entry ]
    end

    def build_pending_time_category(company:, scope:, scoped_shifts:, assigned_group_ids:, historical_assignments:, now:)
      review_states = scoped_shifts.empty? ? {} : Timekeeping::ShiftReview.new.current_review_states_for(
        company: company,
        shifts: scoped_shifts,
        now: now
      )

      # Precompute weekly worked seconds per (clock_subject_id, workweek_started_on)
      # across scoped shifts so weekly >40h overtime flags are detected accurately.
      weekly_worked_by_key = Hash.new(0)
      effective_worked_by_shift = {}
      scoped_shifts.each do |shift|
        state = review_states[shift.id]
        effective = Timekeeping::ShiftReview.effective_shift_proxy_for(shift, state&.dig(:latest_correction))
        worked = Timekeeping::PolicyEvaluator.effective_worked_seconds(effective, now: now, breaks: shift.breaks.to_a)
        effective_worked_by_shift[shift.id] = worked
        weekly_worked_by_key[[ shift.clock_subject_id, effective.workweek_started_on ]] += worked
      end

      hours_alerts = scoped_shifts.empty? ? {} : Timekeeping::HoursAlerts.for_shifts(
        company: company,
        shifts: scoped_shifts,
        now: now,
        assigned_group_ids: assigned_group_ids,
        historical_assignments_by_subject: historical_assignments
      )

      pending_approval_ids = Set.new
      overtime_pending_ids = Set.new
      auto_closed_ids = Set.new
      exception_ids = Set.new

      scoped_shifts.each do |shift|
        state = review_states[shift.id]
        next unless state

        review_status = state[:review_status]
        decision = state[:decision]
        needs_approval = review_status == "pending" || review_status == "needs_correction"
        ot_explicit_pending = decision&.overtime_authorization_status == "pending"

        worked = effective_worked_by_shift[shift.id].to_i
        effective = Timekeeping::ShiftReview.effective_shift_proxy_for(shift, state[:latest_correction])
        weekly_worked = weekly_worked_by_key[[ shift.clock_subject_id, effective.workweek_started_on ]]
        ot_hours_triggered = worked > Timekeeping::ShiftReview::DAILY_ALERT_THRESHOLD_SECONDS ||
          weekly_worked > WEEKLY_OVERTIME_THRESHOLD_SECONDS ||
          hours_alerts[shift.id]&.dig("triggered") == true

        ot_pending = ot_explicit_pending || (needs_approval && ot_hours_triggered)
        next unless needs_approval || ot_pending

        pending_approval_ids << shift.id if needs_approval
        overtime_pending_ids << shift.id if ot_pending
        auto_closed_ids << shift.id if shift.auto_closure.present?
        exception_ids << shift.id if shift.shift_exceptions.any?
      end

      actionable_ids = pending_approval_ids | overtime_pending_ids
      total_count = actionable_ids.size

      severity = if auto_closed_ids.any? || overtime_pending_ids.any? || exception_ids.any?
        "critical"
      elsif total_count.positive?
        "warning"
      else
        "info"
      end

      only_overtime = pending_approval_ids.empty? && overtime_pending_ids.any?
      review_path = if staff?(scope)
        only_overtime ? "/companies/#{company.id}/timekeeping-review?flag=overtime" : "/companies/#{company.id}/timekeeping-review?status=pending"
      else
        only_overtime ? "/supervisor?flag=overtime" : "/supervisor?status=pending"
      end

      parts = []
      parts << "#{pluralize(pending_approval_ids.size, 'shift')} awaiting approval" if pending_approval_ids.any?
      parts << "#{pluralize(overtime_pending_ids.size, 'overtime item')} pending" if overtime_pending_ids.any?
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
          "overtime_pending_count" => overtime_pending_ids.size,
          "auto_closed_count" => auto_closed_ids.size,
          "exception_count" => exception_ids.size
        }
      }
    end

    def build_missing_work_categories_category(company:, actor:, scope:, scoped_completed_shifts:, assigned_group_ids:, self_employee_ids:)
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

      shift_missing_count = 0
      if TimekeepingWorkCategory.active.where(company_id: company.id).exists?
        active_shifts = TimekeepingShift.active.where(company_id: company.id)
          .includes(:work_choice_record, :work_category_switches, clock_subject: :employee)
          .to_a
        active_subject_ids = active_shifts.map(&:clock_subject_id).uniq
        active_history = active_subject_ids.empty? ? {} : TimekeepingWorkerAssignment
          .where(company_id: company.id, clock_subject_id: active_subject_ids)
          .to_a.group_by(&:clock_subject_id)

        scoped_active = active_shifts.select do |shift|
          employee_id = shift.clock_subject&.employee_id
          next false if employee_id.nil? || self_employee_ids.include?(employee_id)

          Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
            shift: shift,
            assigned_group_ids: assigned_group_ids,
            historical_assignments_by_subject: active_history
          )
        end

        (scoped_active + scoped_completed_shifts).uniq(&:id).each do |shift|
          next if work_lines_shift_ids.include?(shift.id)
          next if shift.work_choice_record&.work_category_id.present?
          next if shift.work_category_switches.any?

          shift_missing_count += 1
        end
      end

      total_count = work_lines_count + shift_missing_count

      review_path, review_label = if staff?(scope) && work_lines_count.positive?
        [ "/companies/#{company.id}/timekeeping-work-details", "Review work details" ]
      elsif staff?(scope)
        [ "/companies/#{company.id}/timekeeping-review?status=pending", "Review shifts" ]
      else
        [ "/supervisor?status=pending", "Review shifts" ]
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

      review_path = staff?(scope) ? "/companies/#{company.id}/timekeeping-review?status=pending" : "/supervisor?status=pending"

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

      pending_rows = requests.select(:id, :start_date).to_a
      pending_count = pending_rows.size
      today = PayrollBusinessClock.date_for(now)
      upcoming_soon = pending_rows.count { |row| row.start_date <= today + 7.days }

      review_path = staff?(scope) ? "/companies/#{company.id}/timekeeping-leave" : "/supervisor/leave"

      summary = if pending_count.zero?
        "No leave requests waiting for review."
      elsif upcoming_soon.positive?
        "#{pluralize(pending_count, 'leave request')} waiting (#{upcoming_soon} starting within 7 days)"
      else
        "#{pluralize(pending_count, 'leave request')} waiting for a decision"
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
        "title" => "Statement requests",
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

    def pluralize(count, singular, plural = nil)
      word = count == 1 ? singular : (plural || "#{singular}s")
      "#{count} #{word}"
    end
  end
end
