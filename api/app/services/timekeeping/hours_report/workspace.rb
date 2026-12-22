# frozen_string_literal: true

require "digest"
require "securerandom"

module Timekeeping
  class HoursReport
    # The reviewer's hours report (p2.05): who may open it and what they see,
    # the period choice, saved exports with their staleness, and corrections
    # that protect exported time.
    #
    # Access follows work-detail review: a company-level timekeeping reviewer
    # (ShiftReview.can_review_company?) sees the workers of the review groups
    # they are assigned to, and time-only contributors only when they may see
    # client profitability, where that time is used. A saved export is listed
    # and downloadable only for a reviewer whose scope covers the export's.
    #
    # An export keeps its bytes forever. When the time it was made from
    # changes, it is marked stale against the live report for the same period
    # and scope, with the difference in totals and the authorized changes
    # recorded after it. A correction to time inside a saved export's period
    # needs the reviewer to confirm it as well as a reason.
    class Workspace
      CONTROLLER_PATH = "api/v1/admin/timekeeping_hours_reports"
      SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
      PERIOD_EXPORT_LIMIT = 20
      HISTORY_LIMIT = 50
      CHANGE_LIMIT = 50
      DATE = /\A\d{4}-\d{2}-\d{2}\z/
      PERSON_KEY = /\A(employee|contributor):[1-9]\d{0,18}\z/
      MAX_EXPORT_BYTES = 10 * 1024 * 1024

      class ForbiddenError < HoursReport::Error
        def initialize(code = "review_unauthorized", message = "You are not authorized to see staff hours for this company.")
          super(code, message, status: :forbidden)
        end
      end

      class NotFoundError < HoursReport::Error
        def initialize(code = "export_not_found", message = "That saved export wasn't found.")
          super(code, message, status: :not_found)
        end
      end

      Correction = Data.define(:payload, :status_code, :replayed)

      def initialize(company:, actor:, today: PayrollBusinessClock.today, now: Time.current.floor(6))
        @company = company
        @actor = actor
        @today = today
        @now = now
      end

      def payload(params)
        authorize!("GET", "index")
        periods = pay_periods
        period = select_period!(periods, params)
        scope = viewer_scope
        report = live_report(period, scope)
        body = report.payload
        @live_payloads = { [ period.key, scope.to_h, nil ] => body }
        annotate_targets!(body, period)
        enabled = WorkLines.enabled?(@company)
        with_tasks = enabled && scope.group_ids.any? ? WorkLines.categories_with_active_tasks(@company) : nil
        {
          "enabled" => enabled,
          "reviewer_scope" => scope.group_ids.any?,
          "time_only_included" => scope.include_time_only,
          "period" => HoursReport.serialize_period(period, today: @today),
          "periods" => periods.map { |row| HoursReport.serialize_period(row, today: @today) },
          "limits" => { "max_range_days" => MAX_RANGE_DAYS },
          "rules" => WorkLines.serialize_settings(WorkLines.settings_for(@company)),
          "choices" => with_tasks ? WorkLines.choices_payload(@company, with_tasks) : nil,
          "report" => body,
          "exports" => period_exports(period, scope)
        }
      end

      # Saved exports across periods, newest first, without staleness (open
      # the period to see it).
      def history
        authorize!("GET", "exports")
        scope = viewer_scope
        rows = TimekeepingHoursReportExport.without_content.where(company_id: @company.id).preload(:created_by_user)
          .order(created_at: :desc, id: :desc).limit(HISTORY_LIMIT * 4).to_a
        visible = rows.select { |row| HoursReport::Scope.from_h(row.scope).within?(scope) }
        { "exports" => visible.first(HISTORY_LIMIT).map { |row| serialize_export(row) }, "truncated" => visible.size > HISTORY_LIMIT }
      end

      # Saves the export. Persistence runs under the company's write locks
      # with the reviewer and their scope rechecked, so the export is never
      # saved for a reviewer who lost access meanwhile. Saving the same time
      # again (same kind, period, scope, person and source fingerprint)
      # returns the export already saved instead of another copy of its bytes.
      def create_export!(params)
        authorize!("POST", "create_export")
        kind = params[:kind].to_s
        raise HoursReport::Error.new("invalid_export_kind", "Choose one of the four exports.") unless TimekeepingHoursReportExport::KINDS.include?(kind)

        person_key = nil
        if kind == "timesheet_pdf"
          person_key = params[:person_key].to_s
          raise HoursReport::Error.new("person_required", "Choose the person for the timesheet.") unless person_key.match?(PERSON_KEY)
        end
        period = select_period!(pay_periods, params)
        scope = viewer_scope
        raise ForbiddenError.new("reviewer_scope_required", "You aren't assigned to a review group here, so there's no time for you to export.") if scope.empty?

        payload = HoursReport.new(company: @company, period: period, scope: scope, now: @now).payload(person_key: person_key)
        reference = "HR-#{@today.strftime('%Y%m%d')}-#{SecureRandom.hex(5).upcase}"
        generator = kind.end_with?("_pdf") ? Pdf.new(payload, kind: kind, reference: reference) : CsvExport.new(payload, kind: kind, reference: reference)
        bytes = generator.generate.b
        if bytes.bytesize > MAX_EXPORT_BYTES
          raise HoursReport::Error.new("export_too_large", "This export is too large to save. Choose a shorter date range.")
        end

        TimekeepingHoursReportExport.transaction do
          ActiveRecord::Base.uncached do
            CompanyFeatures.without_cache do
              locked_company = lock_company!
              ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
                fresh_actor = lock_actor!(locked_company)
                authorize!("POST", "create_export", company: locked_company, actor: fresh_actor)
                unless ExportGuard.viewer_scope(company: locked_company, actor: fresh_actor) == scope
                  raise HoursReport::Error.new("review_scope_changed", "Your review groups changed. Reload the report and try again.", status: :conflict)
                end

                # Exclusive: corrections check for covering exports under the shared side of this lock.
                ExportGuard.lock!(locked_company, exclusive: true)
                existing = identical_export(locked_company, kind, period, scope, person_key, payload["fingerprint"])
                next { "export" => serialize_export(existing, status: export_status(existing, live_payload: payload)), "reused" => true } if existing

                export = TimekeepingHoursReportExport.create!(
                  company: locked_company, reference: reference, export_kind: kind, period_start: period.start_date, period_end: period.end_date,
                  period_source: period.source, person_key: person_key, scope: scope.to_h, summary: HoursReport.snapshot(payload),
                  readiness: payload["readiness"], content_sha256: Digest::SHA256.hexdigest(bytes), source_fingerprint: payload["fingerprint"],
                  file_name: generator.filename, content_type: generator.content_type, byte_size: bytes.bytesize, content: bytes,
                  created_by_user: fresh_actor, created_at: @now
                )
                AuditLog.record!(
                  user: fresh_actor, organization_id: locked_company.organization_id, company_id: locked_company.id,
                  action: "timekeeping_hours_report_exported", record_type: "TimekeepingHoursReportExport", record_id: export.id,
                  event_category: "timekeeping",
                  metadata: {
                    reference: reference, export_kind: kind, period: period.key, person_key: person_key, content_sha256: export.content_sha256,
                    source_fingerprint: export.source_fingerprint, total_minutes: payload.dig("totals", "minutes"), readiness: export.readiness
                  }
                )
                { "export" => serialize_export(export, status: export_status(export, live_payload: payload)), "reused" => false }
              end
            end
          end
        end
      end

      # The saved bytes, verbatim, for a reviewer whose scope covers the export.
      def download(export_id)
        authorize!("GET", "download_export")
        id = parse_id(export_id)
        export = id && TimekeepingHoursReportExport.find_by(company_id: @company.id, id: id)
        raise NotFoundError unless export && HoursReport::Scope.from_h(export.scope).within?(viewer_scope)

        AuditLog.record!(
          user: @actor, organization_id: @company.organization_id, company_id: @company.id, action: "timekeeping_hours_report_export_downloaded",
          record_type: "TimekeepingHoursReportExport", record_id: export.id, event_category: "timekeeping",
          metadata: { reference: export.reference, export_kind: export.export_kind, content_sha256: export.content_sha256 }
        )
        export
      end

      # Corrects a session's or a day log's lines through work-detail review
      # (same locks, reason, revision and audit). Review itself checks, under
      # the company lock and after any replay and authorization, whether the
      # time is in a saved export's period; such time needs export_acknowledged.
      # The exports themselves never change. Only the exports this reviewer's
      # scope covers are named in the answer.
      def correct!(params)
        authorize!("POST", "correct")
        kind = params[:target_kind].to_s
        raise HoursReport::Error.new("invalid_target", "Choose a clock session or a Log my day to correct.") unless %w[shift day_log].include?(kind)

        reason = WorkLines.normalize_reason!(params[:reason])
        group_ids = ShiftReview.assigned_review_group_ids_for(company: @company, actor: @actor)
        raise ForbiddenError.new("reviewer_scope_required", "You aren't assigned to a timekeeping review group for this company.") if group_ids.empty?

        acknowledged = params[:export_acknowledged] == true
        review = WorkLines::Review.new
        TimekeepingWorkLog.transaction do
          args = { company: @company, actor: @actor, lines: params[:lines], reason: reason, action_key: params[:action_key],
                   expected_version: params[:expected_version], export_acknowledged: acknowledged }
          result = if kind == "shift"
            review.correct_shift!(**args, shift_id: params[:target_id])
          else
            review.correct_day_log!(**args, work_log_id: params[:target_id])
          end
          covered = result.covered
          visible = ExportGuard.visible_to(covered, company: @company, actor: @actor)
          unless result.replayed
            log_id = result.payload.dig("work_log", "id")
            AuditLog.record!(
              user: @actor, organization_id: @company.organization_id, company_id: @company.id, action: "timekeeping_hours_report_correction",
              record_type: "TimekeepingWorkLog", record_id: log_id.to_i, event_category: "timekeeping",
              metadata: {
                target_kind: kind, target_id: params[:target_id].to_s, work_date: result.payload.dig("work_log", "work_date"), reason: reason,
                revision_number: result.payload.dig("work_log", "revision_number"), export_acknowledged: acknowledged && covered.any?,
                covered_export_ids: covered.map(&:id), covered_export_references: covered.map(&:reference)
              }
            )
          end
          Correction.new(
            payload: result.payload.merge("covered_exports" => visible.map(&:reference), "export_acknowledged" => acknowledged && covered.any?),
            status_code: result.status_code, replayed: result.replayed
          )
        end
      end

      def self.serialize_export(export, status: nil)
        row = {
          "id" => export.id.to_s,
          "reference" => export.reference,
          "kind" => export.export_kind,
          "kind_label" => export.kind_label,
          "period" => { "start_date" => export.period_start.iso8601, "end_date" => export.period_end.iso8601, "source" => export.period_source,
                        "key" => "#{export.period_start.iso8601}..#{export.period_end.iso8601}" },
          "person_key" => export.person_key,
          "person_name" => export.person_key && export.summary.fetch("people").find { |person| person["key"] == export.person_key }&.dig("name"),
          "readiness" => export.readiness,
          "content_sha256" => export.content_sha256,
          "source_fingerprint" => export.source_fingerprint,
          "file_name" => export.file_name,
          "byte_size" => export.byte_size,
          "created_by" => export.created_by_user && (export.created_by_user.name.presence || export.created_by_user.email),
          "created_at" => export.created_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601,
          "totals" => totals_slice(export.summary.fetch("totals"))
        }
        status ? row.merge("status" => status) : row
      end

      def self.totals_slice(totals)
        {
          "minutes" => totals["minutes"], "hours" => totals["hours"],
          "by_status" => HoursReport::STATUSES.index_with { |key| totals.dig("by_status", key) || { "minutes" => 0, "hours" => "0.00" } }
        }
      end

      private

      def authorize!(request_method, action_name, company: @company, actor: @actor)
        raise ModuleSwitch::Off, SWITCH_KEY unless company && ModuleSwitch.on?(company, SWITCH_KEY)
        return if ShiftReview.can_review_company?(user: actor, company: company, request_method: request_method, action_name: action_name,
          controller_path: CONTROLLER_PATH)

        raise ForbiddenError
      end

      def lock_company!
        Timekeeping::TimeOnly.lock_company!(@company)
      rescue Timekeeping::TimeOnly::AuthorizationError
        raise ForbiddenError
      end

      def lock_actor!(locked_company)
        fresh_actor = User.lock("FOR SHARE").find_by(id: @actor.id)
        raise ForbiddenError unless fresh_actor

        locked_company.company_assignments.where(user_id: fresh_actor.id).lock("FOR SHARE").load
        fresh_actor.association(:organization).target = locked_company.organization if fresh_actor.organization_id == locked_company.organization_id
        fresh_actor.association(:company).target = locked_company if fresh_actor.company_id == locked_company.id
        fresh_actor
      end

      def identical_export(company, kind, period, scope, person_key, fingerprint)
        TimekeepingHoursReportExport.without_content.preload(:created_by_user)
          .where(company_id: company.id, export_kind: kind, period_start: period.start_date, period_end: period.end_date,
            person_key: person_key, source_fingerprint: fingerprint)
          .where("scope = ?::jsonb", scope.to_h.to_json).order(created_at: :desc, id: :desc).first
      end

      def viewer_scope
        @viewer_scope ||= ExportGuard.viewer_scope(company: @company, actor: @actor)
      end

      # Regular pay runs (a void-and-redo counts once, retired history never),
      # then the pay schedule, as the worker's own work summary lists them.
      def pay_periods
        WorkSummary.new(company: @company, worker_name: "", kind: "employee").available_periods(@today)
      end

      def select_period!(periods, params)
        from = params[:from].presence
        to = params[:to].presence
        return custom_period!(from, to) if from || to

        key = params[:period].presence
        return periods.find { |row| row.covers?(@today) } || periods.first unless key

        period = key.is_a?(String) && key.match?(WorkSummary::PERIOD_KEY) && periods.find { |row| row.key == key }
        raise HoursReport::Error.new("invalid_pay_period", "Choose one of the listed pay periods, or enter your own dates.") unless period

        period
      end

      def custom_period!(from, to)
        invalid = HoursReport::Error.new("invalid_range", "Enter both dates as YYYY-MM-DD, oldest first, up to #{MAX_RANGE_DAYS} days.")
        raise invalid unless from.is_a?(String) && to.is_a?(String) && from.match?(DATE) && to.match?(DATE)

        start_date = Date.iso8601(from)
        end_date = Date.iso8601(to)
        raise invalid if end_date < start_date || (end_date - start_date).to_i >= MAX_RANGE_DAYS || start_date.year < 2000 || end_date > @today + 366

        WorkSummary::Period.new(start_date: start_date, end_date: end_date, source: "custom")
      rescue Date::Error
        raise invalid
      end

      # Marks each correctable item with whether the signed-in reviewer is
      # its worker, and whether a saved export covers it: one whose period
      # includes its date and whose scope includes its review group, for the
      # whole report or that person's timesheet (never another group's or
      # person's export).
      def annotate_targets!(body, period)
        self_ids = EmployeeAccountLink.where(company_id: @company.id, user_id: @actor.id).pluck(:employee_id).map { |id| "employee:#{id}" }.to_set
        exports = TimekeepingHoursReportExport.where(company_id: @company.id).where("period_start <= ? AND period_end >= ?", period.end_date, period.start_date)
          .pluck(:period_start, :period_end, :scope, :person_key)
        body["targets"].each_value do |target|
          date = Date.iso8601(target["work_date"])
          person_key = target.dig("person", "key")
          group_id = target.delete("review_group_id")
          target["self_review_blocked"] = self_ids.include?(person_key)
          target["covered_by_export"] = exports.any? do |start_date, end_date, scope, export_person_key|
            ExportGuard.covers?(period_start: start_date, period_end: end_date, scope: scope, export_person_key: export_person_key,
              work_date: date, group_id: group_id, person_key: person_key)
          end
        end
      end

      def period_exports(period, scope)
        rows = TimekeepingHoursReportExport.without_content
          .where(company_id: @company.id, period_start: period.start_date, period_end: period.end_date)
          .preload(:created_by_user).order(created_at: :desc, id: :desc).limit(PERIOD_EXPORT_LIMIT * 4).to_a
          .select { |row| HoursReport::Scope.from_h(row.scope).within?(scope) }.first(PERIOD_EXPORT_LIMIT)
        rows.map { |row| serialize_export(row, status: export_status(row)) }
      end

      # One report build per period and scope (and one payload per person),
      # however many saved exports share them, and the one the page itself
      # was built from.
      def live_report(period, scope)
        @live_reports ||= {}
        @live_reports[[ period.key, scope.to_h ]] ||= HoursReport.new(company: @company, period: period, scope: scope, now: @now)
      end

      def live_payload_for(period, scope, person_key)
        @live_payloads ||= {}
        key = [ period.key, scope.to_h, person_key ]
        return @live_payloads[key] if @live_payloads.key?(key)

        @live_payloads[key] = begin
          live_report(period, scope).payload(person_key: person_key)
        rescue HoursReport::Error => error
          raise unless error.code == "person_not_found"

          nil
        end
      end

      # Saved against live: the live report for the export's own period and
      # scope (and person), its totals, and what changed after it was saved.
      def export_status(export, live_payload: :load)
        if live_payload == :load
          scope = HoursReport::Scope.from_h(export.scope)
          period = WorkSummary::Period.new(start_date: export.period_start, end_date: export.period_end, source: export.period_source)
          live_payload = live_payload_for(period, scope, export.person_key)
        end
        live = live_payload ? HoursReport.snapshot(live_payload) : nil
        live_fingerprint = live_payload&.dig("fingerprint")
        stale = live_fingerprint != export.source_fingerprint
        saved_totals = export.summary.fetch("totals")
        live_totals = live ? live.fetch("totals") : zero_totals
        status = {
          "stale" => stale,
          "saved_totals" => totals_slice(saved_totals),
          "current_totals" => totals_slice(live_totals),
          "delta" => delta(saved_totals, live_totals)
        }
        return status.merge("changes" => [], "changes_truncated" => false, "new_time" => {}, "evidence_changes" => 0, "other_changes_detected" => false) unless stale

        person_keys = (export.summary.fetch("people").map { |row| row["key"] } + (live ? live["people"].map { |row| row["key"] } : [])).uniq
        person_keys &= [ export.person_key ] if export.person_key
        status.merge(changes_since(export, person_keys))
      end

      def zero_totals
        { "minutes" => 0, "hours" => "0.00", "by_status" => {} }
      end

      def delta(saved, live)
        minutes = live["minutes"].to_i - saved["minutes"].to_i
        {
          "minutes" => minutes, "hours" => HoursReport.hours(minutes),
          "by_status" => HoursReport::STATUSES.index_with do |key|
            value = live.dig("by_status", key, "minutes").to_i - saved.dig("by_status", key, "minutes").to_i
            { "minutes" => value, "hours" => HoursReport.hours(value) }
          end
        }
      end

      # The shift's work date as reports count it: the latest correction's
      # clock-in work date, else the one recorded at clock-in.
      EFFECTIVE_DATE_SQL = "COALESCE((SELECT c.corrected_clock_in_work_date FROM timekeeping_shift_corrections c " \
                           "WHERE c.company_id = timekeeping_shifts.company_id AND c.shift_id = timekeeping_shifts.id " \
                           "ORDER BY c.revision_number DESC, c.id DESC LIMIT 1), timekeeping_shifts.clock_in_work_date)"

      # The authorized changes recorded after the export to the people it
      # covers in its period: work-detail corrections, clock-time corrections,
      # review decisions and day-log approvals, each with who, when, why, whose
      # time and which day. Time recorded after the export is counted apart,
      # and so is evidence changed on sessions (breaks, punches, recovery
      # events, exceptions), which isn't listed one by one: when nothing else
      # explains the difference, other_changes_detected says so.
      def changes_since(export, person_keys)
        employee_ids = person_keys.filter_map { |key| key.delete_prefix("employee:").to_i if key.start_with?("employee:") }
        contributor_ids = person_keys.filter_map { |key| key.delete_prefix("contributor:").to_i if key.start_with?("contributor:") }
        range = export.period_start..export.period_end
        since = export.created_at
        subject_ids = employee_ids.any? ? TimekeepingClockSubject.where(company_id: @company.id, employee_id: employee_ids).pluck(:id) : []
        changes = []

        if employee_ids.any?
          TimekeepingWorkLogRevision.where(company_id: @company.id, author_kind: "reviewer")
            .where("timekeeping_work_log_revisions.created_at > ?", since)
            .joins(:work_log).where(timekeeping_work_logs: { employee_id: employee_ids, work_date: range })
            .preload(:author_user, work_log: :employee).order(:created_at, :id).limit(CHANGE_LIMIT + 1).each do |revision|
              changes << change("work_details_corrected", "Work details corrected", revision.author_user, revision.created_at, revision.reason,
                revision.work_log.employee, revision.work_log.work_date)
            end
          TimekeepingWorkLog.where(company_id: @company.id, kind: "day_log", employee_id: employee_ids, work_date: range)
            .where("reviewed_at > ?", since).preload(:reviewed_by_user, :employee).order(:reviewed_at, :id).limit(CHANGE_LIMIT + 1).each do |log|
              changes << change("day_log_approved", "Log my day approved", log.reviewed_by_user, log.reviewed_at, nil, log.employee, log.work_date)
            end
          TimekeepingWorkLogRevision.where(company_id: @company.id, author_kind: "worker")
            .where("timekeeping_work_log_revisions.created_at > ?", since)
            .joins(:work_log).where(timekeeping_work_logs: { kind: "shift_split", employee_id: employee_ids, work_date: range })
            .preload(:author_user, work_log: :employee).order(:created_at, :id).limit(CHANGE_LIMIT + 1).each do |revision|
              changes << change("worker_split", "Session split by the worker", revision.author_user, revision.created_at, nil,
                revision.work_log.employee, revision.work_log.work_date)
            end
        end
        if subject_ids.any?
          TimekeepingShiftCorrection.where(company_id: @company.id, clock_subject_id: subject_ids).where("recorded_at > ?", since)
            .joins(:shift).where("timekeeping_shift_corrections.corrected_clock_in_work_date BETWEEN :from AND :to " \
                                 "OR timekeeping_shifts.clock_in_work_date BETWEEN :from AND :to", from: range.first, to: range.last)
            .preload(:actor_user, clock_subject: :employee).order(:recorded_at, :id).limit(CHANGE_LIMIT + 1).each do |correction|
              own = Timekeeping::SelfApproval.label_for(correction)
              changes << change("clock_time_corrected", own ? "Clock time corrected (#{own})" : "Clock time corrected",
                correction.actor_user, correction.recorded_at, correction.reason,
                correction.clock_subject.employee, correction.corrected_clock_in_work_date)
            end
          TimekeepingShiftReviewDecision.where(company_id: @company.id, clock_subject_id: subject_ids).where("decided_at > ?", since)
            .joins(:shift).where("#{EFFECTIVE_DATE_SQL} BETWEEN ? AND ?", range.first, range.last)
            .preload(:actor_user, :shift, clock_subject: :employee).order(:decided_at, :id).limit(CHANGE_LIMIT + 1).each do |decision|
              label = "Shift review: #{HoursReport::STATUS_LABELS.fetch(decision.review_status, decision.review_status.humanize)}"
              own = Timekeeping::SelfApproval.label_for(decision)
              label = "#{label} (#{own})" if own
              changes << change("review_decision", label, decision.actor_user, decision.decided_at, decision.reason,
                decision.clock_subject.employee, decision.shift.clock_in_work_date)
            end
        end
        changes.sort_by! { |row| [ row["at"], row["kind"] ] }

        new_time = new_time_since(subject_ids, employee_ids, contributor_ids, range, since)
        evidence = evidence_changes_since(subject_ids, range, since)
        {
          "changes" => changes.first(CHANGE_LIMIT),
          "changes_truncated" => changes.size > CHANGE_LIMIT,
          "new_time" => new_time,
          "evidence_changes" => evidence,
          "other_changes_detected" => evidence.positive? || (changes.empty? && new_time.values.sum.zero?)
        }
      end

      def change(kind, label, actor, at, reason, employee, work_date)
        {
          "kind" => kind, "label" => label, "actor" => actor && (actor.name.presence || actor.email),
          "at" => at.in_time_zone(PayrollBusinessClock::TIME_ZONE).iso8601, "reason" => reason,
          "person" => employee && [ employee.first_name, employee.last_name ].compact_blank.join(" "), "work_date" => work_date&.iso8601
        }
      end

      def shifts_in_range(subject_ids, range)
        TimekeepingShift.not_withdrawn.where(company_id: @company.id, clock_subject_id: subject_ids).where("#{EFFECTIVE_DATE_SQL} BETWEEN ? AND ?", range.first, range.last)
      end

      # Time that exists now and didn't when the export was saved: sessions
      # closed since, sessions recovered after the fact (whenever they say they
      # were worked), sessions opened since, worker splits, day logs and time
      # for costing.
      def new_time_since(subject_ids, employee_ids, contributor_ids, range, since)
        shifts = subject_ids.any? ? shifts_in_range(subject_ids, range) : TimekeepingShift.none
        recovered = "timekeeping_shifts.entry_source = 'manual_recovery' AND timekeeping_shifts.created_at > ?"
        {
          "clock_sessions" => shifts.where(status: "completed").where("clocked_out_at > ?", since).where.not(recovered, since).count,
          "recovered_sessions" => shifts.where(recovered, since).count,
          "open_sessions" => shifts.where.not(status: "completed").where("timekeeping_shifts.created_at > ?", since).count,
          "worker_splits" => employee_ids.any? ? TimekeepingWorkLogRevision.where(company_id: @company.id, author_kind: "worker")
            .where("timekeeping_work_log_revisions.created_at > ?", since).joins(:work_log)
            .where(timekeeping_work_logs: { kind: "shift_split", employee_id: employee_ids, work_date: range }).count : 0,
          "day_logs" => employee_ids.any? ? TimekeepingWorkLog.where(company_id: @company.id, kind: "day_log", employee_id: employee_ids,
            work_date: range).where("created_at > ?", since).count : 0,
          "time_only_entries" => contributor_ids.any? ? TimekeepingTimeOnlyEntry.where(company_id: @company.id, user_id: contributor_ids,
            work_date: range).where("created_at > ?", since).count : 0
        }
      end

      # Breaks, punches, recovery events and exceptions added or changed on the
      # period's sessions since the export (any of which can move paid time
      # or a review's standing).
      def evidence_changes_since(subject_ids, range, since)
        return 0 if subject_ids.empty?

        shift_ids = shifts_in_range(subject_ids, range).select(:id)
        scope = { company_id: @company.id, shift_id: shift_ids }
        TimekeepingBreak.where(scope).where("created_at > :since OR updated_at > :since", since: since).count +
          TimekeepingPunch.where(scope).where("created_at > ?", since).count +
          TimekeepingRecoveryEvent.where(scope).where("created_at > ?", since).count +
          TimekeepingShiftException.where(scope).where("created_at > ?", since).count
      end

      def serialize_export(export, status: nil)
        self.class.serialize_export(export, status: status)
      end

      def totals_slice(totals)
        self.class.totals_slice(totals)
      end

      def parse_id(raw)
        id = Integer(raw.to_s, 10, exception: false)
        id if id&.positive? && id <= (2**63) - 1
      end
    end
  end
end
