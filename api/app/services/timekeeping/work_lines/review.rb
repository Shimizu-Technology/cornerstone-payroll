# frozen_string_literal: true

module Timekeeping
  module WorkLines
    # The reviewer's side of work lines: the required-details settings,
    # Unassigned (completed time on or after the required date that misses a
    # client, category or required task), the authorized correction that
    # fills those details in, and review of Log my day submissions.
    #
    # Access follows shift review: a company-level timekeeping reviewer
    # (ShiftReview.can_review_company?) who is assigned to the worker's review
    # group, and never for their own time. A correction keeps the worked time:
    # a session's lines must still add up to its worked minutes and a day
    # log's to its submitted total. It appends a revision with a reason.
    class Review
      Result = Data.define(:payload, :status_code, :replayed)

      CONTROLLER_PATH = "api/v1/admin/timekeeping_work_details"
      DEFAULT_WINDOW_DAYS = 62
      MAX_WINDOW_DAYS = 366
      SHIFT_SCAN_LIMIT = 1000
      ITEM_LIMIT = 200

      def workspace_payload(company:, actor:, filters: {})
        require_module_on!(company)
        ensure_reviewer!(company, actor, "GET", "index")
        setting = WorkLines.settings_for(company)
        today = PayrollBusinessClock.today
        from, to = parse_window!(filters, today)
        enabled = WorkLines.enabled?(company)
        group_ids = ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
        payload = {
          "enabled" => enabled,
          "rules" => WorkLines.serialize_settings(setting),
          "window" => { "from" => from.iso8601, "to" => to.iso8601 },
          "reviewer_scope" => group_ids.any?,
          "choices" => nil,
          "unassigned" => [],
          "pending_day_logs" => []
        }
        return payload unless enabled && group_ids.any?

        with_tasks = WorkLines.categories_with_active_tasks(company)
        payload.merge(
          "choices" => choices_payload(company, with_tasks),
          "unassigned" => unassigned_items(company, setting, with_tasks, group_ids, from, to),
          "pending_day_logs" => pending_day_logs(company, setting, with_tasks, group_ids, from, to)
        )
      end

      def update_settings!(company:, actor:, required_from:, task_required:, expected_version:)
        date = parse_required_from!(required_from)
        flag = parse_boolean!(task_required)
        expected = WorkLines.parse_expected_version!(expected_version)

        TimekeepingWorkDetailSetting.transaction do
          locked_company = lock_company!(company)
          fresh_actor = lock_actor!(locked_company, actor)
          ensure_reviewer!(locked_company, fresh_actor, "PUT", "update_settings")
          require_enabled!(locked_company)

          row = TimekeepingWorkDetailSetting.lock("FOR UPDATE").find_by(company_id: locked_company.id)
          current_version = row&.version || 0
          raise settings_changed unless current_version == expected

          before = row ? WorkLines.serialize_settings(row) : nil
          if row
            row.update!(required_from: date, task_required: flag, version: row.version + 1, updated_by_user: fresh_actor)
          else
            row = TimekeepingWorkDetailSetting.create!(company: locked_company, required_from: date, task_required: flag, version: 1,
              updated_by_user: fresh_actor)
          end
          after = WorkLines.serialize_settings(row)
          AuditLog.record!(
            user: fresh_actor, organization_id: locked_company.organization_id, company_id: locked_company.id,
            action: "timekeeping_work_detail_settings_updated", record_type: "TimekeepingWorkDetailSetting", record_id: row.id,
            event_category: "configuration", metadata: { before: before, after: after }
          )
          { "rules" => after }
        end
      rescue ActiveRecord::RecordNotUnique => error
        raise unless error.message.include?("idx_tk_work_detail_settings_company")

        raise settings_changed
      end

      def correct_shift!(company:, actor:, shift_id:, lines:, reason:, action_key:, expected_version:)
        key = WorkLines.normalize_action_key!(action_key)
        text = WorkLines.normalize_reason!(reason)
        expected = WorkLines.parse_expected_version!(expected_version)

        ShiftReview.new.with_shift_review_locks(company: company, actor: actor, shift_id: shift_id, request_method: "POST",
          action_name: "create_correction") do |context|
          locked_company = context.fetch(:company)
          fresh_actor = context.fetch(:actor)
          shift = context.fetch(:shift)
          now = context.fetch(:now)
          session = WorkLines.effective_session(shift, now: now)
          parsed = WorkLines.parse_lines!(lines, work_date: session[:work_date])
          fingerprint = WorkLines.fingerprint(
            version: 1, kind: "shift_correction", company_id: locked_company.id, shift_id: shift.id, expected_version: expected,
            reason: text, lines: WorkLines.fingerprint_lines(parsed)
          )
          if (replayed = replay(locked_company, fresh_actor, key, fingerprint))
            next replayed
          end
          require_enabled!(locked_company)
          raise ConflictError.new("shift_not_completed", "This session is still open.") unless shift.completed?
          raise ValidationError.new("session_too_short", "This session is under a minute, so there's nothing to allocate.") if session[:minutes] < 1

          log = TimekeepingWorkLog.lock("FOR UPDATE").find_by(company_id: locked_company.id, shift_id: shift.id)
          require_version!(log, expected)
          total = parsed.sum(&:minutes)
          unless total == session[:minutes]
            raise ValidationError.new(
              "split_total_mismatch", "The lines must add up to the session's #{session[:minutes]} worked minutes.",
              details: { "expected_minutes" => session[:minutes], "submitted_minutes" => total }
            )
          end

          setting = WorkLines.settings_for(locked_company, lock: "FOR SHARE")
          resolved = WorkLines.resolve_lines!(company: locked_company, lines: parsed, work_date: session[:work_date], setting: setting)
          # A session closed without a split gets its first lines here.
          log ||= TimekeepingWorkLog.new(
            company: locked_company, clock_subject: context.fetch(:subject), employee_id: context.fetch(:subject).employee_id,
            kind: "shift_split", shift: shift, work_date: session[:work_date], created_by_user: fresh_actor, current_revision_number: 1,
            total_minutes: total, review_status: "not_required", version: 1, created_at: now, updated_at: now
          )
          apply_correction!(locked_company, fresh_actor, log, resolved, session[:work_date], key, fingerprint, text, now,
            metadata: { shift_id: shift.id, entry_source: shift.entry_source })
        end
      end

      def correct_day_log!(company:, actor:, work_log_id:, lines:, reason:, action_key:, expected_version:)
        key = WorkLines.normalize_action_key!(action_key)
        text = WorkLines.normalize_reason!(reason)
        expected = WorkLines.parse_expected_version!(expected_version)

        with_day_log_locks(company: company, actor: actor, work_log_id: work_log_id, action_name: "correct_day_log") do |locked_company, fresh_actor, log, now|
          parsed = WorkLines.parse_lines!(lines, work_date: log.work_date)
          fingerprint = WorkLines.fingerprint(
            version: 1, kind: "day_log_correction", company_id: locked_company.id, work_log_id: log.id, expected_version: expected,
            reason: text, lines: WorkLines.fingerprint_lines(parsed)
          )
          if (replayed = replay(locked_company, fresh_actor, key, fingerprint))
            next replayed
          end
          require_enabled!(locked_company)
          require_version!(log, expected)
          total = parsed.sum(&:minutes)
          unless total == log.total_minutes
            raise ValidationError.new(
              "day_log_total_changed", "The lines must still add up to the #{log.total_minutes} minutes the worker logged.",
              details: { "expected_minutes" => log.total_minutes, "submitted_minutes" => total }
            )
          end

          setting = WorkLines.settings_for(locked_company, lock: "FOR SHARE")
          resolved = WorkLines.resolve_lines!(company: locked_company, lines: parsed, work_date: log.work_date, setting: setting)
          apply_correction!(locked_company, fresh_actor, log, resolved, log.work_date, key, fingerprint, text, now, metadata: {})
        end
      end

      def approve_day_log!(company:, actor:, work_log_id:, expected_version:)
        expected = WorkLines.parse_expected_version!(expected_version)

        with_day_log_locks(company: company, actor: actor, work_log_id: work_log_id, action_name: "approve_day_log") do |locked_company, fresh_actor, log, now|
          raise ConflictError.new("already_approved", "This day log was already approved.") if log.review_status == "approved"

          require_version!(log, expected)
          setting = WorkLines.settings_for(locked_company, lock: "FOR SHARE")
          revision = WorkLines.current_lines_by_log([ log ])[log.id]
          with_tasks = WorkLines.categories_with_active_tasks(locked_company)
          if revision.lines.any? { |line| WorkLines.missing_for_line(line, setting: setting, categories_with_tasks: with_tasks).any? }
            raise ConflictError.new("work_details_missing", "Fill in the missing client, category or task before approving.")
          end

          log.update!(review_status: "approved", reviewed_by_user: fresh_actor, reviewed_at: now, version: log.version + 1, updated_at: now)
          WorkLines.audit!(user: fresh_actor, company: locked_company, action: "timekeeping_day_log_approved", work_log: log,
            event_category: "timekeeping", metadata: { revision_number: log.current_revision_number, total_minutes: log.total_minutes })
          Result.new(payload: item_payload(locked_company, log, setting), status_code: :ok, replayed: false)
        end
      end

      private

      def apply_correction!(locked_company, fresh_actor, log, resolved, work_date, key, fingerprint, reason, now, metadata:)
        previous = log.persisted? ? WorkLines.current_lines_by_log([ log ])[log.id] : nil
        number = previous ? log.current_revision_number + 1 : 1
        log.save! unless log.persisted?
        revision = WorkLines.append_revision!(
          company: locked_company, work_log: log, number: number, author: fresh_actor, author_kind: "reviewer", reason: reason,
          resolved: resolved, work_date: work_date, action_key: key, fingerprint: fingerprint, now: now
        )
        if previous
          log.update!(current_revision_number: number, total_minutes: revision.total_minutes, version: log.version + 1, updated_at: now)
        end
        WorkLines.audit!(
          user: fresh_actor, company: locked_company, action: "timekeeping_work_lines_corrected", work_log: log, event_category: "timekeeping",
          metadata: metadata.merge(
            reason: reason, revision_id: revision.id, revision_number: number, previous_revision_id: previous&.id,
            previous_lines: previous ? previous.lines.map { |line| line_summary(line) } : nil,
            lines: revision.lines.map { |line| line_summary(line) }
          )
        )
        setting = WorkLines.settings_for(locked_company)
        Result.new(payload: item_payload(locked_company, log, setting), status_code: :created, replayed: false)
      end

      def line_summary(line)
        {
          minutes: line.minutes, client_source_id: line.client_source_id, category_source_id: line.category_source_id,
          task_source_id: line.task_source_id, period_type: line.period_type, period_start: line.period_start&.iso8601
        }
      end

      def replay(locked_company, fresh_actor, key, fingerprint)
        existing = TimekeepingWorkLogRevision.find_by(company_id: locked_company.id, author_user_id: fresh_actor.id, action_key: key)
        return nil unless existing

        unless existing.author_kind == "reviewer" && ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
          raise ConflictError.new("work_log_key_reused", "This action key was already used for other work.")
        end

        log = TimekeepingWorkLog.find_by!(company_id: locked_company.id, id: existing.work_log_id)
        Result.new(payload: item_payload(locked_company, log, WorkLines.settings_for(locked_company)), status_code: :ok, replayed: true)
      end

      def item_payload(company, log, setting)
        revision = WorkLines.current_lines_by_log([ log ])[log.id]
        { "work_log" => WorkLines.serialize_log(log, revision, setting: setting, categories_with_tasks: WorkLines.categories_with_active_tasks(company)) }
      end

      def require_version!(log, expected)
        return if (log&.version || 0) == expected

        raise ConflictError.new("work_log_changed", "Someone changed this work after you opened it. Refresh to see the latest lines; nothing was saved.")
      end

      def require_enabled!(locked_company)
        return if WorkLines.enabled?(locked_company)

        raise ConflictError.new("work_lines_unavailable", "Work lines aren't available for this company yet. Refresh client choices first.")
      end

      def require_module_on!(company)
        raise ModuleSwitch::Off, SWITCH_KEY unless company && ModuleSwitch.on?(company, SWITCH_KEY)
      end

      def ensure_reviewer!(company, actor, request_method, action_name)
        return if ShiftReview.can_review_company?(user: actor, company: company, request_method: request_method, action_name: action_name,
          controller_path: CONTROLLER_PATH)

        raise ForbiddenError
      end

      def settings_changed
        ConflictError.new("settings_changed", "These settings changed after you opened them. Refresh and try again; nothing was saved.")
      end

      # Organization and Company FOR SHARE, the leading locks every
      # timekeeping write takes (shared with time-only entry).
      def lock_company!(company)
        Timekeeping::TimeOnly.lock_company!(company)
      rescue Timekeeping::TimeOnly::AuthorizationError
        raise ForbiddenError
      end

      def lock_actor!(locked_company, actor)
        fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
        raise ForbiddenError unless fresh_actor

        locked_company.company_assignments.where(user_id: fresh_actor.id).lock("FOR SHARE").load
        fresh_actor.association(:organization).target = locked_company.organization if fresh_actor.organization_id == locked_company.organization_id
        fresh_actor.association(:company).target = locked_company if fresh_actor.company_id == locked_company.id
        fresh_actor
      end

      # Organization -> Company -> Phone clock switch -> Employee -> actor
      # User -> reviewer assignments -> clock subject FOR UPDATE -> work log
      # FOR UPDATE, the order shift review and the worker's own writes take.
      def with_day_log_locks(company:, actor:, work_log_id:, action_name:)
        id = Integer(work_log_id.to_s, 10, exception: false)
        raise NotFoundError unless id&.positive? && id <= 2**63 - 1

        TimekeepingWorkLog.transaction do
          ActiveRecord::Base.uncached do
            CompanyFeatures.without_cache do
              locked_company = lock_company!(company)
              ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
                employee_id, subject_id = TimekeepingWorkLog.where(company_id: locked_company.id, id: id, kind: "day_log")
                  .pick(:employee_id, :clock_subject_id)
                raise NotFoundError unless subject_id

                Employee.lock("FOR SHARE").find_by(id: employee_id, company_id: locked_company.id)
                fresh_actor = lock_actor!(locked_company, actor)
                ensure_reviewer!(locked_company, fresh_actor, "POST", action_name)
                group_ids = ShiftReview.assigned_review_group_ids_for(company: locked_company, actor: fresh_actor, lock: "FOR SHARE")
                raise ForbiddenError.new("reviewer_scope_required", "You are not assigned to any timekeeping review group for this company.") if group_ids.empty?

                subject = TimekeepingClockSubject.lock("FOR UPDATE").find_by!(id: subject_id, company_id: locked_company.id)
                if EmployeeAccountLink.where(company_id: locked_company.id, employee_id: subject.employee_id, user_id: fresh_actor.id).exists?
                  raise ForbiddenError.new("self_review_forbidden", "A worker cannot review or correct their own time.")
                end

                log = TimekeepingWorkLog.lock("FOR UPDATE").find_by!(id: id, company_id: locked_company.id)
                unless group_ids.include?(group_for_day(locked_company, subject.id, log.work_date, lock: "FOR SHARE"))
                  raise ForbiddenError.new("review_group_unauthorized", "You are not assigned to the review group for this worker.")
                end

                yield locked_company, fresh_actor, log, Time.current.floor(6)
              end
            end
          end
        end
      end

      # The review group of the worker's assignment in effect at the end of
      # the work date, as a shift uses the one in effect when it began.
      def group_for_day(company, subject_id, work_date, lock: nil, assignments: nil)
        at = end_of_work_date(work_date)
        rows = assignments || begin
          scope = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject_id)
          scope = scope.order(:id).lock(lock) if lock
          scope.to_a
        end
        rows.select { |row| row.assigned_at <= at && (row.superseded_at.nil? || row.superseded_at > at) }
          .max_by { |row| [ row.version, row.assigned_at, row.id ] }&.review_group_id
      end

      def end_of_work_date(work_date)
        Time.find_zone!(PayrollBusinessClock::TIME_ZONE).local(work_date.year, work_date.month, work_date.day).end_of_day
      end

      def unassigned_items(company, setting, with_tasks, group_ids, from, to)
        return [] unless setting.required_from

        start = [ from, setting.required_from ].max
        return [] if start > to

        items = shift_items(company, setting, with_tasks, group_ids, start, to) +
          day_log_items(company, setting, with_tasks, group_ids, start, to)
        items.sort_by { |item| [ item["work_date"], item["key"] ] }.reverse.first(ITEM_LIMIT)
      end

      # Completed sessions on or after the required date with a line that
      # misses a detail. A session that was never split counts as one line
      # under its clock-in choice (or none), whatever closed it.
      def shift_items(company, setting, with_tasks, group_ids, start, to)
        shifts = TimekeepingShift.where(company_id: company.id, status: "completed", clock_in_work_date: (start - 1)..(to + 1))
          .order(clock_in_work_date: :desc, id: :desc).limit(SHIFT_SCAN_LIMIT)
          .preload(:corrections, :work_choice_record, clock_subject: :employee,
            work_attribution: %i[client_choice category_choice task_choice]).to_a
        return [] if shifts.empty?

        assignments = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: shifts.map(&:clock_subject_id).uniq)
          .to_a.group_by(&:clock_subject_id)
        logs = TimekeepingWorkLog.where(company_id: company.id, shift_id: shifts.map(&:id)).to_a.index_by(&:shift_id)
        revisions = WorkLines.current_lines_by_log(logs.values)
        shifts.filter_map do |shift|
          employee = shift.clock_subject&.employee
          next unless employee

          session = WorkLines.effective_session(shift)
          next unless session[:work_date].between?(start, to) && session[:minutes] >= 1
          next unless ShiftReview.shift_accessible_to_reviewer?(shift: shift, assigned_group_ids: group_ids,
            historical_assignments_by_subject: assignments)

          log = logs[shift.id]
          lines = if log
            revisions[log.id].lines.map { |line| WorkLines.serialize_line(line, setting: setting, categories_with_tasks: with_tasks) }
          else
            [ implicit_line(shift.work_attribution, session, setting, with_tasks) ]
          end
          issues = []
          issues << "missing_details" if lines.any? { |line| line["missing"].any? }
          issues << "split_total_changed" if log && log.total_minutes != session[:minutes]
          next if issues.empty?

          {
            "key" => "shift:#{shift.id}", "kind" => "shift", "shift_id" => shift.id.to_s, "work_log_id" => log&.id&.to_s,
            "work_date" => session[:work_date].iso8601, "employee" => employee_summary(employee), "entry_source" => shift.entry_source,
            "worked_minutes" => session[:minutes], "total_minutes" => session[:minutes], "version" => log&.version || 0,
            "review_status" => log&.review_status, "issues" => issues, "lines" => lines
          }
        end
      end

      def implicit_line(attribution, session, setting, with_tasks)
        missing = WorkLines.missing_details(
          client_id: attribution&.client_choice_id, category_id: attribution&.category_choice_id,
          category_source_id: attribution&.category_source_id, task_id: attribution&.task_choice_id,
          work_date: session[:work_date], setting: setting, categories_with_tasks: with_tasks
        )
        {
          "position" => 1, "minutes" => session[:minutes], "implicit" => true,
          "client" => attribution && { "id" => attribution.client_choice_id.to_s, "name" => attribution.client_name_snapshot,
                                       "status" => attribution.client_choice&.status, "internal" => attribution.internal_client },
          "category" => attribution&.category_choice_id && { "id" => attribution.category_choice_id.to_s, "name" => attribution.category_name_snapshot,
                                                             "status" => attribution.category_choice&.status },
          "task" => attribution&.task_choice_id && { "id" => attribution.task_choice_id.to_s, "name" => attribution.task_name_snapshot,
                                                     "status" => attribution.task_choice&.status },
          "period_type" => nil, "period_start" => nil, "description" => nil, "missing" => missing
        }
      end

      def day_log_items(company, setting, with_tasks, group_ids, start, to, pending_only: false)
        scope = TimekeepingWorkLog.where(company_id: company.id, kind: "day_log", work_date: start..to)
        scope = scope.where(review_status: "pending") if pending_only
        logs = scope.order(work_date: :desc, id: :desc).limit(SHIFT_SCAN_LIMIT).preload(:employee).to_a
        return [] if logs.empty?

        assignments = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: logs.map(&:clock_subject_id).uniq)
          .to_a.group_by(&:clock_subject_id)
        revisions = WorkLines.current_lines_by_log(logs)
        logs.filter_map do |log|
          group = group_for_day(company, log.clock_subject_id, log.work_date, assignments: assignments[log.clock_subject_id] || [])
          next unless group && group_ids.include?(group)

          lines = revisions[log.id].lines.map { |line| WorkLines.serialize_line(line, setting: setting, categories_with_tasks: with_tasks) }
          missing = lines.any? { |line| line["missing"].any? }
          next if !pending_only && !missing

          {
            "key" => "day_log:#{log.id}", "kind" => "day_log", "shift_id" => nil, "work_log_id" => log.id.to_s,
            "work_date" => log.work_date.iso8601, "employee" => employee_summary(log.employee), "entry_source" => "day_log",
            "worked_minutes" => nil, "total_minutes" => log.total_minutes, "version" => log.version, "review_status" => log.review_status,
            "issues" => missing ? [ "missing_details" ] : [], "submitted_at" => log.created_at.iso8601, "lines" => lines
          }
        end
      end

      def pending_day_logs(company, setting, with_tasks, group_ids, from, to)
        day_log_items(company, setting, with_tasks, group_ids, from, to, pending_only: true).first(ITEM_LIMIT)
      end

      def employee_summary(employee)
        { "id" => employee.id.to_s, "name" => [ employee.first_name, employee.last_name ].compact_blank.join(" ") }
      end

      def choices_payload(company, with_tasks)
        choices = Timekeeping::PracticeChoices.staff_payload(company: company)
        return nil unless choices

        source_by_id = TimekeepingPracticeChoice.where(company_id: company.id, kind: "category")
          .where(id: choices["categories"].map { |row| row["id"].to_i }).pluck(:id, :source_id).to_h
        choices.merge("categories" => choices["categories"].map { |row| row.merge("has_active_tasks" => with_tasks.include?(source_by_id[row["id"].to_i])) })
      end

      def parse_window!(filters, today)
        from = parse_optional_date!(filters[:from], "from") || today - DEFAULT_WINDOW_DAYS
        to = parse_optional_date!(filters[:to], "to") || today
        if from > to || (to - from) > MAX_WINDOW_DAYS
          raise ValidationError.new("invalid_window", "Choose a date range of up to #{MAX_WINDOW_DAYS} days, oldest first.")
        end

        [ from, to ]
      end

      def parse_optional_date!(raw, label)
        return nil if raw.blank?
        raise ValidationError.new("invalid_window", "Enter #{label} as YYYY-MM-DD.") unless raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        Date.iso8601(raw)
      rescue Date::Error
        raise ValidationError.new("invalid_window", "Enter #{label} as YYYY-MM-DD.")
      end

      def parse_required_from!(raw)
        return nil if raw.nil? || raw == ""

        invalid = ValidationError.new("invalid_required_from", "Choose a valid date, or leave it blank to turn the rule off.")
        raise invalid unless raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        date = Date.iso8601(raw)
        raise invalid unless date.year.between?(2000, PayrollBusinessClock.today.year + 1)

        date
      rescue Date::Error
        raise invalid
      end

      def parse_boolean!(raw)
        return raw if [ true, false ].include?(raw)

        raise ValidationError.new("invalid_task_required", "Choose whether a task is required.")
      end
    end
  end
end
