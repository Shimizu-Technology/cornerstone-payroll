# frozen_string_literal: true

require "digest"

module Timekeeping
  # Work lines for Cornerstone practice time (p2.03).
  #
  # A worker splits a completed clock session across clients, categories and
  # tasks (Worker#split_shift!) or logs a day as duration-only lines
  # (Worker#submit_day_log!). Each line can carry a month, quarter or year
  # service period. Lines allocate time for costing: pay still comes from the
  # clock, so a split never changes a shift's worked time.
  #
  # The company's required-details rule (TimekeepingWorkDetailSetting): lines
  # dated on or after required_from need a client and a category, and a task
  # when task_required is on and the category has active tasks. Workers can't
  # submit lines that miss it. Anything that still does (a session closed
  # without a split by any path, or a setting changed later) is listed in
  # Unassigned (Review) for an authorized correction, which keeps the worked
  # time and appends a revision.
  #
  # Choices come from Timekeeping::PracticeChoices, so only the organization's
  # practice company, once its catalog has refreshed, has work lines.
  module WorkLines
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    ACTION_KEY_PATTERN = Timekeeping::PhoneClock::ACTION_KEY_PATTERN
    PERIOD_TYPES = TimekeepingWorkLine::PERIOD_TYPES
    MAX_LINES = 30
    MAX_MINUTES = 1440
    MAX_TEXT = 500
    MAX_PAST_DAYS = 31
    SUGGESTION_DAYS = 90
    RECENT_CLIENT_LIMIT = 8
    RECENT_DESCRIPTION_LIMIT = 10
    PERIOD_YEARS_BACK = 5
    PERIOD_YEARS_AHEAD = 1

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status:, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    class NotFoundError < Error
      def initialize(code = "work_log_not_found", message = "That work wasn't found.")
        super(code, message, status: :not_found)
      end
    end

    class ForbiddenError < Error
      def initialize(code = "review_unauthorized", message = "You are not authorized to correct work details for this company.")
        super(code, message, status: :forbidden)
      end
    end

    ParsedLine = Data.define(:position, :minutes, :client_id, :category_id, :task_id, :period_type, :period_start, :description)
    ResolvedLine = Data.define(:parsed, :selection)

    class << self
      # Work lines need the practice company's catalog.
      def enabled?(company)
        Timekeeping::PracticeChoices.practice_company?(company) &&
          TimekeepingPracticeChoiceSync.for(company)&.last_succeeded_at.present?
      end

      def settings_for(company, lock: nil)
        scope = TimekeepingWorkDetailSetting.where(company_id: company.id)
        scope = scope.lock(lock) if lock
        scope.first || TimekeepingWorkDetailSetting.new(company_id: company.id, required_from: nil, task_required: false, version: 0)
      end

      def serialize_settings(setting)
        {
          "required_from" => setting.required_from&.iso8601,
          "task_required" => setting.task_required == true,
          "version" => setting.version.to_i
        }
      end

      # Tax source ids of the categories that have an active task right now,
      # in the list the company reads (Timekeeping::PracticeChoices.source_for).
      def categories_with_active_tasks(company)
        TimekeepingPracticeChoice.active.where(company_id: company.id, source_instance: Timekeeping::PracticeChoices.source_for(company), kind: "task")
          .distinct.pluck(:parent_source_id).to_set
      end

      # What a line still needs under the rule: any of client, category, task.
      # Nothing before required_from. A task is needed only with
      # task_required on and a category that has active tasks.
      def missing_details(client_id:, category_id:, category_source_id:, task_id:, work_date:, setting:, categories_with_tasks:)
        return [] unless setting.applies_to?(work_date)

        missing = []
        missing << "client" if client_id.nil?
        missing << "category" if category_id.nil?
        if setting.task_required && category_id && task_id.nil? && categories_with_tasks.include?(category_source_id)
          missing << "task"
        end
        missing
      end

      def missing_for_line(line, setting:, categories_with_tasks:)
        missing_details(
          client_id: line.client_choice_id, category_id: line.category_choice_id, category_source_id: line.category_source_id,
          task_id: line.task_choice_id, work_date: line.work_date, setting: setting, categories_with_tasks: categories_with_tasks
        )
      end

      def normalize_action_key!(raw)
        value = raw.is_a?(String) ? raw.strip : ""
        return value if value.match?(ACTION_KEY_PATTERN)

        raise ValidationError.new("invalid_action_key", "Supply a valid action key (1 to 128 letters, numbers, dots, underscores, colons, or hyphens).")
      end

      def normalize_reason!(raw)
        value = raw.is_a?(String) ? raw.strip : ""
        return value if value.present? && value.length <= MAX_TEXT

        raise ValidationError.new("invalid_reason", "Enter a reason of up to #{MAX_TEXT} characters.")
      end

      def parse_expected_version!(raw, allow_nil: false)
        return nil if allow_nil && (raw.nil? || raw == "")

        value = raw.is_a?(Integer) ? raw : Integer(raw.to_s, 10, exception: false)
        return value if value && value >= 0 && value < 2**31

        raise ValidationError.new("invalid_version", "Refresh and try again.")
      end

      # Lines as the worker or reviewer sent them, checked for shape only.
      def parse_lines!(raw, work_date:)
        raw = raw.to_a if raw.is_a?(ActionController::Parameters)
        unless raw.is_a?(Array) && raw.any? && raw.length <= MAX_LINES
          raise ValidationError.new("invalid_lines", "Add between 1 and #{MAX_LINES} work lines.")
        end

        raw.each_with_index.map do |entry, index|
          entry = entry.to_unsafe_h if entry.respond_to?(:to_unsafe_h)
          unless entry.is_a?(Hash)
            raise ValidationError.new("invalid_lines", "Line #{index + 1} isn't a work line.", details: { "line" => index + 1 })
          end

          parse_line!(entry.stringify_keys, index + 1, work_date)
        end
      end

      # Checks every line's picks against the stored choices (Tax's current
      # list) and the required-details rule. Raises for the first line that
      # can't be saved; the error names it.
      #
      # A reviewer's correction passes the choices already on the work as
      # unchanged_choice_ids: those may stay even once Tax archived or merged
      # them, so fixing one line doesn't force rewriting another. Any choice
      # picked anew must still be current.
      def resolve_lines!(company:, lines:, work_date:, setting:, unchanged_choice_ids: [])
        resolved = lines.map do |line|
          selection = begin
            Timekeeping::PracticeChoices.validate_selection!(
              company: company, client_id: line.client_id, category_id: line.category_id, task_id: line.task_id,
              retired_ok_ids: unchanged_choice_ids
            )
          rescue Timekeeping::PracticeChoices::ConflictError => error
            raise ConflictError.new(error.code, "Line #{line.position}: #{error.message}", details: error.details.merge("line" => line.position))
          rescue Timekeeping::PracticeChoices::ValidationError => error
            raise ValidationError.new(error.code, "Line #{line.position}: #{error.message}", details: error.details.merge("line" => line.position))
          end
          ResolvedLine.new(parsed: line, selection: selection)
        end
        require_details!(company: company, resolved: resolved, work_date: work_date, setting: setting)
        resolved
      end

      def require_details!(company:, resolved:, work_date:, setting:)
        return unless setting.applies_to?(work_date)

        with_tasks = categories_with_active_tasks(company)
        problems = resolved.filter_map do |row|
          missing = missing_details(
            client_id: row.selection&.client&.id, category_id: row.selection&.category&.id,
            category_source_id: row.selection&.category&.source_id, task_id: row.selection&.task&.id,
            work_date: work_date, setting: setting, categories_with_tasks: with_tasks
          )
          { "line" => row.parsed.position, "missing" => missing } if missing.any?
        end
        return if problems.empty?

        first = problems.first
        raise ValidationError.new(
          "work_details_required",
          "Line #{first['line']} needs #{first['missing'].to_sentence(two_words_connector: ' and ', last_word_connector: ' and ')}. " \
          "From #{setting.required_from.strftime('%b %-d, %Y')}, every line needs a client and a category.",
          details: { "lines" => problems, "required_from" => setting.required_from.iso8601 }
        )
      end

      # The review group a day log is reviewed under: the worker's assignment
      # in effect at the end of the work date, as a shift uses the one in
      # effect when it began. Staff assigned later can still review recent
      # days, so with none then it falls back to the current assignment.
      # Nil when the worker has neither, which no day log may be submitted for.
      def review_group_for_day(company_id:, subject_id:, work_date:, lock: nil, assignments: nil)
        rows = assignments || begin
          scope = TimekeepingWorkerAssignment.where(company_id: company_id, clock_subject_id: subject_id)
          scope = scope.order(:id).lock(lock) if lock
          scope.to_a
        end
        at = end_of_work_date(work_date)
        ranked = ->(list) { list.max_by { |row| [ row.version, row.assigned_at, row.id ] }&.review_group_id }
        ranked.call(rows.select { |row| row.assigned_at <= at && (row.superseded_at.nil? || row.superseded_at > at) }) ||
          ranked.call(rows.select { |row| row.superseded_at.nil? })
      end

      def end_of_work_date(work_date)
        Time.find_zone!(PayrollBusinessClock::TIME_ZONE).local(work_date.year, work_date.month, work_date.day).end_of_day
      end

      # The practice choices, with whether each category has active tasks, so
      # the editor can apply the task rule the way the server does.
      def choices_payload(company, with_tasks)
        choices = Timekeeping::PracticeChoices.staff_payload(company: company)
        return nil unless choices

        source_by_id = TimekeepingPracticeChoice.where(company_id: company.id, kind: "category")
          .where(id: choices["categories"].map { |row| row["id"].to_i }).pluck(:id, :source_id).to_h
        choices.merge("categories" => choices["categories"].map { |row| row.merge("has_active_tasks" => with_tasks.include?(source_by_id[row["id"].to_i])) })
      end

      def fingerprint(payload)
        Digest::SHA256.hexdigest(JSON.generate(payload))
      end

      def fingerprint_lines(lines)
        lines.map do |line|
          [ line.minutes, line.client_id, line.category_id, line.task_id, line.period_type, line.period_start&.iso8601, line.description ]
        end
      end

      # Appends a revision with its lines and returns it. A choice from the
      # native Tax Practice records (p4.05) is its own native ID, recorded on
      # the line when it is inserted; the line is never updated afterwards.
      def append_revision!(company:, work_log:, number:, author:, author_kind:, reason:, resolved:, work_date:, action_key:, fingerprint:, now:)
        revision = TimekeepingWorkLogRevision.create!(
          company: company, work_log: work_log, revision_number: number, author_user: author, author_kind: author_kind,
          reason: reason, total_minutes: resolved.sum { |row| row.parsed.minutes }, action_key: action_key,
          request_fingerprint: fingerprint, created_at: now
        )
        resolved.each do |row|
          line = row.parsed
          selection = row.selection
          TimekeepingWorkLine.create!(
            company: company, work_log: work_log, revision: revision, position: line.position, minutes: line.minutes, work_date: work_date,
            client_choice: selection&.client, category_choice: selection&.category, task_choice: selection&.task,
            client_name_snapshot: selection&.client&.name, category_name_snapshot: selection&.category&.name,
            task_name_snapshot: selection&.task&.name, client_source_id: selection&.client&.source_id,
            category_source_id: selection&.category&.source_id, task_source_id: selection&.task&.source_id,
            internal_client: selection&.client&.internal_client? || false, catalog_revision: selection&.catalog_revision,
            native_tax_client_id: native_id(selection&.client), native_category_id: native_id(selection&.category),
            native_task_id: native_id(selection&.task),
            period_type: line.period_type, period_start: line.period_start, description: line.description, created_at: now
          )
        end
        revision
      end

      # The worked minutes of a completed session after any manager
      # correction, and the work date it counts on.
      def effective_session(shift, now: Time.current)
        correction = if shift.association(:corrections).loaded?
          shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
        else
          shift.corrections.where(company_id: shift.company_id).latest_first.first
        end
        seconds = correction ? correction.corrected_worked_seconds : Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now)
        {
          minutes: (seconds.to_i / 60.0).round,
          work_date: correction ? correction.corrected_clock_in_work_date : shift.clock_in_work_date,
          clock_in_work_date: correction ? correction.corrected_clock_in_work_date : shift.clock_in_work_date,
          clock_out_work_date: correction ? correction.corrected_clock_out_work_date : shift.clock_out_work_date,
          clocked_in_at: correction ? correction.corrected_clocked_in_at : shift.clocked_in_at,
          clocked_out_at: correction ? correction.corrected_clocked_out_at : shift.clocked_out_at,
          timezone: correction ? correction.timezone : shift.timezone
        }
      end

      # The dated period ownership fence (p3.16, #889) closes native time on
      # dates native timekeeping doesn't own right now, for worker and
      # reviewer writes alike. A company without a fence is untouched.
      def refuse_fenced_dates!(company, work_dates)
        block = Timekeeping::PeriodOwnershipFence.native_block(company: company.id, work_dates: work_dates.compact.uniq)
        raise ConflictError.new(block.code, block.message, details: block.details) if block
      end

      # Every work date a session counts on: its raw dates and its effective
      # (corrected) dates, so an overnight session touching a locked day is caught.
      def session_lock_range(shift, session)
        Timekeeping::PeriodLocks.shift_dates(
          shift, { clock_in_work_date: session[:clock_in_work_date], clock_out_work_date: session[:clock_out_work_date] }
        )
      end

      def current_lines_by_log(logs)
        return {} if logs.empty?

        pairs = logs.map { |log| [ log.id, log.current_revision_number ] }
        conditions = pairs.map { "(timekeeping_work_log_revisions.work_log_id = ? AND timekeeping_work_log_revisions.revision_number = ?)" }
        revisions = TimekeepingWorkLogRevision.where(company_id: logs.first.company_id)
          .where(conditions.join(" OR "), *pairs.flatten).includes(:author_user, lines: %i[client_choice category_choice task_choice]).to_a
        revisions.to_h { |revision| [ revision.work_log_id, revision ] }
      end

      def serialize_log(log, revision, setting:, categories_with_tasks:)
        lines = revision ? revision.lines.to_a : []
        {
          "id" => log.id.to_s,
          "kind" => log.kind,
          "shift_id" => log.shift_id&.to_s,
          "work_date" => log.work_date.iso8601,
          "total_minutes" => log.total_minutes,
          "review_status" => log.review_status,
          "version" => log.version,
          "revision_number" => log.current_revision_number,
          "corrected" => revision&.author_kind == "reviewer",
          "submitted_at" => log.created_at.iso8601,
          "lines" => lines.map { |line| serialize_line(line, setting: setting, categories_with_tasks: categories_with_tasks) }
        }
      end

      def serialize_line(line, setting:, categories_with_tasks:)
        {
          "position" => line.position,
          "minutes" => line.minutes,
          "client" => line.client_choice_id && { "id" => line.client_choice_id.to_s, "name" => line.client_name_snapshot,
                                                 "status" => line.client_choice&.status, "internal" => line.internal_client },
          "category" => line.category_choice_id && { "id" => line.category_choice_id.to_s, "name" => line.category_name_snapshot,
                                                     "status" => line.category_choice&.status },
          "task" => line.task_choice_id && { "id" => line.task_choice_id.to_s, "name" => line.task_name_snapshot, "status" => line.task_choice&.status },
          "period_type" => line.period_type,
          "period_start" => line.period_start&.iso8601,
          "description" => line.description,
          "missing" => missing_for_line(line, setting: setting, categories_with_tasks: categories_with_tasks)
        }
      end

      # Every line in force with its service period, for profitability
      # reporting: one row per current line, never a superseded revision.
      def current_lines_scope(company:, from:, to:)
        TimekeepingWorkLine.joins(:revision, :work_log)
          .where(company_id: company.id, work_date: from..to)
          .where("timekeeping_work_log_revisions.revision_number = timekeeping_work_logs.current_revision_number")
      end

      # Each row says how far the work is from settled, so reporting can tell
      # approved from pending from unresolved without a second lookup:
      # review_status is the day log's own (pending or approved) and, for a
      # clock session, the shift review in force (effective_shift_review_statuses).
      #
      # A completed session never split counts as one implicit line under its
      # clock-in choice (or none), the way Review#shift_items reads it, so a
      # phone-clock session is never left out for want of a work log. A split
      # whose session has since been corrected to a different length (the
      # lines no longer add up) is one unresolved row for the whole session,
      # hold: "split_total_changed", never the stale split minutes.
      #
      # Each row also carries the line's native Tax IDs and the source of its
      # client choice, so a line recorded against the native Tax Practice
      # choices (p4.05) is never read as a legacy Tax client.
      def profitability_rows(company:, from:, to:, now: Time.current)
        rows = current_lines_scope(company: company, from: from, to: to).left_joins(:client_choice)
          .order("timekeeping_work_lines.work_date", "timekeeping_work_lines.work_log_id", "timekeeping_work_lines.position")
          .pluck("timekeeping_work_logs.employee_id", "timekeeping_work_logs.kind", "timekeeping_work_lines.work_date",
            "timekeeping_work_lines.minutes", "timekeeping_work_lines.client_source_id", "timekeeping_work_lines.client_name_snapshot",
            "timekeeping_work_lines.internal_client", "timekeeping_work_lines.category_source_id", "timekeeping_work_lines.task_source_id",
            "timekeeping_work_lines.period_type", "timekeeping_work_lines.period_start", "timekeeping_work_logs.id",
            "timekeeping_work_logs.shift_id", "timekeeping_work_logs.current_revision_number", "timekeeping_work_logs.review_status",
            "timekeeping_work_lines.category_name_snapshot", "timekeeping_work_lines.task_name_snapshot",
            "timekeeping_work_logs.total_minutes", "timekeeping_work_lines.native_tax_client_id",
            "timekeeping_work_lines.native_category_id", "timekeeping_work_lines.native_task_id",
            "timekeeping_practice_choices.source_instance")
        split_shifts = TimekeepingShift.where(company_id: company.id, id: rows.filter_map { |row| row[12] }.uniq)
          .preload(:corrections).index_by(&:id)
        unsplit = unsplit_shifts(company, from, to)
        shift_status = effective_shift_review_statuses(company, split_shifts.values + unsplit, now: now)
        sessions = split_shifts.transform_values { |shift| effective_session(shift, now: now) }

        changed = {}
        result = []
        rows.each do |employee_id, kind, work_date, minutes, client_source_id, client_name, internal, category_source_id, task_source_id,
                      period_type, period_start, work_log_id, shift_id, revision_number, log_status, category_name, task_name, log_minutes,
                      native_tax_client_id, native_category_id, native_task_id, client_source_instance|
          if kind == "shift_split" && sessions[shift_id] && sessions[shift_id][:minutes] != log_minutes
            changed[shift_id] ||= { employee_id: employee_id, work_log_id: work_log_id, revision_number: revision_number }
            next
          end

          result << {
            employee_id: employee_id, source: kind, work_date: work_date, minutes: minutes, client_source_id: client_source_id,
            client_name: client_name, internal_client: internal, category_source_id: category_source_id, task_source_id: task_source_id,
            category_name: category_name, task_name: task_name, native_tax_client_id: native_tax_client_id,
            native_category_id: native_category_id, native_task_id: native_task_id, client_source_instance: client_source_instance,
            period_type: period_type, period_start: period_start, work_log_id: work_log_id, shift_id: shift_id,
            revision_number: revision_number, review_status: kind == "shift_split" ? shift_status.fetch(shift_id, "pending") : log_status
          }
        end
        changed.each do |shift_id, log|
          session = sessions.fetch(shift_id)
          next unless session[:minutes] >= 1 && session[:work_date].between?(from, to)

          result << session_row(log[:employee_id], "shift_split", session, nil).merge(
            work_log_id: log[:work_log_id], shift_id: shift_id, revision_number: log[:revision_number],
            review_status: shift_status.fetch(shift_id, "pending"), hold: "split_total_changed"
          )
        end
        unsplit.each do |shift|
          employee_id = shift.clock_subject&.employee_id
          session = effective_session(shift, now: now)
          next unless employee_id && session[:minutes] >= 1 && session[:work_date].between?(from, to)

          result << session_row(employee_id, "shift", session, shift.work_attribution).merge(
            work_log_id: nil, shift_id: shift.id, revision_number: nil, review_status: shift_status.fetch(shift.id, "pending")
          )
        end
        result.each_with_index.sort_by { |row, index| [ row[:work_date], row[:work_log_id].to_i, row[:shift_id].to_i, index ] }.map(&:first)
      end

      # Completed sessions dated around the window that were never split. The
      # window is a day wider each side, as a correction can move a session's
      # work date by one; the caller keeps only those whose effective date is
      # in range.
      def unsplit_shifts(company, from, to)
        TimekeepingShift.where(company_id: company.id, status: "completed", clock_in_work_date: (from - 1)..(to + 1))
          .where("NOT EXISTS (SELECT 1 FROM timekeeping_work_logs wl WHERE wl.company_id = timekeeping_shifts.company_id " \
                 "AND wl.shift_id = timekeeping_shifts.id)")
          .preload(:corrections, { work_attribution: :client_choice }, :clock_subject).order(:clock_in_work_date, :id).to_a
      end

      # The review in force for each shift. A decision counts only while it
      # still covers the shift's latest correction and the evidence it was made
      # on (the same freshness test shift review itself applies); a later
      # correction or changed evidence puts the shift back to pending, whether
      # the old decision approved or denied it. No decision is pending too.
      # Shifts need their corrections loaded.
      def effective_shift_review_statuses(company, shifts, now: Time.current)
        return {} if shifts.empty?

        latest = TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shifts.map(&:id).uniq).latest_first
          .to_a.group_by(&:shift_id)
        shifts.to_h do |shift|
          decision = latest[shift.id]&.first
          [ shift.id, decision && review_decision_current?(company, shift, decision, now) ? decision.review_status : "pending" ]
        end
      end

      def audit!(user:, company:, action:, work_log:, metadata:, event_category:)
        AuditLog.record!(
          user: user, organization_id: company.organization_id, company_id: company.id, action: action,
          record_type: "TimekeepingWorkLog", record_id: work_log.id, event_category: event_category,
          metadata: metadata.merge(work_log_id: work_log.id, kind: work_log.kind, work_date: work_log.work_date.iso8601)
        )
      end

      private

      def native_id(choice)
        choice.source_id if choice&.source_instance == Timekeeping::PracticeChoices::NATIVE_SOURCE
      end

      def review_decision_current?(company, shift, decision, now)
        correction = shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
        return false unless decision.target_source_revision == (correction&.revision_number || 0) && decision.shift_correction_id == correction&.id
        # A decision with no recorded evidence fingerprint has nothing more to compare.
        return true if decision.metadata&.dig("material_evidence_fingerprint").blank?

        ShiftReview.new.effective_review_snapshot_for_shift(company: company, shift: shift, now: now)[:decision_current]
      end

      # One report row for a clock session, under its clock-in choice if any.
      # A choice from the native Tax Practice records is its own native ID.
      def session_row(employee_id, source, session, attribution)
        native = attribution&.client_choice&.source_instance == TaxPracticeNativeMaster::CHOICE_SOURCE
        {
          employee_id: employee_id, source: source, work_date: session[:work_date], minutes: session[:minutes],
          client_source_id: attribution&.client_source_id, client_name: attribution&.client_name_snapshot,
          internal_client: attribution&.internal_client || false, category_source_id: attribution&.category_source_id,
          task_source_id: attribution&.task_source_id, category_name: attribution&.category_name_snapshot,
          task_name: attribution&.task_name_snapshot, period_type: nil, period_start: nil,
          native_tax_client_id: native ? attribution.client_source_id : nil, native_category_id: native ? attribution.category_source_id : nil,
          native_task_id: native ? attribution.task_source_id : nil, client_source_instance: attribution&.client_choice&.source_instance
        }
      end

      def parse_line!(entry, position, work_date)
        minutes = entry["minutes"]
        minutes = minutes.is_a?(Integer) ? minutes : Integer(minutes.to_s, 10, exception: false)
        unless minutes && minutes >= 1 && minutes <= MAX_MINUTES
          raise ValidationError.new("invalid_minutes", "Line #{position}: enter between 1 minute and 24 hours.", details: { "line" => position })
        end

        period_type, period_start = parse_period!(entry["period_type"], entry["period_start"], position, work_date)
        ParsedLine.new(
          position: position,
          minutes: minutes,
          client_id: parse_optional_id!(entry["client_id"], position, "client"),
          category_id: parse_optional_id!(entry["category_id"], position, "category"),
          task_id: parse_optional_id!(entry["task_id"], position, "task"),
          period_type: period_type,
          period_start: period_start,
          description: parse_description!(entry["description"], position)
        )
      end

      def parse_optional_id!(raw, position, kind)
        return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

        value = raw.is_a?(Integer) ? raw : Integer(raw.to_s, 10, exception: false)
        return value if value&.positive? && value <= 2**63 - 1

        raise ValidationError.new("invalid_work_choice", "Line #{position}: choose a valid #{kind}.", details: { "line" => position })
      end

      def parse_description!(raw, position)
        return nil if raw.nil?

        value = raw.is_a?(String) ? raw.strip : nil
        return nil if value == ""
        return value if value && value.length <= MAX_TEXT

        raise ValidationError.new("invalid_description", "Line #{position}: keep comments to #{MAX_TEXT} characters.", details: { "line" => position })
      end

      # A month, quarter or year, named by its first day.
      def parse_period!(raw_type, raw_start, position, work_date)
        blank_type = raw_type.nil? || raw_type == ""
        blank_start = raw_start.nil? || raw_start == ""
        return [ nil, nil ] if blank_type && blank_start

        invalid = ValidationError.new("invalid_service_period", "Line #{position}: choose a month, quarter or year for the service period.",
          details: { "line" => position })
        raise invalid unless PERIOD_TYPES.include?(raw_type) && raw_start.is_a?(String) && raw_start.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        start = Date.iso8601(raw_start)
        valid_start = start.day == 1 && case raw_type
                                        when "month" then true
                                        when "quarter" then [ 1, 4, 7, 10 ].include?(start.month)
                                        else start.month == 1
                                        end
        in_range = start.year.between?(work_date.year - PERIOD_YEARS_BACK, work_date.year + PERIOD_YEARS_AHEAD)
        raise invalid unless valid_start && in_range

        [ raw_type, start ]
      rescue Date::Error
        raise invalid
      end
    end
  end
end
