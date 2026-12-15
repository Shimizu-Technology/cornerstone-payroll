# frozen_string_literal: true

module Timekeeping
  module WorkLines
    # The worker's side of work lines: what the editor needs, Log my day and
    # splitting a completed session.
    #
    # Writes take the phone clock's worker locks (Organization -> Company ->
    # Phone clock switch -> Employee -> User -> link -> clock subject FOR
    # UPDATE, with authorization and the session fence rechecked under them),
    # then the shift FOR UPDATE, the work log, the required-detail settings
    # FOR SHARE and the practice choice ledger and choices FOR SHARE. One
    # submission per action key: an identical retry replays its work log and
    # a different one is refused.
    class Worker
      Result = Data.define(:payload, :status_code, :replayed)

      SESSION_LIMIT = 20
      DAY_LOG_LIMIT = 50

      def initialize(link:, user:, azp: nil, origin: nil, impersonated: false, verified_session: nil, verified_assisted_fence_generation: nil)
        @link = link
        @user = user
        @company = link.company
        @employee = link.employee
        @clock = Timekeeping::PhoneClock.new(
          context: link, actor: user, link: link, azp: azp, origin: origin, impersonated: impersonated,
          verified_session: verified_session, verified_assisted_fence_generation: verified_assisted_fence_generation
        )
      end

      def payload(now: Time.current)
        today = PayrollBusinessClock.today
        enabled = WorkLines.enabled?(company)
        base = {
          "enabled" => enabled,
          "local_date" => today.iso8601,
          "limits" => {
            "earliest_work_date" => (today - MAX_PAST_DAYS).iso8601, "latest_work_date" => today.iso8601,
            "max_minutes" => MAX_MINUTES, "max_lines" => MAX_LINES, "max_text" => MAX_TEXT
          }
        }
        return base.merge("rules" => nil, "choices" => nil, "suggestions" => nil, "sessions" => [], "day_logs" => []) unless enabled

        setting = WorkLines.settings_for(company)
        with_tasks = WorkLines.categories_with_active_tasks(company)
        subject = TimekeepingClockSubject.find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id)
        base.merge(
          "rules" => WorkLines.serialize_settings(setting).except("version"),
          "choices" => WorkLines.choices_payload(company, with_tasks),
          "suggestions" => suggestions_payload(today),
          "sessions" => subject ? sessions_payload(subject, today, setting, with_tasks, now) : [],
          "day_logs" => day_logs_payload(today, setting, with_tasks)
        )
      end

      def submit_day_log!(action_key:, work_date:, lines:)
        key = WorkLines.normalize_action_key!(action_key)
        date = parse_day_log_date!(work_date)
        parsed = WorkLines.parse_lines!(lines, work_date: date)
        total = parsed.sum(&:minutes)

        fingerprint = WorkLines.fingerprint(
          version: 1, kind: "day_log", company_id: company.id, employee_id: employee.id, work_date: date.iso8601,
          lines: WorkLines.fingerprint_lines(parsed)
        )

        clock.with_worker_write_locks(create_subject: true) do |locked_company, _activation, fresh_employee, _link, fresh_user, subject|
          # A retry of a lost response replays whatever the date window or the
          # rules have become since, so nothing below runs before this.
          if (replayed = replay(locked_company, fresh_user, key, fingerprint))
            next replayed
          end
          require_enabled!(locked_company)
          require_day_log_window!(date)
          Timekeeping::PeriodLocks.assert_unlocked!(company_id: locked_company.id, from: date, to: date, error_class: ConflictError)
          refuse_fenced_dates!(locked_company, [ date ])
          raise ValidationError.new("invalid_minutes", "A day log can hold up to 24 hours.") if total > MAX_MINUTES
          require_review_group!(locked_company, subject, date)

          setting = WorkLines.settings_for(locked_company, lock: "FOR SHARE")
          resolved = WorkLines.resolve_lines!(company: locked_company, lines: parsed, work_date: date, setting: setting)
          now = Time.current.floor(6)
          log = TimekeepingWorkLog.create!(
            company: locked_company, clock_subject: subject, employee: fresh_employee, kind: "day_log", work_date: date,
            created_by_user: fresh_user, current_revision_number: 1, total_minutes: total, review_status: "pending", version: 1,
            created_at: now, updated_at: now
          )
          revision = WorkLines.append_revision!(
            company: locked_company, work_log: log, number: 1, author: fresh_user, author_kind: "worker", reason: nil,
            resolved: resolved, work_date: date, action_key: key, fingerprint: fingerprint, now: now
          )
          WorkLines.audit!(user: fresh_user, company: locked_company, action: "timekeeping_day_log_submitted", work_log: log,
            event_category: "employee_portal", metadata: { total_minutes: total, line_count: resolved.size, revision_id: revision.id })
          Result.new(payload: log_payload(locked_company, log), status_code: :created, replayed: false)
        end
      end

      def split_shift!(action_key:, shift_id:, lines:)
        key = WorkLines.normalize_action_key!(action_key)
        id = Integer(shift_id.to_s, 10, exception: false)
        raise NotFoundError.new("shift_not_found", "That session wasn't found.") unless id&.positive? && id <= 2**63 - 1

        clock.with_worker_write_locks(create_subject: false) do |locked_company, _activation, _fresh_employee, _link, fresh_user, subject|
          raise NotFoundError.new("shift_not_found", "That session wasn't found.") unless subject

          shift = TimekeepingShift.where(company_id: locked_company.id, clock_subject_id: subject.id).lock("FOR UPDATE").find_by(id: id)
          raise NotFoundError.new("shift_not_found", "That session wasn't found.") unless shift

          session = WorkLines.effective_session(shift)
          parsed = WorkLines.parse_lines!(lines, work_date: session[:work_date])
          fingerprint = WorkLines.fingerprint(
            version: 1, kind: "shift_split", company_id: locked_company.id, shift_id: shift.id, lines: WorkLines.fingerprint_lines(parsed)
          )
          if (replayed = replay(locked_company, fresh_user, key, fingerprint))
            next replayed
          end
          require_enabled!(locked_company)
          require_splittable!(locked_company, shift, session)
          lock_from, lock_to = WorkLines.session_lock_range(shift, session)
          Timekeeping::PeriodLocks.assert_unlocked!(company_id: locked_company.id, from: lock_from, to: lock_to, error_class: ConflictError)
          refuse_fenced_dates!(locked_company, [ lock_from, lock_to ])
          # A split of time a saved hours export already shows is a reviewer's
          # correction to make (with a reason), never a silent worker change.
          HoursReport::ExportGuard.refuse_worker_change!(
            company: locked_company, work_dates: [ session[:work_date] ], person_key: "employee:#{subject.employee_id}",
            group_id: ShiftReview.resolve_shift_review_group_id(shift: shift, lock: "FOR SHARE")
          )

          total = parsed.sum(&:minutes)
          unless total == session[:minutes]
            raise ValidationError.new(
              "split_total_mismatch",
              "Your lines add up to #{duration_text(total)}, but this session was #{duration_text(session[:minutes])}.",
              details: { "expected_minutes" => session[:minutes], "submitted_minutes" => total }
            )
          end

          setting = WorkLines.settings_for(locked_company, lock: "FOR SHARE")
          resolved = WorkLines.resolve_lines!(company: locked_company, lines: parsed, work_date: session[:work_date], setting: setting)
          now = Time.current.floor(6)
          log = TimekeepingWorkLog.create!(
            company: locked_company, clock_subject: subject, employee_id: subject.employee_id, kind: "shift_split", shift: shift,
            work_date: session[:work_date], created_by_user: fresh_user, current_revision_number: 1, total_minutes: total,
            review_status: "not_required", version: 1, created_at: now, updated_at: now
          )
          revision = WorkLines.append_revision!(
            company: locked_company, work_log: log, number: 1, author: fresh_user, author_kind: "worker", reason: nil,
            resolved: resolved, work_date: session[:work_date], action_key: key, fingerprint: fingerprint, now: now
          )
          WorkLines.audit!(user: fresh_user, company: locked_company, action: "timekeeping_shift_split", work_log: log,
            event_category: "employee_portal",
            metadata: { shift_id: shift.id, total_minutes: total, line_count: resolved.size, revision_id: revision.id })
          Result.new(payload: log_payload(locked_company, log), status_code: :created, replayed: false)
        end
      end

      private

      attr_reader :link, :user, :company, :employee, :clock

      # The same action key with the same submission returns the work log it
      # saved; with anything else it is refused.
      def replay(locked_company, fresh_user, key, fingerprint)
        existing = TimekeepingWorkLogRevision.find_by(company_id: locked_company.id, author_user_id: fresh_user.id, action_key: key)
        return nil unless existing

        unless existing.author_kind == "worker" && ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
          raise ConflictError.new("work_log_key_reused", "This action key was already used for other work.")
        end

        log = TimekeepingWorkLog.find_by!(company_id: locked_company.id, id: existing.work_log_id)
        Result.new(payload: log_payload(locked_company, log), status_code: :ok, replayed: true)
      end

      # The dated period ownership fence (p3.16, #889) closes native time on
      # dates native timekeeping doesn't own right now.
      def refuse_fenced_dates!(locked_company, work_dates)
        block = Timekeeping::PeriodOwnershipFence.native_block(company: locked_company.id, work_dates: work_dates.compact.uniq)
        raise ConflictError.new(block.code, block.message, details: block.details) if block
      end

      def require_enabled!(locked_company)
        return if WorkLines.enabled?(locked_company)

        raise ConflictError.new("work_lines_unavailable", "Work lines aren't available for this company yet. Ask an administrator to refresh client choices.")
      end

      def require_splittable!(locked_company, shift, session)
        raise ConflictError.new("shift_not_completed", "Clock out before splitting this session.") unless shift.completed?
        unless session[:work_date] >= PayrollBusinessClock.today - MAX_PAST_DAYS
          raise ValidationError.new("session_too_old", "Only sessions from the last #{MAX_PAST_DAYS} days can be split here. Ask your manager to correct older ones.")
        end
        raise ValidationError.new("session_too_short", "This session is under a minute, so there's nothing to split.") if session[:minutes] < 1
        return unless TimekeepingWorkLog.where(company_id: locked_company.id, shift_id: shift.id).exists?

        raise ConflictError.new("shift_already_split", "This session was already split. Ask your manager if a line needs to change.")
      end

      # The date as sent, so a retry can replay before the window is checked.
      def parse_day_log_date!(raw)
        return Date.iso8601(raw) if raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        raise ValidationError.new("invalid_work_date", window_message)
      rescue Date::Error
        raise ValidationError.new("invalid_work_date", window_message)
      end

      def require_day_log_window!(date)
        today = PayrollBusinessClock.today
        return if date <= today && date >= today - MAX_PAST_DAYS

        raise ValidationError.new("invalid_work_date", window_message)
      end

      def window_message
        "Choose a work date from the last #{MAX_PAST_DAYS} days, up to today."
      end

      # Reviewers are found through the worker's review group, so a day log
      # for someone with no group (then or now) could never be reviewed.
      def require_review_group!(locked_company, subject, date)
        return if WorkLines.review_group_for_day(company_id: locked_company.id, subject_id: subject.id, work_date: date, lock: "FOR SHARE")

        raise ValidationError.new("review_group_required",
          "You aren't in a review group yet, so a manager can't review a day log from you. Ask your manager to assign you.")
      end

      def log_payload(locked_company, log)
        setting = WorkLines.settings_for(locked_company)
        revision = WorkLines.current_lines_by_log([ log ])[log.id]
        { "work_log" => WorkLines.serialize_log(log, revision, setting: setting, categories_with_tasks: WorkLines.categories_with_active_tasks(locked_company)) }
      end

      # The worker's clients and comments from the last 90 days, most recent
      # first. Only clients still active in the list the company reads now
      # are offered.
      def suggestions_payload(today)
        since = today - SUGGESTION_DAYS
        line_scope = TimekeepingWorkLine.joins(:work_log, :revision)
          .where(company_id: company.id, work_date: since..today, timekeeping_work_logs: { employee_id: employee.id },
            timekeeping_work_log_revisions: { author_kind: "worker" })
        recent = line_scope.where.not(client_choice_id: nil).group(:client_choice_id)
          .pluck(:client_choice_id, Arel.sql("MAX(timekeeping_work_lines.created_at)"))
        recent += TimekeepingWorkAttribution.where(company_id: company.id, employee_id: employee.id, work_date: since..today)
          .group(:client_choice_id).pluck(:client_choice_id, Arel.sql("MAX(recorded_at)"))
        ordered_ids = recent.group_by(&:first).transform_values { |rows| rows.map(&:last).max }
          .sort_by { |id, at| [ -at.to_f, id ] }.map(&:first)
        active = TimekeepingPracticeChoice.active.where(company_id: company.id, kind: "client", id: ordered_ids,
          source_instance: Timekeeping::PracticeChoices.source_for(company)).index_by(&:id)
        descriptions = line_scope.where.not(description: nil).group(:description)
          .order(Arel.sql("MAX(timekeeping_work_lines.created_at) DESC")).limit(RECENT_DESCRIPTION_LIMIT).pluck(:description)
        {
          "recent_clients" => ordered_ids.filter_map { |id| active[id] }.first(RECENT_CLIENT_LIMIT)
            .map { |row| { "id" => row.id.to_s, "name" => row.name, "internal" => row.internal_client? } },
          "recent_descriptions" => descriptions
        }
      end

      def sessions_payload(subject, today, setting, with_tasks, now)
        shifts = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id, status: "completed")
          .where(clock_in_work_date: (today - MAX_PAST_DAYS - 1)..today)
          .order(clocked_in_at: :desc, id: :desc).limit(SESSION_LIMIT)
          .preload(:corrections, work_attribution: %i[client_choice category_choice task_choice]).to_a
        logs = TimekeepingWorkLog.where(company_id: company.id, shift_id: shifts.map(&:id)).to_a.index_by(&:shift_id)
        revisions = WorkLines.current_lines_by_log(logs.values)
        shifts.map do |shift|
          session = WorkLines.effective_session(shift, now: now)
          log = logs[shift.id]
          {
            "shift_id" => shift.id.to_s,
            "work_date" => session[:work_date].iso8601,
            "clocked_in_at" => session[:clocked_in_at].in_time_zone(session[:timezone]).iso8601,
            "clocked_out_at" => session[:clocked_out_at]&.in_time_zone(session[:timezone])&.iso8601,
            "worked_minutes" => session[:minutes],
            "splittable" => log.nil? && session[:minutes] >= 1 && session[:work_date] >= today - MAX_PAST_DAYS,
            "practice_choice" => Timekeeping::PracticeChoices.serialize_attribution(shift.work_attribution),
            "work_log" => log && WorkLines.serialize_log(log, revisions[log.id], setting: setting, categories_with_tasks: with_tasks)
          }
        end
      end

      def day_logs_payload(today, setting, with_tasks)
        logs = TimekeepingWorkLog.where(company_id: company.id, employee_id: employee.id, kind: "day_log",
          work_date: (today - MAX_PAST_DAYS)..today).order(work_date: :desc, id: :desc).limit(DAY_LOG_LIMIT).to_a
        revisions = WorkLines.current_lines_by_log(logs)
        logs.map { |log| WorkLines.serialize_log(log, revisions[log.id], setting: setting, categories_with_tasks: with_tasks) }
      end

      def duration_text(minutes)
        hours, rest = minutes.divmod(60)
        return "#{rest} min" if hours.zero?

        rest.zero? ? "#{hours} h" : "#{hours} h #{rest} min"
      end
    end
  end
end
