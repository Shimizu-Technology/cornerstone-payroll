# frozen_string_literal: true

class RecordActivityQuery
  class RecordNotFoundError < StandardError; end

  RECORD_TYPES = {
    "companies" => { model: Company, audit_aliases: %w[Company companies test_workspace migration_rehearsal training_replay] },
    "employees" => {
      model: Employee,
      audit_aliases: %w[Employee employees client_employees]
    },
    "pay_periods" => {
      model: PayPeriod,
      audit_aliases: %w[PayPeriod pay_period payperiod pay_periods],
      pay_run_feed: true
    }
  }.freeze
  # A worker's own W-4 and W-9 events, recorded against the signature, review
  # or election rather than the employee: their feed lists them too.
  W9_FORM_ACTIONS = %w[
    employee_w9#signed employee_w9#applied employee_w9#applied_for_exception employee_w9#invalid
  ].freeze
  EMPLOYEE_FORM_ACTIONS = (%w[
    employee_w4#signed employee_w4#submitted employee_w4#applied employee_w4#invalid
  ] + W9_FORM_ACTIONS).freeze
  # Rows the run's feed leaves out unless asked: editor data the report panel
  # loads before a document is made (the document itself is listed), and
  # workers or clients opening a pay stub.
  HIDDEN_DETAIL_ACTIONS = %w[
    reports#transmittal_preview reports#check_signoff_preview
    worker_statement#viewed worker_statement#pdf_downloaded client_pay_stubs#download
  ].freeze
  # Client-wide check settings share the "checks" record type but no run.
  COMPANY_CHECK_ACTIONS = %w[
    checks#update_check_settings checks#test_check_pdf checks#alignment_test_pdf checks#update_next_check_number
  ].freeze
  # Older rows name the run only through one of its own records.
  RUN_CHILD_RECORDS = {
    "payroll_items" => %w[payroll_items checks PayrollItem],
    "check_print_runs" => %w[check_print_runs],
    "check_print_generations" => %w[check_print_generations],
    "payroll_review_packages" => %w[PayrollReviewPackage],
    "non_employee_checks" => %w[non_employee_checks NonEmployeeCheck]
  }.freeze

  def initialize(record_type:, record_id:, company_id:, include_hidden_details: false)
    @record_type = record_type.to_s
    @record_id = record_id
    @company_id = company_id
    @include_hidden_details = include_hidden_details
  end

  def record
    return @record if defined?(@record)

    definition = RECORD_TYPES[record_type]
    raise RecordNotFoundError unless definition

    scope = definition.fetch(:model).where(id: record_id)
    scope = record_type == "companies" ? scope.where(id: company_id) : scope.where(company_id: company_id)
    @record = scope.first || raise(RecordNotFoundError)
  end

  def call
    definition = RECORD_TYPES[record_type]
    raise RecordNotFoundError unless definition

    logs = AuditLog.where(company_id: company_id)
    own = logs.where(record_id: record.id, record_type: definition.fetch(:audit_aliases))
    if record_type == "employees"
      forms = logs.where(action: EMPLOYEE_FORM_ACTIONS).where("audit_logs.metadata ->> 'employee_id' = ?", record.id.to_s)
      return own.or(forms).where.not(id: quarantined_w9_log_ids(logs))
    end
    return own unless definition[:pay_run_feed]

    logs = logs.where(id: pay_run_log_ids)
    include_hidden_details ? logs : logs.where.not(action: HIDDEN_DETAIL_ACTIONS)
  end

  # A W-9 under quarantine was signed by someone who may not be the worker:
  # its events stay in the audit log but leave the worker's own feed.
  def quarantined_w9_log_ids(logs)
    pairs = EmployeeW9ReviewRequest.quarantined.where(company_id: company_id, employee_id: record.id)
      .pluck(:id, :employee_w9_submission_id)
    return AuditLog.none.select(:id) if pairs.empty?

    review_ids = pairs.map(&:first)
    submission_ids = pairs.filter_map(&:last)
    tied = logs.where(record_type: "EmployeeW9ReviewRequest", record_id: review_ids)
    tied = tied.or(logs.where(record_type: "EmployeeW9Submission", record_id: submission_ids)) if submission_ids.any?
    tied = tied.or(logs.where("audit_logs.metadata ->> 'review_request_id' IN (?)", review_ids.map(&:to_s)))
    tied = tied.or(logs.where("audit_logs.metadata ->> 'submission_id' IN (?)", submission_ids.map(&:to_s))) if submission_ids.any?
    tied.where(action: W9_FORM_ACTIONS).select(:id)
  end

  def hidden_detail_count
    return 0 if include_hidden_details || !RECORD_TYPES.dig(record_type, :pay_run_feed)

    AuditLog.where(id: pay_run_log_ids, action: HIDDEN_DETAIL_ACTIONS).count
  end

  private

  attr_reader :record_type, :record_id, :company_id, :include_hidden_details

  # Everything done inside one pay run. Each arm
  # can use its own index: new rows carry metadata.pay_period_id (or, for a
  # file of several runs' checks, each run's id), older rows
  # are found through the run's own items, imports, packages and revisions.
  # The UNION stays in the database as a subquery, so a long run never sends
  # a large list of IDs back and forth.
  def pay_run_log_ids
    AuditLog.unscoped.from(Arel.sql("(#{pay_run_log_ids_sql}) AS audit_logs")).select(:id)
  end

  def pay_run_log_ids_sql
    @pay_run_log_ids_sql ||= begin
      child_arms = RUN_CHILD_RECORDS.map do |table, record_types|
        excluded = case table
        when "payroll_items" then "AND audit_logs.action NOT IN (:company_check_actions)"
        # A non-employee check can move to another run, but a file of it stays
        # with the run it was drawn from (metadata.pay_period_id, above).
        when "non_employee_checks" then "AND audit_logs.action NOT IN (:moved_file_actions)"
        end
        <<~SQL
          SELECT audit_logs.id FROM audit_logs
          JOIN #{table} ON #{table}.id = audit_logs.record_id AND #{table}.pay_period_id = :record_id
          WHERE audit_logs.company_id = :company_id
            AND audit_logs.record_type IN (#{record_types.map { |type| AuditLog.connection.quote(type) }.join(', ')}) #{excluded}
        SQL
      end
      sql = ([ <<~SQL ] + child_arms).join(" UNION ")
        SELECT id FROM audit_logs
        WHERE company_id = :company_id AND record_type IN (:record_aliases) AND record_id = :record_id
        UNION
        SELECT id FROM audit_logs WHERE company_id = :company_id AND (metadata ->> 'pay_period_id') = :metadata_record_id
        UNION
        SELECT id FROM audit_logs WHERE company_id = :company_id AND record_type = 'payroll_imports' AND record_id = :record_id
        UNION
        SELECT id FROM audit_logs WHERE company_id = :company_id AND action = 'non_employee_checks#batch_pdf'
          AND jsonb_exists(metadata -> '#{PrintHistory::CHECKS_BY_RUN}', :metadata_record_id)
      SQL
      AuditLog.sanitize_sql_array([
        sql.squish,
        { company_id: company_id, record_aliases: RECORD_TYPES.dig(record_type, :audit_aliases),
          company_check_actions: COMPANY_CHECK_ACTIONS, moved_file_actions: PrintHistory::NON_EMPLOYEE_CHECK_ACTIONS,
          record_id: record.id, metadata_record_id: record.id.to_s }
      ])
    end
  end
end
