# frozen_string_literal: true

# An activity log entry's changes in the words a payroll clerk uses, for the
# screen and the CSV: "Pay rate: $15.00 → $16.00", one group per record. Reads
# entries that carry record_changes (AuditChanges) and older ones that hold a
# single record's before_values and after_values.
class AuditChangeList
  Group = Data.define(:record, :event, :changes)
  Change = Data.define(:label, :before, :after, :hidden)

  # Ids kept in an entry, and where the name behind each is looked up.
  REFERENCES = {
    "department_id" => Department, "company_job_role_id" => CompanyJobRole, "user_id" => User, "assigned_to_id" => User,
    "assignee_id" => User, "default_assignee_id" => User, "payee_employee_id" => Employee, "employee_id" => Employee,
    "site_id" => TimekeepingSite, "timekeeping_site_id" => TimekeepingSite, "schedule_id" => TimekeepingSchedule,
    "preset_id" => TimekeepingSchedulePreset, "review_group_id" => TimekeepingReviewGroup,
    "work_category_id" => TimekeepingWorkCategory, "deduction_type_id" => DeductionType,
    "payroll_field_definition_id" => PayrollFieldDefinition, "company_credential_type_id" => CompanyCredentialType,
    "check_payee_id" => CheckPayee, "printer_profile_id" => PrinterProfile, "active_printer_profile_id" => PrinterProfile,
    "project_id" => CertifiedPayrollProject, "classification_id" => CertifiedPayrollClassification
  }.freeze

  LABELS = {
    "ssn_encrypted" => "Social Security number", "ssn" => "Social Security number", "contractor_ein" => "EIN", "ein" => "EIN",
    "bank_account_number_encrypted" => "Bank account number", "bank_routing_number_encrypted" => "Bank routing number",
    "date_of_birth" => "Date of birth", "pin_verifier" => "PIN", "pin_lookup_digest" => "PIN", "worker_code" => "Worker code",
    "before_ssn" => "Social Security number before", "after_ssn" => "Social Security number after",
    "termination_date" => "Last day on payroll", "contractor_pay_type" => "Contractor paid by", "effective_on" => "Starts",
    "ends_on" => "Ends", "pto_hours" => "Vacation hours", "hours_worked" => "Regular hours", "regular_hours" => "Regular hours",
    "w9_on_file" => "W-9 on file", "is_primary" => "Main rate", "salary_override" => "Salary for this check",
    "allowances" => "W-4 allowances", "w4_step2_multiple_jobs" => "W-4 step 2, more than one job",
    "w4_step4a_other_income" => "W-4 step 4(a), other income", "w4_step4b_deductions" => "W-4 step 4(b), deductions",
    "payment_delivery_method" => "Paid by", "payable_to" => "Pay to", "due_on" => "Due", "fit_treatment" => "Income tax",
    "withholding_tax_override" => "Income tax withheld, set by hand", "withholding_tax_adjustment" => "Income tax withheld, adjusted by",
    "custom_earnings" => "Other earnings", "custom_deductions" => "Other deductions", "visible_to_client" => "Client can see it",
    "role" => "Access", "key" => "Feature", "compensable_worked_seconds" => "Hours to pay",
    "corrected_worked_seconds" => "Hours worked", "worked_seconds" => "Hours worked",
    "corrected_unpaid_break_seconds" => "Unpaid break", "corrected_paid_break_seconds" => "Paid break",
    "corrected_clocked_in_at" => "Clock in", "corrected_clocked_out_at" => "Clock out",
    "clocked_in_at" => "Clock in", "clocked_out_at" => "Clock out", "unpaid_break_seconds" => "Unpaid break",
    "paid_break_seconds" => "Paid break", "wage_rates" => "Pay rates", "before_values" => "Previously reported",
    "after_values" => "Correct amounts", "requested_clocked_in_at" => "Clock in asked for", "requested_clocked_out_at" => "Clock out asked for",
    "requested_unpaid_break_seconds" => "Unpaid break asked for", "starts_on_weekday" => "Week starts on",
    "irc_3509_applicable" => "IRC 3509 applies", "payload" => "Answers", "body" => "Text", "payroll_field_definition_id" => "Pay item",
    "payroll_intake_source_types" => "Payroll file formats"
  }.freeze
  # A name that means something more exact on one kind of record.
  RECORD_FIELD_LABELS = {
    "EmployeeWageRate" => { "rate" => "Pay rate" }, "EmployeeWageRateVersion" => { "rate" => "Pay rate" },
    "PayrollIntakeSession" => { "source_type" => "Kind of import" }
  }.freeze
  # Dollar amounts kept as plain numbers. A field that can also hold a
  # percentage, such as a deduction's amount, is left as a number.
  MONEY_FIELDS = %w[
    pay_rate salary_override bonus reported_tips tips_paid_out cash_tips_reported gross_pay net_pay non_taxable_pay
    loan_payment loan_deduction insurance_payment additional_withholding withholding_tax_override
    withholding_tax_adjustment w4_dependent_credit w4_step4a_other_income w4_step4b_deductions original_amount
    opening_balance current_balance balance_before balance_after payment_amount total_amount
  ].freeze
  RECORD_MONEY_FIELDS = {
    "EmployeeWageRate" => %w[rate], "EmployeeWageRateVersion" => %w[rate], "EmployeePayrollField" => %w[amount],
    "PayrollItemFieldEntry" => %w[amount], "EmployeeLoanScheduleEntry" => %w[amount], "LoanTransaction" => %w[amount],
    "NonEmployeeCheck" => %w[amount], "NonEmployeeCheckLineItem" => %w[amount], "ExpensePayment" => %w[amount],
    "InvoicePayment" => %w[amount], "RemittanceSettlement" => %w[amount], "RemittanceSettlementApplication" => %w[amount]
  }.freeze
  RECORD_NAMES = {
    "Employee" => "Employee", "PayrollItem" => "Paycheck", "PayPeriod" => "Pay period", "Company" => "Client", "User" => "Login",
    "PayrollIntakeSession" => "Payroll import", "PayrollImportRecord" => "Payroll import",
    "ClientOperatingProfile" => "How this client runs", "TimekeepingReviewGroupReviewer" => "Time reviewer",
    "EmployeeWageRate" => "Pay rate", "EmployeeWageRateVersion" => "Pay rate history",
    "EmployeeCompensationChange" => "Pay change", "EmployeeW4Election" => "W-4", "EmployeeW4Signature" => "Signed W-4",
    "EmployeeW9Submission" => "W-9", "EmployeeW9ReviewRequest" => "W-9 review", "EmployeeI9Record" => "I-9",
    "EmployeeNote" => "Staff note", "EmployeeHrTask" => "Employee task", "EmployeePayrollField" => "Recurring pay item",
    "PayrollItemFieldEntry" => "Pay item", "PayrollItemEarning" => "Earning line", "PayrollItemDeduction" => "Deduction line",
    "PayrollFieldDefinition" => "Pay item setup", "NonEmployeeCheck" => "Check", "NonEmployeeCheckLineItem" => "Check line",
    "ClientDocument" => "File", "EmployeeDocument" => "Pay stub or tax form", "CompanyAssignment" => "Client access",
    "CompanyModuleSwitch" => "Feature switch", "OrganizationModuleSwitch" => "Feature switch",
    "CompanyPaySchedule" => "Pay schedule", "EmployeeAccountLink" => "Employee app login",
    "EmployeeDocumentRequirement" => "Requested document", "GeneralTransmittal" => "Transmittal",
    "GeneralTransmittalItem" => "Transmittal line", "UserPrinterProfileSelection" => "Printer choice",
    "TimekeepingShiftCorrection" => "Time correction", "TimekeepingShiftReviewDecision" => "Time review",
    "TimekeepingShiftChangeRequest" => "Time change request", "TimekeepingWorkerAssignment" => "Schedule and site setup",
    "TimekeepingKioskWorkerCredential" => "Tablet PIN", "PriorProviderHistoryDraft" => "Earlier payroll history",
    "Form941xCorrection" => "Form 941-X", "W2cCorrectionBatch" => "W-2c batch", "W2cCorrectionItem" => "W-2c",
    "RemittanceSettlement" => "Tax payment", "TaxStaffAccessGrant" => "Tax access", "PayrollReviewPackage" => "Review copy",
    "FederalDepositScheduleDetermination" => "How often this client deposits federal taxes",
    "TimekeepingWorkCategory" => "Work type", "TimekeepingReviewGroup" => "Time review group", "TimekeepingSite" => "Work site",
    "TimekeepingSchedule" => "Schedule", "PayrollIntakeRow" => "Payroll import row", "PayrollImportRow" => "Payroll import row",
    "PayrollLiabilityEntry" => "Tax and deduction amount owed", "PayrollLiabilityPosting" => "Tax and deduction total"
  }.freeze
  # Whose name is looked up when they started background work, and what the
  # others are called.
  LOGIN_STARTERS = %w[staff_user client_user].freeze
  OTHER_STARTERS = { "employee" => "an employee", "kiosk" => "a shared tablet" }.freeze
  EVENTS = { "created" => "Added", "updated" => "Changed", "deleted" => "Removed" }.freeze
  ACRONYMS = { "w4" => "W-4", "w9" => "W-9", "ssa" => "SSA", "irs" => "IRS", "ytd" => "year-to-date", "fica" => "FICA", "ss" => "Social Security",
    "id" => "number", "fit" => "income tax", "us" => "US", "pto" => "vacation", "hr" => "HR", "tin" => "TIN", "cpa" => "CPA", "zip" => "ZIP" }.freeze
  WORD = /\A[a-z][a-z0-9]*(?:_[a-z0-9]+)*\z/
  # Names people typed keep their own spelling; codes read as words.
  TYPED = /(?:name|label|title|email|website|subject|city|state|zip|address_line\d|memo|notes|reason|phone|to|prefix|pattern|slug|number)\z/
  WEEKDAY = /weekday\z/
  # Fields that hold where hours or pay came from, by internal key.
  SOURCE_KEYS = /(?:\A|_)(?:hours_source|source_type|import_source|intake_adapter|source_types)\z/

  # "Feature switch" for CompanyModuleSwitch or company_module_switches; nil
  # for a kind of record nobody has named.
  def self.record_kind(type)
    RECORD_NAMES[type.to_s] || RECORD_NAMES[type.to_s.sub(/\Aclient_(?=employee|pay)/, "").underscore.singularize.camelize]
  end

  # Names for every id in a page of entries, one query per kind of record,
  # each within the entry's own client or firm.
  def self.preload_names(logs)
    wanted = Hash.new { |hash, key| hash[key] = Set.new }
    logs.each { |log| new(log).references.each { |model, id| wanted[model] << id } }
    return {} if wanted.empty?

    load = -> { wanted.to_h { |model, ids| [ model.name, model.where(id: ids.to_a).index_by(&:id) ] } }
    return load.call if TenantScope.current

    TenantScope.as_system(reason: "Load names for already-authorized audit events", &load)
  end

  def initialize(log, names: {})
    @log = log
    @names = names
    @metadata = log.metadata.is_a?(Hash) ? AuditPrivateText.clean(log.metadata) : {}
  end

  def groups
    @groups ||= begin
      own = changes_in(@metadata) + employee_app_switches
      collected = records.reject { |record| own.any? && described_here?(record) }.map do |record|
        Group.new(record: record_label(record), event: EVENTS.fetch(record["event"], "Changed"), changes: changes_in(record))
      end
      # An entry that named its own record keeps what no collected record says.
      said = collected.flat_map(&:changes).to_set
      own = own.reject { |change| said.include?(change) }
      own.any? ? [ Group.new(record: nil, event: "Changed", changes: own), *collected ] : collected
    end
  end

  # What the entry doesn't list, said plainly.
  def notes
    left_out = @metadata["record_changes_left_out"].to_i
    counts = @metadata["recalculated"]
    [
      ("#{left_out} more #{'record'.pluralize(left_out)} changed. This entry was cut short." if left_out.positive?),
      ("Recalculated: #{counts.map { |model, count| "#{count} #{name_for(model).downcase.pluralize(count)}" }.join(', ')}" if counts.is_a?(Hash) && counts.any?)
    ].compact
  end

  def as_json(*)
    { groups: groups.map { |group| { record: group.record, event: group.event, changes: group.changes.map(&:to_h) } }, notes: notes }
  end

  # One spreadsheet cell: every field that has a value on this side, named.
  def cell(side)
    groups.flat_map do |group|
      group.changes.filter_map do |change|
        text = change.hidden ? "changed, not shown" : change.public_send(side)
        "#{[ group.record, change.label ].compact.join(' – ')}: #{text}" if text
      end
    end.concat(side == :after ? notes : []).join("; ").presence
  end

  # Where the entry came from, in words, when there's more to say than an address.
  def written_from
    if (starter = starter_details)
      login = lookup(User, starter["id"]) if LOGIN_STARTERS.include?(starter["type"])
      "Background work started by #{login.presence || OTHER_STARTERS.fetch(starter['type'], 'a person')}"
    elsif @metadata[AuditLog::WRITTEN_FROM_KEY] == "operator"
      "Run by an operator, not from the app"
    elsif @metadata[AuditLog::WRITTEN_FROM_KEY] == "background_job"
      @log.actor_type == "system_job" ? "Automatic" : "Background work, not from someone's device"
    end
  end

  def references
    starter = starter_details
    logins = starter && LOGIN_STARTERS.include?(starter["type"]) ? [ [ User, starter["id"].to_i ] ] : []
    logins + [ @metadata, *records ].flat_map do |record|
      found = [ values(record, "before_values"), values(record, "after_values") ].flat_map do |side|
        side.filter_map { |field, id| [ REFERENCES[field], id.to_i ] if REFERENCES.key?(field) && id.present? }
      end
      record["employee_id"].present? && records.include?(record) ? found << [ Employee, record["employee_id"].to_i ] : found
    end
  end

  private

  def starter_details = @metadata[AuditLog::STARTED_BY_KEY].then { |starter| starter if starter.is_a?(Hash) }

  def records
    @records ||= Array(@metadata["record_changes"]).grep(Hash)
  end

  # An entry about one new record that gave its own before and after says it
  # better than the bare record does.
  def described_here?(record)
    record["event"] == "created" && record["record_type"] == @log.record_type && record["record_id"].to_s == @log.record_id.to_s
  end

  # Some entries call theirs before and after.
  def values(record, side)
    [ side, side.delete_suffix("_values") ].map { |key| record[key] }.find { |kept| kept.is_a?(Hash) } || {}
  end

  def changes_in(record)
    before = values(record, "before_values")
    after = values(record, "after_values")
    names = RECORD_FIELD_LABELS.fetch(record["record_type"], {})
    money_fields = MONEY_FIELDS + RECORD_MONEY_FIELDS.fetch(record["record_type"], [])
    shown = (before.keys | after.keys).filter_map do |field|
      next if before.key?(field) && after.key?(field) && before[field] == after[field]

      was, now = differing(before[field], after[field])
      change = Change.new(label: names[field] || label(field), before: (text(field, was, money: money_fields.include?(field)) if before.key?(field)),
        after: (text(field, now, money: money_fields.include?(field)) if after.key?(field)), hidden: false)
      change.before == change.after ? told_apart(change, field, was, now) : change
    end
    shown + Array(record["redacted_fields"]).map { |field| Change.new(label: label(field.to_s), before: nil, after: nil, hidden: true) }.uniq
  end

  # Two values that read the same. The same amount or an empty value written
  # another way isn't a change; two people with one name are, and so is
  # anything else that differs.
  def told_apart(change, field, was, now)
    return if [ was, now ].all? { |value| value.blank? && value != false } || same_number?(was, now)
    return change.with(before: "#{change.before} (no. #{was})", after: "#{change.after} (no. #{now})") if REFERENCES.key?(field)

    change.with(before: nil, after: nil, hidden: true)
  end

  def same_number?(was, now)
    [ was, now ].all? { |value| value.is_a?(Numeric) || value.to_s.match?(/\A-?\d+(?:\.\d+)?\z/) } && was.to_d == now.to_d
  end

  # This entry has always listed the parts turned on and off by key.
  def employee_app_switches
    return [] unless @log.action == EmployeeAppSwitch::AUDIT_ACTION

    { "turned_on" => %w[Off On], "turned_off" => %w[On Off] }.flat_map do |list, (was, now)|
      Array(@metadata[list]).map { |key| Change.new(label: EmployeeAppSwitch.label(key), before: was, after: now, hidden: false) }
    end
  end

  # Two versions of one set of values show only what differs between them.
  def differing(was, now)
    return [ was, now ] unless was.is_a?(Hash) && now.is_a?(Hash)

    keys = (was.keys | now.keys).reject { |key| was[key] == now[key] }
    [ was.slice(*keys), now.slice(*keys) ]
  end

  def record_label(record)
    person = lookup(Employee, record["employee_id"]) if record["employee_id"]
    kind = name_for(record["record_type"].to_s)
    own = record["name"].presence
    own = nil if own == person
    own ||= module_name(values(record, "after_values")["key"] || values(record, "before_values")["key"] || @metadata["key"]) if record["record_type"].to_s.end_with?("ModuleSwitch")
    kind = "#{kind} no. #{record['record_id']}" if own.nil? && person.nil? && record["record_id"]
    [ person, [ kind, own ].compact.join(" ") ].compact.join(" · ")
  end

  def name_for(model)
    RECORD_NAMES.fetch(model) { words(model.underscore.sub(/\Atimekeeping_/, "").sub("payroll_", "")) }
  end

  def label(field)
    LABELS.fetch(field) do
      words(field.sub(/_(?:at|on|id|cents|seconds|minutes|encrypted)\z/, "").sub(/\Ais_/, ""))
    end
  end

  def words(text)
    text.tr("/_", "  ").split.map { |word| ACRONYMS.fetch(word, word) }.join(" ").upcase_first
  end

  def module_name(key)
    ModuleSwitch::LABELS[key] || OrganizationModuleSwitchService::LABELS[key]
  end

  # The plain name for an internal key: a feature, a kind of import, or where
  # hours came from.
  def known_name(field, value)
    return module_name(value) || PayrollIntake::Registry.label_for(value) if field.match?(/(?:\A|_)key\z/)
    return PayrollIntake::Registry.label_for(value) unless field.match?(SOURCE_KEYS)
    return HoursSources::Configuration::LABELS["custom_time_tracking"] if value.start_with?("time_tracking:")

    PayrollIntake::Registry.label_for(value) || HoursSources::Configuration::LABELS[value]
  end

  def text(field, value, money: MONEY_FIELDS.include?(field))
    case value
    when nil, "" then "blank"
    when true then "Yes"
    when false then "No"
    when Array then value.empty? ? "none" : value.map { |item| text(field, item) }.join(", ")
    when Hash then set_text(value)
    else scalar(field, value, money)
    end
  end

  # A pay rate reads "Regular $15.00". Any other set lists what it holds.
  def set_text(value)
    return "#{value['label'].presence || 'Rate'} #{dollars(value['rate'])}#{' (stopped)' if value['active'] == false}" if value["rate"].present?

    said = value.reject { |key, item| item.blank? && item != false || item.to_s.match?(/\A0\.0+\z/) || key.to_s.match?(/(?:\A|_)ids?\z/) }
    said.any? ? said.map { |key, item| "#{label(key.to_s)}: #{text(key.to_s, item)}" }.join(", ") : "blank"
  end

  def scalar(field, value, money)
    if REFERENCES.key?(field) then lookup(REFERENCES[field], value) || "no. #{value}"
    elsif value.is_a?(String) && (name = known_name(field, value)) then name
    elsif value.is_a?(Integer) && field.match?(WEEKDAY) then Date::DAYNAMES[value] || value.to_s
    elsif value.is_a?(Integer) && field.end_with?("_cents") then dollars(value.to_d / 100)
    elsif money && value.to_s.match?(/\A-?\d+(?:\.\d+)?\z/) then dollars(value)
    elsif value.is_a?(Integer) && field.end_with?("_seconds") then duration(value)
    elsif value.is_a?(Integer) && field.match?(/(?:start|end|at)(?:_time)?_minutes\z/) then clock(value)
    elsif value.is_a?(Integer) && field.match?(/(?:\A|_)minutes\z/) then length_of_time(value)
    elsif value.is_a?(Integer) then value.to_s
    elsif value.is_a?(Float) || value.to_s.match?(/\A-?\d+\.\d+\z/) then decimal(value)
    elsif value.to_s.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:/) then Time.zone.parse(value)&.in_time_zone("Pacific/Guam")&.strftime("%b %-d, %Y %-l:%M %p") || value.to_s
    elsif value.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/) then Date.iso8601(value).strftime("%b %-d, %Y")
    elsif value.to_s.match?(WORD) && !field.match?(TYPED) then words(value)
    else value.to_s
    end
  rescue ArgumentError
    value.to_s
  end

  # At least two places, more only when they say something: 15.00, 12.3125.
  def decimal(value)
    whole, places = value.to_d.to_s("F").split(".")
    "#{whole}.#{places.to_s.sub(/0+\z/, '').ljust(2, '0')}"
  end

  def dollars(value)
    "#{'-' if value.to_d.negative?}$#{decimal(value.to_d.abs).sub(/\A\d+/) { |whole| whole.gsub(/(?<=\d)(?=(?:\d{3})+\z)/, ',') }}"
  end

  def duration(seconds)
    hours, rest = seconds.abs.divmod(3600)
    "#{'-' if seconds.negative?}#{hours}h #{(rest / 60).to_s.rjust(2, '0')}m"
  end

  # A limit or an allowance, kept in minutes: "40 hours", "1 hour 30 minutes".
  def length_of_time(minutes)
    hours, rest = minutes.abs.divmod(60)
    said = [ ("#{hours} #{'hour'.pluralize(hours)}" if hours.positive?), ("#{rest} #{'minute'.pluralize(rest)}" if rest.positive? || hours.zero?) ].compact.join(" ")
    minutes.negative? ? "-#{said}" : said
  end

  def clock(minutes)
    (Time.utc(2000) + minutes.minutes).strftime("%-l:%M %p")
  end

  # Only a name from the entry's own client or firm, and never a taxpayer's.
  def lookup(model, id)
    record = @names.dig(model.name, id.to_i) or return
    return if model == User && record.tax_client?

    if record.has_attribute?(:company_id) && model != User
      return if record.company_id != @log.company_id
    else
      return if !record.has_attribute?(:organization_id) || record.organization_id != @log.organization_id
    end

    record.respond_to?(:full_name) ? record.full_name : record.name
  end
end
