# frozen_string_literal: true

require "csv"

# Reads approvals, exceptions and acknowledgments from their source records.
class OverridesReport
  PAGE_SIZE = 25
  TYPES = {
    payday: "Payday exception",
    wage_warning: "Wage warning review",
    deposit_schedule: "Single-person deposit confirmation",
    readiness: "Employee readiness override",
    admin: "Admin override",
    client_approval: "Payroll approval on behalf of client",
    withholding: "Guam income tax override",
    intake_exception: "Employee intake exception",
    aire_cutoff: "AIRE time lock exception",
    payroll_reopened: "Payroll approval withdrawn",
    verification: "Unverified employee change acknowledged",
    year_end: "Year-end warning acknowledged",
    daily_time: "Time record exception",
    payroll_intake: "Payroll import override",
    historical_cutover: "Historical import exception",
    deposit_line12: "Prior-quarter Form 941 amount",
    document_waiver: "Employee document waived",
    payroll_input: "Manual payroll amount override",
    aire_rounding: "AIRE historical rounding review",
    file_request: "Outstanding file request acknowledged"
  }.freeze
  STATUSES = {
    active: "Still in effect", expired: "Expired", needs_review: "Needs second look",
    reviewed: "Second look complete", scheduled: "Scheduled", recorded: "Recorded",
    superseded: "Superseded", revoked: "Revoked"
  }.freeze
  AUDIT_ACTIONS = {
    wage_warning: [ PayrollWageWarnings::REVIEW_ACTION ],
    withholding: [ "payroll_item#fit_override" ],
    intake_exception: %w[employee_intake_exception#create employee_intake_exception#review],
    payroll_reopened: [ "pay_periods#unapprove" ]
  }.freeze
  WAGE_LABELS = {
    "late_payday" => "Late payday", "minimum_wage" => "Minimum wage", "minimum_wage_unchecked" => "Minimum wage could not be checked"
  }.freeze
  PAYROLL_INPUTS = {
    "salary_override" => "Salary for this pay run", "additional_withholding_override" => "Additional withholding for this pay run"
  }.freeze
  ADMIN_LABELS = {
    "reopen_unpaid" => "Unpaid payroll reopened", "void_pay_period" => "Payroll run voided",
    "complete_rollback_review" => "Payroll rollback reviewed", "employee_app_switch" => "Employee app access changed",
    "employee_app_early_access_set" => "Employee app early access granted",
    "employee_app_early_access_end" => "Employee app early access ended",
    "employee_app_demo_stop" => "Employee app demo stopped",
    "employee_readiness_override#revoke" => "Employee readiness override revoked",
    "employee_readiness_gate#clear" => "Employee readiness gate cleared",
    "aire_lock_reopen" => "Time tracking lock reopened"
  }.freeze

  class FilterError < StandardError; end

  DEFAULT_DAYS = 90
  EXPORT_BATCH_SIZE = 500
  RESTRICTED = "Restricted — ask an admin"
  SSN_PATTERN = /(?<![0-9])[0-9]{3}[- ]?[0-9]{2}[- ]?[0-9]{4}(?![0-9])/
  Source = Data.define(:scope, :sort_columns, :extra, :render)

  attr_reader :companies, :filters

  def initialize(companies:, filters:, audit_access:)
    @today = PayrollBusinessClock.today
    @now = Time.current
    @type = filters[:type].presence
    @status = filters[:status].presence
    @through = parse_date(filters[:through]) || @today
    @from = parse_date(filters[:from]) || @through - (DEFAULT_DAYS - 1)
    company_id = filters[:company_id].presence
    include_test = filters[:include_test_workspaces].to_s == "true"

    raise FilterError, "Choose a valid client." if company_id && !company_id.to_s.match?(/\A[1-9][0-9]{0,18}\z/)
    raise FilterError, "The start date must be on or before the end date." if @from > @through
    raise FilterError, "Choose a date range of at most two years." if @through >= @from.advance(years: 2)
    raise FilterError, "Choose a valid override type." if @type && TYPES.keys.none? { |key| key.to_s == @type }
    raise FilterError, "Choose a valid status." if @status && STATUSES.keys.none? { |key| key.to_s == @status }

    @companies = companies.reject { |company| company.contained? && !include_test }.index_by(&:id)
    @company_ids = company_id ? [ company_id.to_i ] & @companies.keys : @companies.keys
    @audit_access = audit_access
    @filters = { company_id: company_id, type: @type, status: @status, from: @from.iso8601,
      through: @through.iso8601, include_test_workspaces: include_test }.compact
    zone = ActiveSupport::TimeZone["Guam"]
    @start_at = zone.local(@from.year, @from.month, @from.day).utc
    next_day = @through.next_day
    @end_at = zone.local(next_day.year, next_day.month, next_day.day).utc
  end

  def page(number)
    number = [ number.to_s.to_i, 1 ].max
    offset = (number - 1) * PAGE_SIZE
    total = sources.sum { |source| source.scope.count(:all) }
    rows = offset < total ? read_rows(offset + PAGE_SIZE).slice(offset, PAGE_SIZE) || [] : []
    { rows: rows, page: number, per_page: PAGE_SIZE, total: total, from: @filters[:from], through: @filters[:through] }
  end

  def csv
    count = 0
    data = CSV.generate do |output|
      output << [ "Client", "Type", "What changed", "Who", "When (ChST)", "Reason", "Expires", "Status", "Second reviewer", "Second review (ChST)", "Record" ]
      cursor = nil
      loop do
        rows = read_rows(EXPORT_BATCH_SIZE, before: cursor).first(EXPORT_BATCH_SIZE)
        break if rows.empty?

        rows.each do |row|
          values = [ row[:client], TYPES.fetch(row[:type]), row[:description], row[:actor], row[:occurred_at],
            row[:reason], row[:expires_on], STATUSES.fetch(row[:status]), row[:second_reviewer], row[:second_reviewed_at], row[:path] ]
          output << values.map { |value| value.to_s.match?(/\A[[:space:]]*[=+\-@]|\A[\t\r\n]/) ? "'#{value}" : value }
        end
        count += rows.length
        break if rows.length < EXPORT_BATCH_SIZE

        cursor = sort_key(rows.last)
      end
    end
    [ data, count ]
  end

  private

  def sources
    @sources ||= TYPES.keys.filter_map { |type| send(type) if @type.nil? || @type == type.to_s }
  end

  def read_rows(limit, before: nil)
    sources.flat_map do |source|
      # The type is constant within each source. Include it in the cursor so
      # equal timestamps remain stable across types and expanded JSON rows.
      sort_columns = source.sort_columns
      scope = source.scope
      scope = scope.where("(#{sort_columns.join(', ')}) < (?, ?, ?, ?)", *before) if before
      order = sort_columns.values_at(0, 2, 3).map { |column| "#{column} DESC" }.join(", ")
      scope.select("#{scope.table_name}.*", *source.extra).order(Arel.sql(order)).limit(limit).map(&source.render)
    end.sort_by { |row| sort_key(row) }.reverse
  end

  def sort_key(row)
    type, record_id, subkey = row.fetch(:id).split(":", 3)
    [ row.fetch(:occurred_at), type, record_id.to_i, subkey.to_s ]
  end

  def parse_date(value)
    return if value.blank?
    return Date.iso8601(value) if value.is_a?(String) && value.match?(/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/)

    raise FilterError, "Enter dates in YYYY-MM-DD format."
  rescue Date::Error
    raise FilterError, "Enter valid dates."
  end

  def source(model)
    model.where(company_id: @company_ids)
  end

  # Build one relation per adapter. Date, status, and any JSON expansion are
  # applied before counting and before fetching ordered rows.
  def select_rows(type, scope, at: nil, status: "'recorded'", subkey: "''", extra: [], &describe)
    table = scope.table_name
    at ||= "#{table}.created_at"
    scope = scope.where("#{at} >= ? AND #{at} < ?", @start_at, @end_at)
    scope = scope.where("(#{status}) = ?", @status) if @status
    sort_columns = [ at, "'#{type}'::text COLLATE \"C\"", "#{table}.id", "(#{subkey})::text COLLATE \"C\"" ]
    fields = [ "#{at} AS report_occurred_at", "(#{status}) AS report_status", "(#{subkey})::text AS report_subkey", *extra ]
    render = ->(record) { entry(record, type, **describe.call(record)) }
    Source.new(scope:, sort_columns:, extra: fields, render:)
  end

  def entry(record, type, description:, actor:, reason:, path:, expires_on: nil, **details)
    subkey = record.report_subkey.presence
    { id: [ type, record.id, subkey ].compact.join(":"), client: @companies.fetch(record.company_id).name,
      company_id: record.company_id, type: type, description: description, actor: actor,
      reason: reason&.to_s&.gsub(SSN_PATTERN, "[redacted]"), path: path, status: record.report_status.to_sym, expires_on: expires_on,
      occurred_at: record.report_occurred_at.in_time_zone("Guam"), **details }
  end

  def pay_run(company_id, id)
    "/companies/#{company_id}/pay-runs/#{id}"
  end

  def employee(company_id, id)
    "/companies/#{company_id}/employees/#{id}"
  end

  def audit_path(record, subject_type: record.record_type, subject_id: record.record_id)
    return unless @audit_access

    "/companies/#{record.company_id}/audit-logs?#{ { company_id: record.company_id, record_type: subject_type, record_id: subject_id }.to_query }"
  end

  def admin_reason(record)
    @audit_access ? record.reason : RESTRICTED
  end

  def payday
    scope = source(CompanyPaySchedule).where(pay_date_rule: "days_after_period_end")
      .where("pay_date_offset_days > ?", CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS).preload(:confirmed_by)
    today = CompanyPaySchedule.lease_connection.quote(@today)
    status = <<~SQL.squish
      CASE WHEN LEAST(payday_exception_ends_on, ends_on) < #{today} THEN
        CASE WHEN payday_exception_ends_on = LEAST(payday_exception_ends_on, ends_on) THEN 'expired' ELSE 'superseded' END
      WHEN effective_on > #{today} THEN 'scheduled' ELSE 'active' END
    SQL
    select_rows(:payday, scope, at: "COALESCE(confirmed_at, company_pay_schedules.created_at)", status: status) do |record|
      path = if record.ends_on && record.ends_on < @today
        audit_path(record, subject_type: "company_pay_schedules", subject_id: record.id)
      else
        "/companies/#{record.company_id}/pay-schedule-settings"
      end
      { description: "Payday #{record.pay_date_offset_days} days after period end, from #{record.effective_on}",
        actor: record.confirmed_by&.name, reason: record.payday_exception_reason, expires_on: record.payday_exception_ends_on, path: path }
    end
  end

  def deposit_confirmations
    source(FederalDepositScheduleDetermination).joins(<<~SQL.squish)
      CROSS JOIN LATERAL jsonb_array_elements(confirmation_history) WITH ORDINALITY AS confirmation(snapshot, ordinal)
    SQL
      .where("confirmation.snapshot->>'event' IS DISTINCT FROM 'second_review'")
  end

  def current_confirmation_sql
    <<~SQL.squish
      federal_deposit_schedule_determinations.reviewed_at IS NOT NULL
      AND federal_deposit_schedule_determinations.reviewed_by_id IS NOT NULL
      AND federal_deposit_schedule_determinations.schedule IS NOT NULL
      AND NULLIF(BTRIM(prior_year_trigger_source), '') IS NOT NULL
      AND CASE WHEN prior_year_no_trigger THEN prior_year_trigger_on IS NULL
        ELSE EXTRACT(YEAR FROM prior_year_trigger_on) = tax_year - 1 END
      AND NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(confirmation_history) WITH ORDINALITY AS later(snapshot, ordinal)
        WHERE later.ordinal > confirmation.ordinal AND later.snapshot->>'event' IS DISTINCT FROM 'second_review'
      )
    SQL
  end

  def deposit_evidence_path(record)
    "/companies/#{record.company_id}/reports?report=quarterly-compliance-packet&year=#{record.tax_year}&deposit_evidence=1"
  end

  def deposit_schedule
    scope = deposit_confirmations.where("confirmation_history @> ?", '[{"single_person_override":true}]')
      .where("confirmation.snapshot->'single_person_override' = 'true'::jsonb").joins(<<~SQL.squish)
        LEFT JOIN federal_deposit_schedule_second_reviews second_review ON
          second_review.company_id = federal_deposit_schedule_determinations.company_id
          AND second_review.determination_id = federal_deposit_schedule_determinations.id
          AND second_review.confirmation_index = confirmation.ordinal - 1
        LEFT JOIN LATERAL (
          SELECT event FROM jsonb_array_elements(confirmation_history) AS events(event)
          WHERE event->>'event' = 'second_review' AND (event->>'confirmation_index')::bigint = confirmation.ordinal - 1
          LIMIT 1
        ) legacy_review ON second_review.id IS NULL
      SQL
    status = "CASE WHEN second_review.id IS NOT NULL OR legacy_review.event IS NOT NULL THEN 'reviewed' " \
      "WHEN #{current_confirmation_sql} THEN 'needs_review' ELSE 'superseded' END"
    select_rows(:deposit_schedule, scope, at: "(confirmation.snapshot->>'reviewed_at')::timestamptz AT TIME ZONE 'UTC'",
      status: status, subkey: "confirmation.ordinal - 1", extra: [
        "confirmation.snapshot AS report_snapshot",
        "COALESCE(second_review.reviewer_name, legacy_review.event->>'reviewed_by_name') AS report_reviewer",
        "COALESCE(second_review.reviewed_at, (legacy_review.event->>'reviewed_at')::timestamptz AT TIME ZONE 'UTC') AS report_reviewed_at"
      ]) do |record|
      snapshot = record.report_snapshot
      { description: "#{record.tax_year} federal deposit schedule (#{snapshot.fetch('schedule')})",
        actor: snapshot["reviewed_by_name"], reason: snapshot["override_reason"],
        second_reviewer: record.report_reviewer, second_reviewed_at: record.report_reviewed_at&.in_time_zone("Guam"),
        path: deposit_evidence_path(record) }
    end
  end

  def deposit_line12
    scope = deposit_confirmations.joins(<<~SQL.squish)
      CROSS JOIN LATERAL jsonb_each(confirmation.snapshot->'prior_quarter_overrides') AS evidence(quarter, value)
      LEFT JOIN users confirmation_actor ON confirmation_actor.id = (confirmation.snapshot->>'reviewed_by_id')::bigint
    SQL
    select_rows(:deposit_line12, scope, at: "(confirmation.snapshot->>'reviewed_at')::timestamptz AT TIME ZONE 'UTC'",
      status: "CASE WHEN #{current_confirmation_sql} THEN 'recorded' ELSE 'superseded' END",
      subkey: "(confirmation.ordinal - 1)::text || ':' || evidence.quarter", extra: [
        "evidence.quarter AS report_quarter", "evidence.value->>'source' AS report_reason",
        "COALESCE(confirmation.snapshot->>'reviewed_by_name', confirmation_actor.name) AS report_actor"
      ]) do |record|
      { description: "Filed line 12 for #{record.report_quarter.tr('_', ' ').upcase}", actor: record.report_actor,
        reason: record.report_reason, path: deposit_evidence_path(record) }
    end
  end

  def readiness
    scope = source(EmployeeReadinessOverride).left_joins(:pay_period).preload(:employee, :granted_by, :pay_period)
    today = EmployeeReadinessOverride.lease_connection.quote(@today)
    status = <<~SQL.squish
      CASE WHEN revoked_at IS NOT NULL THEN 'revoked' WHEN expires_on < #{today} THEN 'expired'
      WHEN pay_periods.status = 'committed' OR pay_periods.correction_status = 'voided' THEN 'recorded' ELSE 'active' END
    SQL
    select_rows(:readiness, scope, at: "granted_at", status: status) do |record|
      description = "#{record.employee.full_name} · #{record.default_w4_acknowledged? ? 'Missing W-4 and payroll setup' : 'Payroll setup'}"
      description += " · pay run ending #{record.pay_period.end_date}" if record.pay_period
      { description: description, actor: record.granted_by.name, reason: admin_reason(record),
        expires_on: record.expires_on, path: employee(record.company_id, record.employee_id) }
    end
  end

  def admin
    readiness_grants = source(EmployeeReadinessOverride).select(:admin_override_id)
    scope = source(AdminOverride).where.not(id: readiness_grants).where.not(action: "aire_cutoff_change").preload(:actor)
    select_rows(:admin, scope) do |record|
      description = ADMIN_LABELS.fetch(record.action) { record.action.tr("_#", " ").humanize }
      path = case record.subject_type
      when "PayPeriod" then pay_run(record.company_id, record.subject_id)
      when "Employee" then employee(record.company_id, record.subject_id)
      else audit_path(record, subject_type: record.subject_type, subject_id: record.subject_id)
      end
      { description: description, actor: record.actor.name, reason: admin_reason(record), path: path }
    end
  end

  def latest_id_sql(model, key)
    table = model.table_name
    <<~SQL.squish
      (SELECT latest.id FROM #{table} latest
       WHERE latest.company_id = #{table}.company_id AND latest.#{key} = #{table}.#{key}
       ORDER BY latest.created_at DESC, latest.id DESC LIMIT 1)
    SQL
  end

  def aire_cutoff
    scope = source(AirePayrollCutoffOverride).preload(:set_by)
    now = AirePayrollCutoffOverride.lease_connection.quote(@now)
    latest_id = latest_id_sql(AirePayrollCutoffOverride, :pay_period_id)
    status = <<~SQL.squish
      CASE WHEN action = 'reset' THEN 'recorded' WHEN id <> #{latest_id} THEN 'superseded'
      WHEN cutoff_at <= #{now} THEN 'recorded' ELSE 'active' END
    SQL
    select_rows(:aire_cutoff, scope, status: status) do |record|
      description = record.reset? ? "Restored the usual time lock" : "Time lock moved to #{record.cutoff_at.in_time_zone('Guam').strftime('%Y-%m-%d %H:%M')} ChST"
      reason = record.requested_via == "cornerstone_payroll" ? admin_reason(record) : record.reason
      { description: description, actor: record.set_by_name, reason: reason, path: pay_run(record.company_id, record.pay_period_id) }
    end
  end

  def client_approval
    scope = source(PayrollReviewPackage).where(approval_method: "cornerstone_override").preload(:approval_recorded_by)
    select_rows(:client_approval, scope, at: "COALESCE(approved_at, updated_at)",
      status: "CASE WHEN status = 'superseded' THEN 'superseded' ELSE 'recorded' END") do |record|
      { description: "Approved payroll revision #{record.revision}", actor: record.approval_recorded_by&.name,
        reason: record.override_reason, path: pay_run(record.company_id, record.pay_period_id) }
    end
  end

  def document_waiver
    scope = source(EmployeeDocumentRequirementEvent).where(to_status: "waived")
      .joins(:employee_document_requirement).preload(:actor, :employee, :employee_document_requirement)
    latest_id = latest_id_sql(EmployeeDocumentRequirementEvent, :employee_document_requirement_id)
    status = "CASE WHEN employee_document_requirements.status = 'waived' AND employee_document_requirement_events.id = #{latest_id} " \
      "THEN 'active' ELSE 'superseded' END"
    select_rows(:document_waiver, scope, status: status) do |record|
      { description: "#{record.employee.full_name} · #{record.employee_document_requirement.label}",
        actor: record.actor&.name, reason: record.note, path: employee(record.company_id, record.employee_id) }
    end
  end

  def payroll_input
    scope = source(AuditLog).where(action: %w[payroll_items#create payroll_items#update])
      .where("jsonb_exists_any(metadata->'changed_fields', ARRAY[?])", PAYROLL_INPUTS.keys)
    select_rows(:payroll_input, scope) do |log|
      names = Array(log.metadata["changed_fields"]).filter_map { |key| PAYROLL_INPUTS[key] }
      period_id = log.metadata["pay_period_id"]
      path = period_id && log.record_id ? "#{pay_run(log.company_id, period_id)}/payroll-items/#{log.record_id}" : audit_path(log)
      { description: [ *names, log.subject_name ].compact.join(" · "), actor: log.actor_name, reason: nil, path: path }
    end
  end

  def aire_rounding
    scope = source(AireHistoryReview).where.not(approved_at: nil).preload(:actor).joins(<<~SQL.squish)
      CROSS JOIN LATERAL jsonb_array_elements(approved_packet->'rounding_variance_acknowledgements') WITH ORDINALITY AS ack(value, ordinal)
    SQL
    select_rows(:aire_rounding, scope, at: "approved_at", subkey: "ack.ordinal - 1", extra: [ "ack.value->>'reason' AS report_reason" ]) do |record|
      { description: "Reviewed historical time rounding", actor: record.actor.name, reason: record.report_reason,
        path: "/companies/#{record.company_id}/aire-history-approval" }
    end
  end

  def file_request
    scope = source(AuditLog).where(action: "pay_periods#commit").where("metadata ? 'outstanding_file_requests'").joins(<<~SQL.squish)
      CROSS JOIN LATERAL jsonb_array_elements(metadata->'outstanding_file_requests') AS outstanding(value)
    SQL
    select_rows(:file_request, scope, subkey: "outstanding.value->>'id'") do |log|
      { description: "Payroll committed with an outstanding file request", actor: log.actor_name,
        reason: nil, path: pay_run(log.company_id, log.record_id) }
    end
  end

  def wage_warning
    audit_entries(:wage_warning) do |log|
      description = WAGE_LABELS.fetch(log.metadata["warning_code"], "Wage warning")
      [ description, pay_run(log.company_id, log.record_id) ]
    end
  end

  def withholding
    audit_entries(:withholding) do |log|
      period_id = log.metadata["pay_period_id"]
      description = [ "Guam income tax amount changed", log.subject_name ].compact.join(" · ")
      path = period_id ? "#{pay_run(log.company_id, period_id)}/payroll-items/#{log.record_id}" : audit_path(log)
      [ description, path ]
    end
  end

  def intake_exception
    audit_entries(:intake_exception) do |log|
      description = log.action.end_with?("#create") ? "Employee intake requirements deferred" : "Employee intake exception reviewed"
      [ description, employee(log.company_id, log.record_id) ]
    end
  end

  def payroll_reopened
    audit_entries(:payroll_reopened) { |log| [ "Approved payroll returned for changes", pay_run(log.company_id, log.record_id) ] }
  end

  def audit_entries(type)
    select_rows(type, source(AuditLog).where(action: AUDIT_ACTIONS.fetch(type))) do |log|
      description, path = yield log
      { description: description, actor: log.actor_name, reason: log.metadata["reason"], path: path }
    end
  end

  def verification
    scope = source(PayPeriodVerificationAcknowledgement).preload(:employee, :acknowledged_by)
    select_rows(:verification, scope, at: "acknowledged_at") do |record|
      { description: "Payroll committed with an unverified change for #{record.employee.full_name}",
        actor: record.acknowledged_by.name, reason: nil, path: pay_run(record.company_id, record.pay_period_id) }
    end
  end

  def year_end
    select_rows(:year_end, source(YearEndAcknowledgement), at: "acknowledged_at") do |record|
      { description: "#{record.tax_year} · #{record.warning_code.humanize}", actor: record.acknowledged_by_name,
        reason: record.note, path: "/companies/#{record.company_id}/year-end?year=#{record.tax_year}" }
    end
  end

  def daily_time
    records = source(DailyTimeRecord).excluding_native_clock
    scope = records.where.not(override_reason: [ nil, "" ]).or(records.where.not(exception_reason: [ nil, "" ])).preload(:employee)
    status = "CASE WHEN superseded_at IS NOT NULL THEN 'superseded' ELSE 'recorded' END"
    actor = <<~SQL.squish
      (SELECT actor_name FROM audit_logs WHERE audit_logs.company_id = daily_time_records.company_id
       AND record_type = 'employee_time_records'
       AND record_id = COALESCE(daily_time_records.supersedes_id, daily_time_records.id)
       AND action = CASE WHEN daily_time_records.supersedes_id IS NULL
         THEN 'employee_time_records#create' ELSE 'employee_time_records#update' END
       ORDER BY audit_logs.id DESC LIMIT 1)
    SQL
    select_rows(:daily_time, scope, status: status, extra: [ "#{actor} AS report_actor" ]) do |record|
      { description: "#{record.employee.full_name} · #{record.work_date}", actor: record.report_actor,
        reason: record.override_reason.presence || record.exception_reason, path: employee(record.company_id, record.employee_id) }
    end
  end

  def payroll_intake
    scope = source(PayrollIntakeRow).where.not(staff_overrides: {})
      .preload(:employee, :dispositioned_by, :applied_payroll_item, payroll_intake_session: :applied_by)
    select_rows(:payroll_intake, scope, at: "COALESCE(dispositioned_at, payroll_intake_rows.updated_at)") do |record|
      session = record.payroll_intake_session
      period_id = record.target_pay_period_id || record.applied_payroll_item&.pay_period_id || session.pay_period_id
      { description: "#{record.employee&.full_name || record.source_employee_name} · #{intake_changes(record.staff_overrides)}",
        actor: (record.dispositioned_by || session.applied_by)&.name, reason: record.disposition_reason, path: pay_run(record.company_id, period_id) }
    end
  end

  INTAKE_CHANGES = {
    "regular_hours" => "regular hours", "overtime_hours" => "overtime hours", "week1_hours" => "week 1 hours",
    "week2_hours" => "week 2 hours", "pto_hours" => "PTO hours", "holiday_hours" => "holiday hours",
    "reported_tips" => "reported tips", "week1_tips" => "week 1 tips", "week2_tips" => "week 2 tips",
    "tips_paid_out" => "tips already paid", "loan_deduction" => "loan deduction", "bonus" => "bonus"
  }.freeze
  INTAKE_MONEY = %w[reported_tips week1_tips week2_tips tips_paid_out loan_deduction bonus].freeze
  private_constant :INTAKE_CHANGES, :INTAKE_MONEY

  # What staff changed on one person's imported payroll, in words. The
  # imported figure isn't kept once the payroll is saved, so only the value
  # staff set is named.
  def intake_changes(overrides)
    set = INTAKE_CHANGES.filter_map do |key, label|
      value = overrides[key]
      next if value.blank?

      number = BigDecimal(value.to_s, exception: false)
      shown = if number.nil? then value
      elsif INTAKE_MONEY.include?(key) then ActiveSupport::NumberHelper.number_to_currency(number)
      else number.to_s("F").delete_suffix(".0")
      end
      "#{label} to #{shown}"
    end
    return "imported payroll, set #{set.to_sentence}" if set.any?
    return "imported payroll, warnings accepted" if ActiveModel::Type::Boolean.new.cast(overrides["acknowledge_warnings"])

    "imported payroll, changed by staff"
  end

  def historical_cutover
    scope = source(HistoricalImportCutoverReview).where(status: "approved").where.not(approved_at: nil).preload(:approved_by).joins(<<~SQL.squish)
      CROSS JOIN LATERAL jsonb_each_text(exception_dispositions) AS disposition(code, reason)
    SQL
    select_rows(:historical_cutover, scope, at: "approved_at", subkey: "disposition.code",
      extra: [ "disposition.reason AS report_reason" ]) do |record|
      { description: "Historical payroll import · #{record.report_subkey.humanize}", actor: record.approved_by&.name,
        reason: record.report_reason, path: "/companies/#{record.company_id}/historical-payroll" }
    end
  end
end
