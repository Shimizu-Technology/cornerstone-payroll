# frozen_string_literal: true

module ClientProfitability
  # Payroll's own practice time for a report period (p2.07), shaped like Tax
  # feed rows so the report can bucket, cost and total both the same way:
  #
  # - work lines in force (split clock sessions and Log my day), with their
  #   client, category, task and service period. A day log counts as approved
  #   once reviewed; a split session follows its shift review. A denied or
  #   needs-correction shift review keeps its lines out of every total.
  # - time-only contributions, which carry no client and no pay.
  #
  # Each row's tax_user_id is the person key the report groups by: the Tax
  # user an employee is linked to (so their Tax and Payroll hours pool), else
  # "employee:ID", or "time_only:USER_ID".
  class NativeTime
    Row = Struct.new(:tax_user_id, :source, :work_date, :hours, :approval_state, :unassigned, :tax_client_id, :client_name,
                     :system_kind, :category, :task, :period_type, :period_start, :period_label, :email, :employee_id, :user_id,
                     :work_log_id, :revision_number, :review_status, keyword_init: true) do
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

    # Work logs in the period whose current lines replaced an earlier
    # revision: corrections that reached these totals, with who can trace them.
    def corrections
      rows.select { |row| row.source == "work_line" && row.revision_number.to_i > 1 }
          .uniq(&:work_log_id)
          .map do |row|
            { work_log_id: row.work_log_id, revision_number: row.revision_number, work_date: row.work_date.iso8601,
              name: @employee_names[row.employee_id] }
          end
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
        Row.new(
          tax_user_id: tax_user_ids.min || "employee:#{line[:employee_id]}",
          source: "work_line",
          work_date: line[:work_date],
          hours: BigDecimal(line[:minutes]) / 60,
          approval_state: COUNTED_REVIEW_STATES[line[:review_status]],
          review_status: line[:review_status],
          unassigned: line[:client_source_id].nil?,
          tax_client_id: line[:client_source_id],
          client_name: line[:client_name] || "No client chosen",
          system_kind: line[:internal_client] ? "internal" : nil,
          category: line[:category_name],
          task: line[:task_name],
          period_type: line[:period_type],
          period_start: line[:period_start],
          period_label: self.class.period_label(line[:period_type], line[:period_start]),
          employee_id: line[:employee_id],
          work_log_id: line[:work_log_id],
          revision_number: line[:revision_number]
        )
      end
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
