# frozen_string_literal: true

module ClientProfitability
  # Payroll's own practice time for a report period (p2.07), shaped like Tax
  # feed rows so the report can bucket, cost and total both the same way:
  #
  # - work lines in force (split clock sessions, clock sessions never split,
  #   and Log my day), with their client, category, task and service period.
  #   A day log counts as approved once reviewed; a clock session follows the
  #   shift review in force (a decision made before a later correction or
  #   evidence change no longer counts, so the session is pending again). A
  #   denied or needs-correction review keeps the session out of every total,
  #   and so does a split whose session was corrected to a different length
  #   (hold_reason "split_total_changed").
  # - time-only contributions, which carry no client and no pay.
  #
  # Each row's tax_user_id is the person key the report groups by: the Tax
  # user an employee is linked to (so their Tax and Payroll hours pool), else
  # "employee:ID", or "time_only:USER_ID".
  #
  # A work line keeps the legacy Tax client it was recorded with as
  # tax_client_id, and its native IDs (p4.04, p4.05) beside it. One recorded
  # against the native Tax Practice choices (TaxPracticeNativeMaster) has no
  # legacy client: its client is only its native ID.
  class NativeTime
    Row = Struct.new(:tax_user_id, :source, :work_date, :hours, :approval_state, :unassigned, :tax_client_id, :client_name,
                     :system_kind, :category, :task, :period_type, :period_start, :period_label, :email, :employee_id, :user_id,
                     :work_log_id, :revision_number, :review_status, :shift_id, :hold_reason, :native_tax_client_id,
                     :native_category_id, :native_task_id, keyword_init: true) do
      def pending?
        approval_state == "pending"
      end

      def internal?
        system_kind == "internal"
      end
    end

    COUNTED_REVIEW_STATES = { "approved" => "approved", "not_required" => "approved", "pending" => "pending" }.freeze

    attr_reader :employee_names, :user_names

    # tax_users_by_employee: { employee_id => [tax_user_id, ...] } from active
    # staff links.
    def initialize(company:, period:, tax_users_by_employee:)
      @company = company
      @period = period
      @tax_users_by_employee = tax_users_by_employee
    end

    def rows
      @rows ||= work_line_rows + time_only_rows
    end

    # What changed the work that reached these totals, with who and why:
    # work logs whose current lines replaced an earlier revision, and clock
    # sessions a manager corrected. Pass the rows the report counted so work
    # left out of every total (before a switch date, not approved) isn't listed.
    def corrections(counted = rows)
      work = counted.select { |row| row.source == "work_line" }
      revised = work.select { |row| row.revision_number.to_i > 1 }.uniq(&:work_log_id)
      revisions = TimekeepingWorkLogRevision.where(company_id: @company.id, work_log_id: revised.map(&:work_log_id)).includes(:author_user)
                                            .index_by { |revision| [ revision.work_log_id, revision.revision_number ] }
      lines = revised.map do |row|
        revision = revisions[[ row.work_log_id, row.revision_number ]]
        { kind: "work_lines", work_log_id: row.work_log_id, shift_id: row.shift_id, revision_number: row.revision_number,
          work_date: row.work_date.iso8601, name: @employee_names&.dig(row.employee_id), reason: revision&.reason,
          actor: actor_name(revision&.author_user), recorded_at: revision&.created_at&.iso8601 }
      end
      shift_ids = work.filter_map(&:shift_id).uniq
      clock = TimekeepingShiftCorrection.where(company_id: @company.id, shift_id: shift_ids).latest_first.includes(:actor_user)
                                        .to_a.uniq(&:shift_id)
      shifts = work.select(&:shift_id).index_by(&:shift_id)
      sessions = clock.map do |correction|
        row = shifts[correction.shift_id]
        { kind: "clock_session", work_log_id: row.work_log_id, shift_id: correction.shift_id, revision_number: correction.revision_number,
          work_date: row.work_date.iso8601, name: @employee_names&.dig(row.employee_id), reason: correction.reason,
          actor: actor_name(correction.actor_user), recorded_at: correction.recorded_at&.iso8601 }
      end
      lines + sessions
    end

    def self.period_label(period_type, period_start)
      return nil unless period_type && period_start

      case period_type
      when "month" then period_start.strftime("%B %Y")
      when "quarter" then "Q#{((period_start.month - 1) / 3) + 1} #{period_start.year}"
      when "year" then period_start.year.to_s
      end
    end

    private

    def work_line_rows
      lines = Timekeeping::WorkLines.profitability_rows(company: @company, from: @period.start_date, to: @period.end_date)
      @employee_names = Employee.where(id: lines.map { |line| line[:employee_id] }.uniq).to_h { |employee| [ employee.id, employee.full_name ] }
      lines.map do |line|
        tax_user_ids = @tax_users_by_employee.fetch(line[:employee_id], [])
        native_choice = line[:client_source_instance] == TaxPracticeNativeMaster::CHOICE_SOURCE
        Row.new(
          tax_user_id: tax_user_ids.min || "employee:#{line[:employee_id]}",
          source: "work_line",
          work_date: line[:work_date],
          hours: BigDecimal(line[:minutes]) / 60,
          approval_state: line[:hold] ? nil : COUNTED_REVIEW_STATES[line[:review_status]],
          review_status: line[:review_status],
          unassigned: line[:client_source_id].nil?,
          tax_client_id: native_choice ? nil : line[:client_source_id],
          native_tax_client_id: native_choice ? line[:client_source_id] : line[:native_tax_client_id],
          native_category_id: line[:native_category_id],
          native_task_id: line[:native_task_id],
          client_name: line[:client_name] || "No client chosen",
          system_kind: line[:internal_client] ? "internal" : nil,
          category: line[:category_name],
          task: line[:task_name],
          period_type: line[:period_type],
          period_start: line[:period_start],
          period_label: self.class.period_label(line[:period_type], line[:period_start]),
          employee_id: line[:employee_id],
          work_log_id: line[:work_log_id],
          revision_number: line[:revision_number],
          shift_id: line[:shift_id],
          hold_reason: line[:hold]
        )
      end
    end

    def actor_name(user)
      user && (user.name.presence || user.email)
    end

    # Time-only entries need no review: the firm's grant is the permission,
    # and they never reach pay.
    def time_only_rows
      entries = TimekeepingTimeOnlyEntry.where(company_id: @company.id, work_date: @period.range).order(:work_date, :id)
                                        .pluck(:user_id, :work_date, :minutes)
      @user_names = User.where(id: entries.map(&:first).uniq).to_h { |user| [ user.id, user.name.presence || user.email ] }
      entries.map do |user_id, work_date, minutes|
        Row.new(
          tax_user_id: "time_only:#{user_id}", source: "time_only", work_date: work_date, hours: BigDecimal(minutes) / 60,
          approval_state: "approved", review_status: "not_required", unassigned: true, tax_client_id: nil,
          client_name: "Time-only contribution", user_id: user_id
        )
      end
    end
  end
end
