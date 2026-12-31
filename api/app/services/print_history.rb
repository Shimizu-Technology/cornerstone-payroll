# frozen_string_literal: true

# Who opened, saved or printed a pay run's files, and when, read from the
# activity log. A web page can't know whether paper came out: it knows a file
# was opened or saved, or that a print window was opened, and that is all this
# says. Rows from before the reason was recorded have no purpose.
#
# Each entry names the file, the person and the time. It never carries pay
# amounts or tax numbers.
class PrintHistory
  PURPOSES = %w[print save view].freeze
  # The response header naming a file's access record (see Auditable#offer_file_record).
  RECORD_HEADER = "X-File-Record"
  LIMIT = 100

  MADE_ACTION = "check_print_runs#generated"
  PACKAGE_ACTION = "check_print_runs#pdf"
  RECEIPT_ACTION = "payroll_run_receipt#pdf"
  CLIENT_ACTION = "client_pay_stubs#download"
  STUB_ACTIONS = %w[pay_stubs#batch_pdf pay_stubs#direct_deposit_stubs_pdf pay_stubs#download].freeze
  NON_EMPLOYEE_CHECK_ACTIONS = %w[
    non_employee_checks#check_pdf non_employee_checks#voucher_pdf non_employee_checks#batch_pdf
  ].freeze
  CHECK_ACTIONS = [ MADE_ACTION, PACKAGE_ACTION, "checks#show", "checks#batch_pdf", *NON_EMPLOYEE_CHECK_ACTIONS ].freeze
  # Files whose print or save from an open preview is recorded afterwards.
  # Year-end filing copies aren't here: their records prove which bytes were
  # sent, so nothing may write a second one.
  FILE_ACTIONS = [
    *(CHECK_ACTIONS - [ MADE_ACTION ]), *STUB_ACTIONS,
    "form500s#preview", "form500s#download", "payroll_final_records#pdf", "payroll_final_records#xlsx"
  ].freeze
  REPORT_RECORD_TYPE = "reports"
  DOCUMENT_CATEGORIES = %w[document_access export].freeze
  # Report rows that load a screen, not a file.
  SCREEN_REPORT_ACTIONS = %w[reports#transmittal_preview reports#check_signoff_preview].freeze
  # On a report's record when the server drew the report from the pay run it
  # names. Older records could name a run the report never used.
  RUN_DRAWN = "pay_period_rendered"
  # On a file with checks from several runs: each run's id and its check ids.
  CHECKS_BY_RUN = "checks_by_pay_run"
  # What a follow-up record repeats from the file's own record.
  FILE_METADATA = %w[
    pay_period_id package_number payroll_item_ids payroll_item_id non_employee_check_ids check_count people_count
    check_number employee_name payee report_key report_format report_target_key report_period_subject
  ].push(RUN_DRAWN, CHECKS_BY_RUN).freeze
  # Why a file was opened.
  # NULL: an older record that didn't say. Print checks asked for a download
  # only when someone chose Download, so those older rows did say "save".
  PURPOSE_SQL = <<~SQL.squish.freeze
    CASE WHEN audit_logs.action = '#{MADE_ACTION}' THEN 'made'
      WHEN audit_logs.metadata ->> 'purpose' IN ('#{PURPOSES.join("', '")}') THEN audit_logs.metadata ->> 'purpose'
      WHEN audit_logs.action = '#{PACKAGE_ACTION}' AND audit_logs.metadata ->> 'access_type' = 'download' THEN 'save' END
  SQL

  # The checks in a saved check file: ids and a count, not the manifest's amounts.
  def self.package_checks(run)
    ids = run.manifest.group_by { |entry| entry["source_type"] }.transform_values { |rows| rows.map { |row| row["source_id"] } }
    { payroll_item_ids: ids.fetch("payroll_item", []), non_employee_check_ids: ids.fetch("non_employee_check", []),
      check_count: run.manifest.size }
  end

  def self.follow_up?(log)
    return true if FILE_ACTIONS.include?(log.action)

    log.record_type == REPORT_RECORD_TYPE && log.action.start_with?("reports#") && DOCUMENT_CATEGORIES.include?(log.event_category) &&
      FilingFileDigest::AUDIT_ACTIONS.exclude?(log.action) && SCREEN_REPORT_ACTIONS.exclude?(log.action)
  end

  # Is this the person, in the sign-in, that the file was sent to? With Clerk's
  # "Sign in as", or a support view, several people share one login's user_id.
  def self.opened_by_current_actor?(log)
    return false unless log.view_as_grant_id == Current.view_as_grant&.id

    snapshot = (log.metadata || {})[ClerkSignInAs::METADATA_KEY]
    live = Current.clerk_sign_in_as
    return snapshot.nil? if live.nil?
    # Without an id for the person or the sign-in, nobody can be told apart.
    return false unless snapshot.is_a?(Hash) && live.claims.values_at("sub", "token_sid").any?

    keys = %w[iss sub sid token_sid]
    snapshot.values_at(*keys) == live.claims.values_at(*keys)
  end

  def initialize(pay_period:)
    @pay_period = pay_period
  end

  def call
    listed = files.newest_first.limit(LIMIT + 1).to_a
    summaries = { checks: latest(CHECK_ACTIONS), stubs: latest(STUB_ACTIONS) }
    @logs = listed + summaries.values.compact.flat_map { |summary| summary.values.grep(AuditLog) }
    {
      entries: listed.first(LIMIT).map { |log| entry(log) },
      more: listed.size > LIMIT,
      **summaries.transform_values { |summary| summary&.transform_values { |value| value.is_a?(AuditLog) ? entry(value) : value } },
      # Older files that can't be matched to a pay run are left out, so an
      # empty history doesn't claim nothing was printed.
      unmatched_older_files: unmatched_older_files?,
      voided_run_file: voided_run_file?
    }
  end

  # The legacy batch PDF has its own per-paycheck download events. Its audit
  # row names only the run, so it isn't used for a particular paycheck.
  def check_release_files(payroll_item_ids:, package_ids:)
    single_checks = named_logs.where(action: "checks#show")
      .where("(audit_logs.metadata ->> 'payroll_item_id') IN (?)", payroll_item_ids.map(&:to_s))
    packages = company_logs.where(action: PACKAGE_ACTION, record_type: "check_print_runs", record_id: package_ids)
      .where("(#{PURPOSE_SQL}) IN ('print', 'save')")
    with_file_purpose(single_checks.or(packages)).order(:created_at, :id)
  end

  def entry(log)
    {
      id: log.id,
      at: log.created_at,
      who: AuditLogPresenter.new(log, staff_view: true).person,
      by_client: log.actor_type == "client_user",
      # made: the check file was prepared. nil: an older record that didn't say why it was opened.
      purpose: log.file_purpose,
      group: group(log),
      file: file_name(log, log.metadata || {})
    }
  end

  private

  attr_reader :pay_period, :logs

  def company_logs = AuditLog.where(company_id: pay_period.company_id)

  # Rows whose record names this run: the run the server drew the file from.
  def named_logs = company_logs.where("(audit_logs.metadata ->> 'pay_period_id') = ?", pay_period.id.to_s)

  def report_logs
    named_logs.where(record_type: REPORT_RECORD_TYPE, event_category: DOCUMENT_CATEGORIES).where.not(action: SCREEN_REPORT_ACTIONS)
  end

  # Only the run recorded with the file counts, never the run its checks are
  # in now: a non-employee check can move to another run. A check package
  # can't move, so its own record is enough for older rows without a run.
  # OFFSET 0 makes Postgres find this run's rows first, through their indexes,
  # so looking for the newest never walks the client's whole log.
  def files
    packages = CheckPrintRun.where(company_id: pay_period.company_id, pay_period_id: pay_period.id).ids
    ours = named_logs.where(action: FILE_ACTIONS + [ MADE_ACTION, RECEIPT_ACTION, CLIENT_ACTION ])
      .or(company_logs.where(action: "non_employee_checks#batch_pdf")
        .where("jsonb_exists(audit_logs.metadata -> '#{CHECKS_BY_RUN}', ?)", pay_period.id.to_s))
      .or(company_logs.where(record_type: "check_print_runs", record_id: packages, action: [ MADE_ACTION, PACKAGE_ACTION ]))
      .or(report_logs.where("(audit_logs.metadata ->> '#{RUN_DRAWN}') = 'true'"))
    with_file_purpose(ours)
  end

  def with_file_purpose(scope)
    qualified = scope.select("audit_logs.*", "#{PURPOSE_SQL} AS file_purpose").offset(0)
    AuditLog.from(qualified, :audit_logs).includes(:user, :organization)
  end

  # The file someone last made, saved or printed in this group, with the
  # latest of each for that file. Each is looked up on its own, so any number
  # of newer files can't hide it. A client's download isn't staff printing.
  def latest(actions)
    group = files.where(action: actions).newest_first
    newest = group.where("file_purpose IN ('made', 'save', 'print')").first || group.first
    return unless newest

    same = same_file(group, newest)
    {
      made: same.where("file_purpose = 'made'").first,
      saved: same.where("file_purpose = 'save'").first,
      print: same.where("file_purpose = 'print'").first,
      opened: same.where("COALESCE(file_purpose, 'view') = 'view'").first,
      # An older opening may have been a print, and an older file left out may
      # have been this run's, so nothing can be ruled out.
      unsure: group.where("file_purpose IS NULL").exists? || unmatched_files?(actions)
    }
  end

  # A check package never changes. Any other file is drawn again each time
  # it's asked for, and a check can have a new number by then, so only what
  # was done with the same copy counts as the same file.
  def same_file(group, log)
    return group.where(record_type: log.record_type, record_id: log.record_id) if log.record_type == "check_print_runs"

    opened = (log.metadata || {})["opened_record_id"] || log.id
    group.where("audit_logs.id = :id OR (audit_logs.metadata ->> 'opened_record_id') = :text", id: opened, text: opened.to_s)
  end

  def group(log)
    return "checks" if CHECK_ACTIONS.include?(log.action)

    log.action.in?([ *STUB_ACTIONS, CLIENT_ACTION ]) ? "stubs" : "reports"
  end

  def file_name(log, details)
    case log.action
    when PACKAGE_ACTION, MADE_ACTION
      number = details["package_number"]
      "Checks file#{" ##{number}" if number}#{count_words(details['check_count'] || details['selected_count'], 'check')}"
    when "checks#show" then single_check(details["check_number"], details["employee_name"])
    when "checks#batch_pdf" then "All checks in one file"
    when "non_employee_checks#check_pdf" then single_check(details["check_number"], details["payee"])
    when "non_employee_checks#voucher_pdf" then "Payment voucher#{" for #{details['payee']}" if details['payee'].present?}"
    when "non_employee_checks#batch_pdf"
      ours = details.dig(CHECKS_BY_RUN, pay_period.id.to_s)
      "Non-employee checks file#{count_words(ours&.size || details['check_count'], 'check')}"
    when *STUB_ACTIONS, CLIENT_ACTION then stub_file(log, details)
    when "form500s#preview", "form500s#download" then "Form 500"
    when "payroll_final_records#pdf", "payroll_final_records#xlsx" then "Final payroll record"
    when RECEIPT_ACTION then "Payroll receipt"
    else AuditLogPresenter.new(log).file_report_name
    end
  end

  def single_check(number, payee)
    "Check#{" ##{number}" if number.present?}#{" for #{payee}" if payee.present?}"
  end

  def stub_file(log, details)
    ids = stub_ids(log)
    return "Pay stubs#{count_words(ids.size, 'person')}" if ids.many?

    name = details["employee_name"].presence || names_by_item_id[ids.first]
    name ? "Pay stub for #{name}" : "Pay stubs"
  end

  def count_words(count, word)
    count = count.to_i
    count.positive? ? " (#{count} #{count == 1 ? word : word.pluralize})" : ""
  end

  def stub_ids(log) = Array((log.metadata || {})["payroll_item_ids"]).presence || [ log.record_id ].compact

  def names_by_item_id
    @names_by_item_id ||= begin
      ids = logs.select { |log| group(log) == "stubs" }.flat_map { |log| stub_ids(log) }.uniq
      PayrollItem.where(id: ids, pay_period_id: pay_period.id).includes(:employee).to_h { |item| [ item.id, item.employee&.full_name ] }
    end
  end

  def unmatched_older_files?
    unmatched_files?(FILE_ACTIONS) || report_logs.where("(audit_logs.metadata ->> '#{RUN_DRAWN}') IS NULL").exists?
  end

  # Records that don't say which run their file was drawn from. Newer ones
  # always list their checks, so a check in no pay run isn't one of these.
  def unmatched_files?(actions)
    company_logs.where(action: actions - [ MADE_ACTION, PACKAGE_ACTION ])
      .where("audit_logs.created_at >= ?", pay_period.committed_at || pay_period.created_at)
      .where("(audit_logs.metadata ->> 'pay_period_id') IS NULL AND (audit_logs.metadata -> 'non_employee_check_ids') IS NULL").exists?
  end

  # A check file made for the voided run this one replaced belongs to that run.
  def voided_run_file?
    voided = PayPeriod.where(company_id: pay_period.company_id, correction_status: "voided").where.not(id: pay_period.id)
    replaced = voided.where(id: pay_period.source_pay_period_id)
      .or(voided.where(start_date: pay_period.start_date, end_date: pay_period.end_date))
    CheckPrintRun.where(company_id: pay_period.company_id, pay_period_id: replaced.select(:id)).exists?
  end
end
