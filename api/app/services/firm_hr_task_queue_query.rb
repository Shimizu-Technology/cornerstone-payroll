# frozen_string_literal: true

# Cross-client staff queue of open HR tasks that are overdue or due this week
# (Guam calendar dates). Scoped strictly to live, non-demo companies the staff
# member can access whose `hr.checklists` module switch is currently open.
class FirmHrTaskQueueQuery
  DUE_WINDOW_DAYS = 6
  DUE_FILTERS = %w[all overdue due_this_week].freeze
  OWNER_LABELS = {
    "client" => "Waiting on client",
    "cornerstone" => "Cornerstone",
    "employee" => "Employee"
  }.freeze
  DUE_LABELS = {
    "overdue" => "Overdue",
    "due_this_week" => "Due this week"
  }.freeze
  OPEN_SWITCH_JOIN = "JOIN company_module_switches ms ON ms.id = employee_hr_tasks.module_switch_id AND ms.company_id = employee_hr_tasks.company_id"
  NON_HIRE_COMPLIANCE_GUARD_SQL = <<~SQL.squish.freeze
    NOT (
      employee_hr_tasks.task_key IN (?)
      AND employee_hr_tasks.source_type = 'status_event'
      AND NOT EXISTS (
        SELECT 1 FROM employee_status_events ese
        WHERE ese.id = employee_hr_tasks.source_id
          AND ese.company_id = employee_hr_tasks.company_id
          AND ese.event_type = 'reactivated'
          AND ese.previous_status = 'terminated'
      )
    )
  SQL

  def self.eligible_companies(base_companies)
    base_companies.live_payroll
  end

  def self.enabled_company_ids(base_companies)
    ModuleSwitch.enabled_company_ids(eligible_companies(base_companies).to_a, HrTaskSources::KEY)
  end

  def self.due_bucket(due_on, today)
    due_on < today ? "overdue" : "due_this_week"
  end

  def self.owner_label(owner_party)
    OWNER_LABELS.fetch(owner_party)
  end

  def self.due_label(bucket)
    DUE_LABELS.fetch(bucket)
  end

  def self.state_label(due_on, owner_party, today)
    "#{due_label(due_bucket(due_on, today))} · #{owner_label(owner_party)}"
  end

  def self.inbox_union_sql(company_ids:, snapshot:, owner_party: nil)
    return "" if company_ids.empty?

    today = PayrollBusinessClock.date_for(snapshot)
    week_end = today + DUE_WINDOW_DAYS
    clauses = [
      "t.company_id IN (?)",
      "t.status = 'open'",
      "ms.turned_off_at IS NULL",
      "t.due_on IS NOT NULL",
      "t.due_on <= ?",
      "t.updated_at <= ?",
      <<~SQL.squish
        NOT (
          t.task_key IN (?)
          AND t.source_type = 'status_event'
          AND NOT EXISTS (
            SELECT 1 FROM employee_status_events ese
            WHERE ese.id = t.source_id
              AND ese.company_id = t.company_id
              AND ese.event_type = 'reactivated'
              AND ese.previous_status = 'terminated'
          )
        )
      SQL
    ]
    values = [ company_ids, week_end, snapshot, HrComplianceTasks::TASK_KEYS ]
    if owner_party.present?
      clauses << "t.owner_party = ?"
      values << owner_party
    end

    ApplicationRecord.sanitize_sql_array([
      <<~SQL,
        UNION ALL
        SELECT t.id, t.company_id, 'hr_task', t.task_key, t.updated_at, NULL::varchar, FALSE, TRUE
        FROM employee_hr_tasks t
        JOIN company_module_switches ms ON ms.id = t.module_switch_id AND ms.company_id = t.company_id
        WHERE #{clauses.join(' AND ')}
      SQL
      *values
    ])
  end

  def initialize(user:, params: {})
    @user = User.find(user.id)
    @params = params
    if params[:owner_party].present? && !HrTaskCatalog::OWNER_PARTIES.include?(params[:owner_party])
      raise ArgumentError, "Invalid owner party"
    end
    if params[:due].present? && !DUE_FILTERS.include?(params[:due])
      raise ArgumentError, "Invalid due filter"
    end
  end

  def page
    per_page = @params[:per_page].to_i.clamp(1, 100)
    per_page = 25 unless @params[:per_page].to_i.positive?
    cursor = decode_cursor
    snapshot = cursor ? Time.iso8601(cursor.fetch("snapshot")) : Time.current
    today = PayrollBusinessClock.date_for(snapshot)
    week_end = today + DUE_WINDOW_DAYS

    company_ids = scoped_company_ids
    if company_ids.empty?
      return {
        data: [],
        groups: [],
        counts: { overdue: 0, due_this_week: 0, waiting_on_client: 0 },
        meta: { next_cursor: nil, per_page: per_page, as_of: today.iso8601 }
      }
    end

    counts = count_summary(company_ids, snapshot: snapshot, today: today, week_end: week_end)
    tasks = fetch_page_tasks(company_ids, snapshot: snapshot, today: today, week_end: week_end, cursor: cursor, per_page: per_page)
    more = tasks.size > per_page
    tasks = tasks.first(per_page)
    last = tasks.last
    next_cursor = if more
      verifier.generate(
        {
          snapshot: snapshot.iso8601(6),
          company_name: last.read_attribute("company_name_sort"),
          company_id: last.company_id,
          due_on: last.due_on.iso8601,
          id: last.id
        },
        purpose: cursor_purpose,
        expires_in: 1.hour
      )
    end

    serialized = tasks.map { |task| serialize(task, today) }
    page_company_ids = serialized.map { |item| item[:company_id] }.uniq
    group_counts = group_count_summary(page_company_ids, snapshot: snapshot, today: today, week_end: week_end)

    {
      data: serialized,
      groups: build_groups(serialized, group_counts),
      counts: counts,
      meta: { next_cursor: next_cursor, per_page: per_page, as_of: today.iso8601 }
    }
  rescue ActiveSupport::MessageVerifier::InvalidSignature, KeyError, ArgumentError, Date::Error => error
    raise ArgumentError, "Invalid queue cursor" if @params[:cursor].present?

    raise error
  end

  private

  def scoped_company_ids
    return [] unless @user.payroll_access_allowed? && StaffRolePolicy.allowed?(@user, :payroll_operations)

    base = ClientInboxQuery.new(user: @user).companies
    if @params[:company_id].present?
      raw_company_id = @params[:company_id].to_s
      return [] unless raw_company_id.match?(/\A[1-9]\d{0,18}\z/)

      base = base.where(id: raw_company_id.to_i)
    end

    self.class.enabled_company_ids(base)
  end

  def eligible_scope(company_ids, snapshot:, week_end:, owner_party: nil, due: nil, today: nil)
    scope = EmployeeHrTask
      .joins(OPEN_SWITCH_JOIN)
      .where(company_id: company_ids, status: "open")
      .where("ms.turned_off_at IS NULL")
      .where.not(due_on: nil)
      .where("employee_hr_tasks.due_on <= ?", week_end)
      .where("employee_hr_tasks.created_at <= ?", snapshot)
      .where(NON_HIRE_COMPLIANCE_GUARD_SQL, HrComplianceTasks::TASK_KEYS)
    scope = scope.where(owner_party: owner_party) if owner_party.present?
    scope = scope.where("employee_hr_tasks.due_on < ?", today) if due == "overdue"
    scope = scope.where(due_on: today..week_end) if due == "due_this_week"
    scope
  end

  def count_summary(company_ids, snapshot:, today:, week_end:)
    row = eligible_scope(company_ids, snapshot: snapshot, week_end: week_end)
      .pick(
        Arel.sql(sanitize("COUNT(*) FILTER (WHERE employee_hr_tasks.due_on < ?)", today)),
        Arel.sql(sanitize("COUNT(*) FILTER (WHERE employee_hr_tasks.due_on >= ? AND employee_hr_tasks.due_on <= ?)", today, week_end)),
        Arel.sql("COUNT(*) FILTER (WHERE employee_hr_tasks.owner_party = 'client')")
      )
    {
      overdue: row[0].to_i,
      due_this_week: row[1].to_i,
      waiting_on_client: row[2].to_i
    }
  end

  def group_count_summary(company_ids, snapshot:, today:, week_end:)
    return {} if company_ids.empty?

    rows = eligible_scope(
      company_ids,
      snapshot: snapshot,
      week_end: week_end,
      owner_party: @params[:owner_party],
      due: @params[:due],
      today: today
    ).group(:company_id).pluck(
      :company_id,
      Arel.sql(sanitize("COUNT(*) FILTER (WHERE employee_hr_tasks.due_on < ?)", today)),
      Arel.sql(sanitize("COUNT(*) FILTER (WHERE employee_hr_tasks.due_on >= ? AND employee_hr_tasks.due_on <= ?)", today, week_end)),
      Arel.sql("COUNT(*) FILTER (WHERE employee_hr_tasks.owner_party = 'client')")
    )
    rows.each_with_object({}) do |(company_id, overdue, due_this_week, waiting_on_client), counts|
      counts[company_id.to_i] = {
        overdue_count: overdue.to_i,
        due_this_week_count: due_this_week.to_i,
        waiting_on_client_count: waiting_on_client.to_i
      }
    end
  end

  def fetch_page_tasks(company_ids, snapshot:, today:, week_end:, cursor:, per_page:)
    scope = eligible_scope(
      company_ids,
      snapshot: snapshot,
      week_end: week_end,
      owner_party: @params[:owner_party],
      due: @params[:due],
      today: today
    )
      .joins("JOIN companies c ON c.id = employee_hr_tasks.company_id")
      .includes(:company, :employee)
      .select("employee_hr_tasks.*, LOWER(c.name) AS company_name_sort")

    if cursor
      scope = scope.where(
        "(LOWER(c.name), c.id, employee_hr_tasks.due_on, employee_hr_tasks.id) > (?, ?, ?, ?)",
        cursor.fetch("company_name"),
        cursor.fetch("company_id").to_i,
        Date.iso8601(cursor.fetch("due_on")),
        cursor.fetch("id").to_i
      )
    end

    scope
      .order(Arel.sql("LOWER(c.name) ASC, c.id ASC, employee_hr_tasks.due_on ASC, employee_hr_tasks.id ASC"))
      .limit(per_page + 1)
      .to_a
  end

  def serialize(task, today)
    bucket = self.class.due_bucket(task.due_on, today)
    definition = HrTaskCatalog.fetch(task.task_key)
    {
      id: task.id,
      company_id: task.company_id,
      company_name: task.company.name,
      employee_id: task.employee_id,
      employee_name: task.employee.full_name,
      task_key: task.task_key,
      label: definition.label,
      lifecycle_kind: task.lifecycle_kind,
      owner_party: task.owner_party,
      owner_label: self.class.owner_label(task.owner_party),
      due_on: task.due_on.iso8601,
      due_basis: task.due_basis,
      due_bucket: bucket,
      due_label: self.class.due_label(bucket),
      updated_at: task.updated_at
    }
  end

  def build_groups(serialized_rows, group_counts)
    groups = []
    by_company = {}
    serialized_rows.each do |item|
      group = by_company[item[:company_id]]
      unless group
        totals = group_counts.fetch(item[:company_id], { overdue_count: 0, due_this_week_count: 0, waiting_on_client_count: 0 })
        group = {
          company_id: item[:company_id],
          company_name: item[:company_name],
          **totals,
          tasks: []
        }
        by_company[item[:company_id]] = group
        groups << group
      end
      group[:tasks] << item
    end
    groups
  end

  def decode_cursor
    verifier.verify(@params[:cursor], purpose: cursor_purpose) if @params[:cursor].present?
  end

  def cursor_purpose
    [ "firm-hr-task-queue", @user.id, @params[:company_id], @params[:owner_party], @params[:due] ].join(":")
  end

  def verifier
    Rails.application.message_verifier("firm-hr-task-queue")
  end

  def sanitize(sql, *values)
    ApplicationRecord.sanitize_sql_array([ sql, *values ])
  end
end
