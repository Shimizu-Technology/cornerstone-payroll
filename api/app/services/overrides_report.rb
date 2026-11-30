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
    "employee_readiness_gate#clear" => "Employee readiness gate cleared"
  }.freeze

  attr_reader :companies

  def initialize(companies:, filters:)
    @companies = companies.index_by(&:id)
    @company_ids = filters[:company_id].presence ? [ Integer(filters[:company_id], 10) ] & @companies.keys : @companies.keys
    @type = filters[:type].presence
    @status = filters[:status].presence
    @from = parse_date(filters[:from])
    @through = parse_date(filters[:through])
    raise ArgumentError, "The start date must be on or before the end date." if @from && @through && @from > @through
    raise ArgumentError, "Choose a valid override type." if @type && TYPES.keys.none? { |key| key.to_s == @type }
    raise ArgumentError, "Choose a valid status." if @status && STATUSES.keys.none? { |key| key.to_s == @status }

    @today = PayrollBusinessClock.today
  end

  def page(number)
    number = [ number.to_i, 1 ].max
    total = rows.length
    { rows: rows.slice((number - 1) * PAGE_SIZE, PAGE_SIZE) || [], page: number, per_page: PAGE_SIZE, total: total }
  end

  def csv
    CSV.generate do |output|
      output << [ "Client", "Type", "What changed", "Who", "When (ChST)", "Reason", "Expires", "Status", "Second reviewer", "Second review (ChST)", "Record" ]
      rows.each do |row|
        values = [ row[:client], TYPES.fetch(row[:type]), row[:description], row[:actor], row[:occurred_at],
          row[:reason], row[:expires_on], STATUSES.fetch(row[:status]), row[:second_reviewer], row[:second_reviewed_at], row[:path] ]
        output << values.map { |value| value.to_s.match?(/\A[[:space:]]*[=+\-@]|\A[\t\r\n]/) ? "'#{value}" : value }
      end
    end
  end

  private

  def rows
    @rows ||= TYPES.keys.select { |type| @type.nil? || type.to_s == @type }.flat_map { |type| send(type) }.select do |row|
      date = row[:occurred_at].to_date
      (!@from || date >= @from) && (!@through || date <= @through) && (!@status || row[:status].to_s == @status)
    end.sort_by do |row|
      type, record_id, subkey = row[:id].split(":", 3)
      [ row[:occurred_at], type, record_id.to_i, subkey.to_s ]
    end.reverse
  end

  def parse_date(value)
    return if value.blank?
    return Date.iso8601(value) if value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    raise ArgumentError, "Enter dates in YYYY-MM-DD format."
  rescue Date::Error
    raise ArgumentError, "Enter valid dates."
  end

  def source(model, timestamp = :created_at)
    scope = model.where(company_id: @company_ids)
    return scope unless timestamp

    zone = ActiveSupport::TimeZone["Guam"]
    scope = scope.where(timestamp => zone.parse(@from.iso8601)..) if @from
    scope = scope.where(timestamp => ...zone.parse(@through.next_day.iso8601)) if @through
    scope
  end

  def entry(record, type, description:, actor:, reason:, path:, status: :recorded, expires_on: nil, at: record.created_at, key: record.id, **details)
    { id: "#{type}:#{key}", client: @companies.fetch(record.company_id).name, company_id: record.company_id, type: type,
      description: description, actor: actor, reason: reason, path: path, status: status, expires_on: expires_on,
      occurred_at: at.in_time_zone("Guam"), **details }
  end

  def pay_run(company_id, id)
    "/companies/#{company_id}/pay-runs/#{id}"
  end

  def employee(company_id, id)
    "/companies/#{company_id}/employees/#{id}"
  end

  def audit_path(record, subject_type: record.record_type, subject_id: record.record_id)
    "/companies/#{record.company_id}/audit-logs?#{ { company_id: record.company_id, record_type: subject_type, record_id: subject_id }.to_query }"
  end

  def payday
    source(CompanyPaySchedule, nil).where(pay_date_rule: "days_after_period_end")
      .where("pay_date_offset_days > ?", CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS).includes(:confirmed_by).map do |record|
      effective_end = [ record.payday_exception_ends_on, record.ends_on ].compact.min
      status = if effective_end && effective_end < @today
        record.payday_exception_ends_on == effective_end ? :expired : :superseded
      elsif record.effective_on > @today
        :scheduled
      else
        :active
      end
      path = if record.ends_on && record.ends_on < @today
        audit_path(record, subject_type: "company_pay_schedules", subject_id: record.id)
      else
        "/companies/#{record.company_id}/pay-schedule-settings"
      end
      entry(record, :payday, description: "Payday #{record.pay_date_offset_days} days after period end, from #{record.effective_on}",
        actor: record.confirmed_by&.name, reason: record.payday_exception_reason, at: record.confirmed_at || record.created_at,
        expires_on: record.payday_exception_ends_on, status: status, path: path)
    end
  end

  def deposit_schedule
    source(FederalDepositScheduleDetermination, nil)
      .where("confirmation_history @> ?", '[{"single_person_override":true}]').flat_map do |record|
      snapshots = record.confirmation_history
      reviews = snapshots.select { |event| event["event"] == "second_review" }.index_by { |event| event["confirmation_index"] }
      current_index = snapshots.rindex { |event| event["event"] != "second_review" } if record.confirmed?
      snapshots.each_with_index.filter_map do |snapshot, index|
        next unless snapshot["single_person_override"] == true

        review = reviews[index]
        status = if review
          :reviewed
        else
          index == current_index ? :needs_review : :superseded
        end
        entry(record, :deposit_schedule, description: "#{record.tax_year} federal deposit schedule (#{snapshot.fetch("schedule")})",
          actor: snapshot["reviewed_by_name"], reason: snapshot["override_reason"], status: status,
          at: Time.iso8601(snapshot.fetch("reviewed_at")), key: "#{record.id}:#{index}",
          second_reviewer: review&.fetch("reviewed_by_name"), second_reviewed_at: review && Time.iso8601(review.fetch("reviewed_at")).in_time_zone("Guam"),
          path: "/companies/#{record.company_id}/reports?report=quarterly-compliance-packet&year=#{record.tax_year}&deposit_evidence=1")
      end
    end
  end

  def deposit_line12
    source(FederalDepositScheduleDetermination, nil).where.not(confirmation_history: []).flat_map do |record|
      path = "/companies/#{record.company_id}/reports?report=quarterly-compliance-packet&year=#{record.tax_year}&deposit_evidence=1"
      snapshots = record.confirmation_history
      actor_names = User.where(id: snapshots.filter_map { |snapshot| snapshot["reviewed_by_id"] if snapshot["prior_quarter_overrides"].present? })
        .pluck(:id, :name).to_h
      snapshots.each_with_index.flat_map do |snapshot, index|
        snapshot["prior_quarter_overrides"].to_h.map do |quarter, evidence|
          entry(record, :deposit_line12, description: "Filed line 12 for #{quarter.tr('_', ' ').upcase}",
            actor: snapshot["reviewed_by_name"] || actor_names[snapshot["reviewed_by_id"]], reason: evidence["source"],
            at: Time.iso8601(snapshot.fetch("reviewed_at")), key: "#{record.id}:#{index}:#{quarter}", path: path)
        end
      end
    end
  end

  def readiness
    source(EmployeeReadinessOverride, :granted_at).includes(:employee, :granted_by, :pay_period).map do |record|
      status = if record.revoked_at
        :revoked
      elsif record.expires_on && record.expires_on < @today
        :expired
      elsif record.pay_period&.committed? || record.pay_period&.voided?
        :recorded
      else
        :active
      end
      description = "#{record.employee.full_name} · #{record.default_w4_acknowledged? ? 'Missing W-4 and payroll setup' : 'Payroll setup'}"
      description += " · pay run ending #{record.pay_period.end_date}" if record.pay_period
      entry(record, :readiness, description: description, actor: record.granted_by.name, reason: record.reason,
        at: record.granted_at, expires_on: record.expires_on, status: status, path: employee(record.company_id, record.employee_id))
    end
  end

  def admin
    readiness_grants = source(EmployeeReadinessOverride, nil).select(:admin_override_id)
    source(AdminOverride).where.not(id: readiness_grants).where.not(action: "aire_cutoff_change")
      .includes(:actor).map do |record|
      description = ADMIN_LABELS.fetch(record.action) { record.action.tr("_#", " ").humanize }
      path = case record.subject_type
      when "PayPeriod" then pay_run(record.company_id, record.subject_id)
      when "Employee" then employee(record.company_id, record.subject_id)
      else audit_path(record, subject_type: record.subject_type, subject_id: record.subject_id)
      end
      entry(record, :admin, description: description, actor: record.actor.name, reason: record.reason, path: path)
    end
  end

  def aire_cutoff
    latest_ids = source(AirePayrollCutoffOverride, nil).select("DISTINCT ON (pay_period_id) id")
      .order(:pay_period_id, created_at: :desc, id: :desc).pluck(:id).to_set
    source(AirePayrollCutoffOverride).includes(:set_by).map do |record|
      description = record.reset? ? "Restored the usual time lock" : "Time lock moved to #{record.cutoff_at.in_time_zone('Guam').strftime('%Y-%m-%d %H:%M')} ChST"
      status = if record.reset?
        :recorded
      elsif !latest_ids.include?(record.id)
        :superseded
      else
        record.cutoff_at <= Time.current ? :recorded : :active
      end
      entry(record, :aire_cutoff, description: description, actor: record.set_by_name, reason: record.reason,
        status: status, path: pay_run(record.company_id, record.pay_period_id))
    end
  end

  def client_approval
    source(PayrollReviewPackage, :approved_at).where(approval_method: "cornerstone_override")
      .includes(:approval_recorded_by).map do |record|
      entry(record, :client_approval, description: "Approved payroll revision #{record.revision}", actor: record.approval_recorded_by&.name,
        at: record.approved_at || record.updated_at, reason: record.override_reason, status: record.status == "superseded" ? :superseded : :recorded,
        path: pay_run(record.company_id, record.pay_period_id))
    end
  end

  def document_waiver
    latest_ids = source(EmployeeDocumentRequirementEvent, nil).select("DISTINCT ON (employee_document_requirement_id) id")
      .order(:employee_document_requirement_id, created_at: :desc, id: :desc).pluck(:id).to_set
    source(EmployeeDocumentRequirementEvent).where(to_status: "waived")
      .includes(:actor, :employee, :employee_document_requirement).map do |record|
      requirement = record.employee_document_requirement
      active = requirement.status == "waived" && latest_ids.include?(record.id)
      entry(record, :document_waiver, description: "#{record.employee.full_name} · #{requirement.label}",
        actor: record.actor&.name, reason: record.note, status: active ? :active : :superseded,
        path: employee(record.company_id, record.employee_id))
    end
  end

  def payroll_input
    source(AuditLog).where(action: %w[payroll_items#create payroll_items#update])
      .where("jsonb_exists_any(metadata->'changed_fields', ARRAY[?])", PAYROLL_INPUTS.keys).flat_map do |log|
      names = Array(log.metadata["changed_fields"]).filter_map { |key| PAYROLL_INPUTS[key] }
      period_id = log.metadata["pay_period_id"]
      path = period_id && log.record_id ? "#{pay_run(log.company_id, period_id)}/payroll-items/#{log.record_id}" : audit_path(log)
      [ entry(log, :payroll_input, description: [ *names, log.subject_name ].compact.join(" · "),
        actor: log.actor_name, reason: nil, path: path) ]
    end
  end

  def aire_rounding
    source(AireHistoryReview, :approved_at).where.not(approved_at: nil).includes(:actor).flat_map do |record|
      Array(record.approved_packet["rounding_variance_acknowledgements"]).each_with_index.map do |ack, index|
        entry(record, :aire_rounding, description: "Reviewed historical time rounding",
          actor: record.actor.name, reason: ack["reason"], at: record.approved_at,
          key: "#{record.id}:#{index}", path: "/companies/#{record.company_id}/aire-history-approval")
      end
    end
  end

  def file_request
    source(AuditLog).where(action: "pay_periods#commit").where("metadata ? 'outstanding_file_requests'").flat_map do |log|
      Array(log.metadata["outstanding_file_requests"]).map do |file_request|
        entry(log, :file_request, description: "Payroll committed with an outstanding file request",
          actor: log.actor_name, reason: nil, key: "#{log.id}:#{file_request.fetch("id")}",
          path: pay_run(log.company_id, log.record_id))
      end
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
    source(AuditLog).where(action: AUDIT_ACTIONS.fetch(type)).map do |log|
      description, path = yield log
      entry(log, type, description: description, actor: log.actor_name, reason: log.metadata["reason"], path: path)
    end
  end

  def verification
    source(PayPeriodVerificationAcknowledgement, :acknowledged_at).includes(:employee, :acknowledged_by).map do |record|
      entry(record, :verification, description: "Payroll committed with an unverified change for #{record.employee.full_name}",
        actor: record.acknowledged_by.name, reason: nil, at: record.acknowledged_at, path: pay_run(record.company_id, record.pay_period_id))
    end
  end

  def year_end
    source(YearEndAcknowledgement, :acknowledged_at).map do |record|
      entry(record, :year_end, description: "#{record.tax_year} · #{record.warning_code.humanize}", actor: record.acknowledged_by_name,
        reason: record.note, at: record.acknowledged_at, path: "/companies/#{record.company_id}/year-end?year=#{record.tax_year}")
    end
  end

  def daily_time
    records = source(DailyTimeRecord).where.not(override_reason: [ nil, "" ]).or(
      source(DailyTimeRecord).where.not(exception_reason: [ nil, "" ])
    ).includes(:employee).to_a
    actors = source(AuditLog, nil).where(action: %w[employee_time_records#create employee_time_records#update],
      record_id: records.flat_map { |record| [ record.id, record.supersedes_id ] }.compact)
      .order(:id).index_by { |log| [ log.company_id, log.action, log.record_id ] }
    records.map do |record|
      audit = if record.supersedes_id
        actors[[ record.company_id, "employee_time_records#update", record.supersedes_id ]]
      else
        actors[[ record.company_id, "employee_time_records#create", record.id ]]
      end
      entry(record, :daily_time, description: "#{record.employee.full_name} · #{record.work_date}", actor: audit&.actor_name,
        reason: record.override_reason.presence || record.exception_reason, status: record.superseded_at ? :superseded : :recorded,
        path: employee(record.company_id, record.employee_id))
    end
  end

  def payroll_intake
    source(PayrollIntakeRow, nil).where.not(staff_overrides: {})
      .includes(:dispositioned_by, :applied_payroll_item, payroll_intake_session: :applied_by).map do |record|
      session = record.payroll_intake_session
      period_id = record.target_pay_period_id || record.applied_payroll_item&.pay_period_id || session.pay_period_id
      entry(record, :payroll_intake, description: "Imported payroll row #{record.position} adjusted",
        actor: (record.dispositioned_by || session.applied_by)&.name, reason: record.disposition_reason,
        at: record.dispositioned_at || record.updated_at, path: pay_run(record.company_id, period_id))
    end
  end

  def historical_cutover
    source(HistoricalImportCutoverReview, nil).where.not(exception_dispositions: {}).includes(:approved_by, :verified_by).flat_map do |record|
      record.exception_dispositions.map do |code, disposition|
        entry(record, :historical_cutover, description: "Historical payroll import · #{code.humanize}",
          actor: (record.approved_by || record.verified_by)&.name, reason: disposition, at: record.approved_at || record.updated_at,
          key: "#{record.id}:#{code}", path: "/companies/#{record.company_id}/historical-payroll")
      end
    end
  end
end
