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
  RECEIPT_ACTION = "payroll_run_receipt#pdf"
  CLIENT_ACTION = "client_pay_stubs#download"
  STUB_ACTIONS = %w[pay_stubs#batch_pdf pay_stubs#direct_deposit_stubs_pdf pay_stubs#download client_pay_stubs#download].freeze
  # Files whose print or save from an open preview is recorded afterwards.
  # Year-end filing copies aren't here: their records prove which bytes were
  # sent, so nothing may write a second one.
  FILE_ACTIONS = %w[
    check_print_runs#pdf checks#show checks#batch_pdf
    pay_stubs#batch_pdf pay_stubs#direct_deposit_stubs_pdf pay_stubs#download
    non_employee_checks#check_pdf non_employee_checks#voucher_pdf non_employee_checks#batch_pdf
    form500s#preview form500s#download
    payroll_final_records#pdf payroll_final_records#xlsx
  ].freeze
  # Before these records named their pay run, nothing ties them to one.
  UNMATCHED_ACTIONS = %w[pay_stubs#batch_pdf pay_stubs#direct_deposit_stubs_pdf pay_stubs#download non_employee_checks#batch_pdf].freeze
  REPORT_RECORD_TYPE = "reports"
  DOCUMENT_CATEGORIES = %w[document_access export].freeze
  # Report rows that load a screen, not a file.
  SCREEN_REPORT_ACTIONS = %w[reports#transmittal_preview reports#check_signoff_preview].freeze
  REPORT_AREAS = %w[form500s# payroll_final_records# payroll_run_receipt#].freeze
  # What a follow-up record repeats from the file's own record.
  FILE_METADATA = %w[
    pay_period_id package_number payroll_item_ids payroll_item_id non_employee_check_ids check_count people_count
    check_number employee_name report_key report_format report_target_key report_period_subject
  ].freeze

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

  def initialize(pay_period:)
    @pay_period = pay_period
  end

  def call
    entries = rows.map { |log| entry(log) }
    {
      entries: entries.first(LIMIT),
      more: entries.size > LIMIT,
      checks: latest(entries, "checks"),
      stubs: latest(entries, "stubs"),
      # Older stub files that can't be matched to a pay run, so an empty
      # history doesn't claim nothing was printed.
      unmatched_older_files: unmatched_older_files?,
      voided_run_file: voided_run_file?
    }
  end

  private

  attr_reader :pay_period

  def rows
    @rows ||= begin
      logs = RecordActivityQuery.new(record_type: "pay_periods", record_id: pay_period.id, company_id: pay_period.company_id,
        include_hidden_details: true).call
      files = logs.where(action: FILE_ACTIONS + [ MADE_ACTION, RECEIPT_ACTION, CLIENT_ACTION ])
      reports = logs.where(record_type: REPORT_RECORD_TYPE, event_category: DOCUMENT_CATEGORIES).where.not(action: SCREEN_REPORT_ACTIONS)
      # One pay run's files, so the whole list is short enough to read at once.
      files.or(reports).newest_first.includes(:user, :organization).limit(1_000).to_a
    end
  end

  def entry(log)
    details = log.metadata || {}
    {
      id: log.id,
      at: log.created_at,
      who: AuditLogPresenter.new(log, staff_view: true).person,
      by_client: log.actor_type == "client_user",
      # made: the check file was prepared. nil: an older record that didn't say why it was opened.
      purpose: purpose(log, details),
      group: group(log),
      file_key: file_key(log, details),
      file: file_name(log, details)
    }
  end

  def purpose(log, details)
    return "made" if log.action == MADE_ACTION
    return details["purpose"] if PURPOSES.include?(details["purpose"])

    # Print checks asked for a download only when someone chose Download, so
    # those older rows did say the file was saved.
    "save" if log.action == "check_print_runs#pdf" && details["access_type"] == "download"
  end

  def group(log)
    return "stubs" if STUB_ACTIONS.include?(log.action)
    return "reports" if log.record_type == REPORT_RECORD_TYPE || log.action.start_with?(*REPORT_AREAS)

    "checks"
  end

  # Rows about the same file share a key, so a save and its later print read together.
  def file_key(log, details)
    return "package-#{log.record_id}" if log.record_type == "check_print_runs"
    return "report-#{details['report_key']}" if log.record_type == REPORT_RECORD_TYPE

    ids = stub_ids(log, details).presence || check_ids(log, details)
    "#{log.action}-#{Digest::SHA256.hexdigest(ids.sort.join(','))[0, 16]}"
  end

  # The file someone last made, saved or printed in this group, with the
  # latest of each for that file. A client's download isn't staff printing.
  def latest(entries, group)
    staff = entries.select { |row| row[:group] == group && !row[:by_client] }
    newest = staff.find { |row| row[:purpose].in?(%w[print save made]) } || staff.first
    return unless newest

    same_file = staff.select { |row| row[:file_key] == newest[:file_key] }
    {
      made: same_file.find { |row| row[:purpose] == "made" },
      saved: same_file.find { |row| row[:purpose] == "save" },
      print: same_file.find { |row| row[:purpose] == "print" },
      opened: same_file.find { |row| row[:purpose].in?([ nil, "view" ]) },
      # An older opening may have been a print, so nothing can be ruled out.
      unsure: staff.any? { |row| row[:purpose].nil? }
    }
  end

  def file_name(log, details)
    case log.action
    when "check_print_runs#pdf", MADE_ACTION
      number = details["package_number"]
      "Checks file#{" ##{number}" if number}#{count_words(details['check_count'] || details['selected_count'], 'check')}"
    when "checks#show" then single_check(details["check_number"], details["employee_name"])
    when "checks#batch_pdf" then "All checks in one file"
    when "non_employee_checks#check_pdf"
      check = checks_by_id[check_ids(log, details).first]
      single_check(details["check_number"] || check&.check_number, check&.payable_to)
    when "non_employee_checks#voucher_pdf"
      payee = checks_by_id[check_ids(log, details).first]&.payable_to
      "Payment voucher#{" for #{payee}" if payee}"
    when "non_employee_checks#batch_pdf" then "Non-employee checks file#{count_words(details['check_count'], 'check')}"
    when *STUB_ACTIONS then stub_file(log, details)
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
    ids = stub_ids(log, details)
    return "Pay stubs#{count_words(ids.size, 'person')}" if ids.many?

    name = details["employee_name"].presence || names_by_item_id[ids.first]
    name ? "Pay stub for #{name}" : "Pay stubs"
  end

  def count_words(count, word)
    count = count.to_i
    count.positive? ? " (#{count} #{count == 1 ? word : word.pluralize})" : ""
  end

  def stub_ids(log, details)
    return [] unless STUB_ACTIONS.include?(log.action)

    Array(details["payroll_item_ids"]).presence || [ log.record_id ].compact
  end

  def check_ids(log, details)
    if log.record_type == "non_employee_checks"
      Array(details["non_employee_check_ids"]).presence || [ log.record_id ].compact
    else
      [ details["payroll_item_id"] || log.record_id ].compact
    end
  end

  def names_by_item_id
    @names_by_item_id ||= begin
      ids = rows.flat_map { |log| stub_ids(log, log.metadata || {}) }.uniq
      PayrollItem.where(id: ids, pay_period_id: pay_period.id).includes(:employee).to_h { |item| [ item.id, item.employee&.full_name ] }
    end
  end

  def checks_by_id
    @checks_by_id ||= begin
      ids = rows.select { |log| log.record_type == "non_employee_checks" }.flat_map { |log| check_ids(log, log.metadata || {}) }.uniq
      NonEmployeeCheck.where(id: ids, company_id: pay_period.company_id).index_by(&:id)
    end
  end

  def unmatched_older_files?
    AuditLog.where(company_id: pay_period.company_id, action: UNMATCHED_ACTIONS)
      .where("audit_logs.created_at >= ?", pay_period.committed_at || pay_period.created_at)
      .where("(audit_logs.metadata ->> 'pay_period_id') IS NULL").exists?
  end

  # A check file made for the voided run this one replaced belongs to that run.
  def voided_run_file?
    voided = PayPeriod.where(company_id: pay_period.company_id, correction_status: "voided").where.not(id: pay_period.id)
    replaced = voided.where(id: pay_period.source_pay_period_id)
      .or(voided.where(start_date: pay_period.start_date, end_date: pay_period.end_date))
    CheckPrintRun.where(company_id: pay_period.company_id, pay_period_id: replaced.select(:id)).exists?
  end
end
