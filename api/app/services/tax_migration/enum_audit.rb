# frozen_string_literal: true

module TaxMigration
  # The legacy enum values the 23-table migration maps onto Payroll's, and a
  # read-only scan of a snapshot for every value it can't map (p4.07, #999).
  # The importers map through the same RULES (TableWriter#enum), so a value
  # the audit passes never fails a row on its enum.
  #
  # A value is stripped and downcased, then renamed (aliases), kept when
  # Payroll allows it, or given the column's blank value when empty. The
  # legacy app stored client filing statuses from several forms: the public
  # intake and printable intake forms' married, married_separate, hoh and
  # other; the client edit form's married_joint and widow; and the newer
  # forms' Payroll names with qualifying_widow. "other" has no Payroll
  # filing status, so it is cleared (TablesOneToTwelve counts it in
  # clients_filing_status_other_needs_review) rather than guessed.
  #
  # CHECKS cover the other values an importer refuses outright, none of
  # which it guesses: a document type Payroll can't store, a workflow stage
  # slug it can't hold, a custom schedule without a usable interval, a due
  # offset outside Payroll's range, direct deposit without its bank details,
  # a business without a business name, an outcome amount on a return with no
  # refund or tax due, and a user role or employment status LegacyUsers
  # doesn't know (it binds staff only on exact values, failing closed).
  #
  # The other migrated tables have no enum or refused value left to check:
  # client_contacts, dependents, service_types, service_tasks,
  # client_service_types, settings and audit_logs keep free text (cut to
  # length or filled in), and daily task statuses, document categories and
  # notification kinds always map.
  #
  # The Result names each failing table.column with row and distinct-value
  # counts only; it never holds a value. A column a rule and a check share
  # counts each failing row once.
  #
  #   TaxMigration::EnumAudit.new(source:).call.ok?
  class EnumAudit
    UNMAPPED = Object.new.freeze

    # How one legacy column maps; map answers the Payroll value or UNMAPPED.
    Rule = Data.define(:allowed, :aliases, :blank) do
      def initialize(allowed: [], aliases: {}, blank: UNMAPPED)
        super
      end

      def map(value)
        key = EnumAudit.key(value)
        return blank if key.nil?
        return aliases.fetch(key) if aliases.key?(key)

        allowed.include?(key) ? key : UNMAPPED
      end
    end

    CLIENT_FILING_STATUSES = {
      "married" => "married_filing_jointly", "married_joint" => "married_filing_jointly",
      "married_separate" => "married_filing_separately", "hoh" => "head_of_household",
      "widow" => "qualifying_surviving_spouse", "widower" => "qualifying_surviving_spouse",
      "qualifying_widow" => "qualifying_surviving_spouse", "qualifying_widower" => "qualifying_surviving_spouse",
      "other" => nil
    }.freeze
    RULES = {
      "clients" => {
        "client_type" => Rule.new(allowed: TaxClient::CLIENT_TYPES, blank: "individual"),
        "filing_status" => Rule.new(allowed: TaxClient::FILING_STATUSES, aliases: CLIENT_FILING_STATUSES, blank: nil),
        "notification_preference" => Rule.new(allowed: TaxClient::NOTIFICATION_PREFERENCES, blank: "email"),
        "bank_account_type" => Rule.new(allowed: TaxClient::BANK_ACCOUNT_TYPES, blank: nil)
      },
      "tax_returns" => {
        "return_type" => Rule.new(allowed: TaxReturn::RETURN_TYPES), "jurisdiction" => Rule.new(allowed: TaxReturn::JURISDICTIONS),
        "source" => Rule.new(allowed: TaxReturn::SOURCES), "priority" => Rule.new(allowed: TaxReturn::PRIORITIES),
        "filing_status" => Rule.new(allowed: TaxReturn::FILING_STATUSES),
        "signature_status" => Rule.new(allowed: TaxReturn::SIGNATURE_STATUSES, blank: "not_needed"),
        "tax_outcome_status" => Rule.new(allowed: TaxReturn::TAX_OUTCOME_STATUSES),
        "payment_status" => Rule.new(allowed: TaxReturn::PAYMENT_STATUSES)
      },
      "income_sources" => { "source_type" => Rule.new(allowed: TaxReturnIncomeSource::SOURCE_TYPES, blank: nil) },
      "workflow_events" => {
        "event_type" => Rule.new(allowed: TaxReturnWorkflowEvent::EVENT_TYPES + TaxReturnWorkflowEvent::LEGACY_EVENT_TYPES)
      },
      "intake_submissions" => { "status" => Rule.new(aliases: TablesOneToTwelve::INTAKE_STATUSES) },
      "operation_templates" => {
        "category" => Rule.new(allowed: PracticeOperationRecord::CATEGORIES, blank: "general"),
        "recurrence_type" => Rule.new(allowed: PracticeOperationRecord::RECURRENCES, blank: "monthly")
      },
      "client_operation_assignments" => {
        "assignment_status" => Rule.new(allowed: %w[active paused], blank: "active"),
        "cadence_type" => Rule.new(allowed: PracticeOperationRecord::RECURRENCES, blank: nil)
      },
      # A history cycle is legacy_import whatever its mode; the mode still
      # has to be a legacy one.
      "operation_cycles" => {
        "status" => Rule.new(allowed: PracticeOperationCycle::STATUSES, blank: "active"),
        "generation_mode" => Rule.new(allowed: %w[auto manual], blank: "manual")
      },
      "operation_tasks" => { "status" => Rule.new(allowed: PracticeOperationTask::STATUSES, blank: "not_started") },
      # Daily task statuses always map (TablesThirteenToTwentyTwo#daily_status).
      "daily_tasks" => { "priority" => Rule.new(allowed: PracticeDailyTask::PRIORITIES, blank: "normal") },
      "transmittals" => { "status" => Rule.new(allowed: TaxTransmittal::STATUSES, blank: "draft") },
      # Read and dismissed need timestamps the legacy app never kept.
      "notifications" => { "status" => Rule.new(allowed: %w[pending sent failed], blank: "pending") }
    }.freeze
    # Rows an importer never maps these columns for: the firm's internal
    # client is adopted onto Payroll's own.
    SKIPPED_ROWS = { "clients" => ->(row) { row["system_kind"] == "internal" } }.freeze
    # table => { column => whether a row fails }; its value is counted, never
    # kept. Each runs with EnumAudit as self.
    CHECKS = {
      "clients" => {
        "bank_account_type" => ->(row) { direct_deposit?(row) && key(row["bank_account_type"]).nil? },
        "bank_routing_number" => ->(row) { direct_deposit?(row) && key(row["bank_routing_number_encrypted"]).nil? },
        "bank_account_number" => ->(row) { direct_deposit?(row) && key(row["bank_account_number_encrypted"]).nil? },
        "business_name" => ->(row) { map("clients", "client_type", row["client_type"]) == "business" && key(row["business_name"]).nil? }
      },
      "tax_returns" => {
        "tax_outcome_amount_cents" => lambda do |row|
          status = map("tax_returns", "tax_outcome_status", row["tax_outcome_status"])
          amount = Integer(row["tax_outcome_amount_cents"] || 0, exception: false).to_i
          !status.equal?(UNMAPPED) && TaxReturn::TAX_OUTCOMES_WITH_AMOUNT.exclude?(status) && !amount.zero?
        end
      },
      "workflow_stages" => { "slug" => ->(row) { !TablesOneToTwelve.stage_slug(row).match?(TaxWorkflowStage::SLUG_FORMAT) } },
      "documents" => {
        "content_type" => lambda do |row|
          TablesOneToTwelve.document_content_type(row["content_type"], TablesOneToTwelve.document_filename(row["filename"])).nil?
        end
      },
      "operation_templates" => {
        "recurrence_interval" => ->(row) { custom_interval?(row, "operation_templates", "recurrence_type", "recurrence_interval") }
      },
      "operation_template_tasks" => { "due_offset_value" => ->(row) { due_offset(row).equal?(UNMAPPED) } },
      "client_operation_assignments" => {
        "cadence_interval" => ->(row) { custom_interval?(row, "client_operation_assignments", "cadence_type", "cadence_interval") }
      },
      "users" => {
        "role" => ->(row) { LEGACY_ROLES.exclude?(row["role"]) },
        "employment_status" => ->(row) { LEGACY_EMPLOYMENT_STATUSES.exclude?(row["employment_status"]) }
      }
    }.freeze
    INTERVALS = 1..366
    LEGACY_ROLES = (LegacyUsers::STAFF_ROLES + %w[client]).freeze
    LEGACY_EMPLOYMENT_STATUSES = %w[active terminated].freeze
    # Legacy cycle_start and cycle_end are the cycle's period_start and
    # period_end (cornerstone-tax GenerateOperationCycleService).
    DUE_OFFSET_FROM = { "cycle_start" => "period_start", "cycle_end" => "period_end" }.freeze
    DUE_OFFSET_DAYS = -366..366
    # Any date serves: Guam keeps no daylight saving time.
    HOURS_ANCHOR = Date.new(2026, 1, 1)

    Result = Data.define(:columns_checked, :unmapped) do
      def ok?
        unmapped.empty?
      end

      def to_h
        { "ok" => ok?, "columns_checked" => columns_checked, "unmapped" => unmapped }
      end
    end

    # Every table.column the audit checks.
    def self.columns
      (RULES.flat_map { |table, rules| rules.keys.map { |column| "#{table}.#{column}" } } +
        CHECKS.flat_map { |table, checks| checks.keys.map { |column| "#{table}.#{column}" } }).uniq.sort
    end

    # A legacy value as the rules compare it, or nil when blank.
    def self.key(value)
      value.to_s.strip.downcase.presence
    end

    # The Payroll value for a legacy table.column value, or UNMAPPED.
    def self.map(table, column, value)
      RULES.fetch(table).fetch(column).map(value)
    end

    # Whether a row's custom schedule lacks a whole number of days Payroll
    # allows.
    def self.custom_interval?(row, table, type_column, interval_column)
      return false unless map(table, type_column, row[type_column]) == "custom"

      !INTERVALS.cover?(Integer(row[interval_column].to_s, 10, exception: false))
    end

    def self.direct_deposit?(row)
      row["wants_direct_deposit"] == true
    end

    # A legacy template task's due offset as Payroll's [days, unit, from]:
    # nil when the row has none or only some of the three fields, UNMAPPED
    # when Payroll can't hold it. A legacy offset in hours counted from UTC
    # midnight of the anchor date (the legacy app's time zone), so it becomes
    # the Guam calendar days PayrollBusinessClock reads that due time as.
    def self.due_offset(row)
      value = row["due_offset_value"]
      unit = key(row["due_offset_unit"])
      from = key(row["due_offset_from"])
      return nil if value.nil? || unit.nil? || from.nil?

      days = Integer(value.to_s, 10, exception: false)
      return UNMAPPED if days.nil? || days.negative?

      days, unit = legacy_hours_in_days(days), "days" if unit == "hours"
      from = DUE_OFFSET_FROM.fetch(from, from)
      return UNMAPPED unless DUE_OFFSET_DAYS.cover?(days) && PracticeOperationTemplateTask::OFFSET_UNITS.include?(unit) &&
        PracticeOperationTemplateTask::OFFSET_FROM.include?(from)

      [ days, unit, from ]
    end

    def self.legacy_hours_in_days(hours)
      (PayrollBusinessClock.date_for(HOURS_ANCHOR.in_time_zone("UTC") + hours.hours) - HOURS_ANCHOR).to_i
    end

    def initialize(source:)
      @source = source
    end

    def call
      failing = Hash.new { |hash, name| hash[name] = [] }
      RULES.each do |table, rules|
        rows = rows(table)
        rules.each do |column, rule|
          failing["#{table}.#{column}"].concat(rows.select { |row| rule.map(row[column]).equal?(UNMAPPED) })
        end
      end
      CHECKS.each do |table, checks|
        rows = rows(table)
        checks.each { |column, check| failing["#{table}.#{column}"].concat(rows.select(&check)) }
      end
      unmapped = failing.filter_map do |name, rows|
        next if rows.empty?

        rows = rows.uniq(&:object_id)
        column = name.split(".", 2).last
        [ name, { "affected_rows" => rows.size, "distinct_unrecognized_values" => rows.map { |row| self.class.key(row[column]) }.uniq.size } ]
      end
      Result.new(columns_checked: self.class.columns.size, unmapped: unmapped.sort.to_h)
    end

    private

    def rows(table)
      skip = SKIPPED_ROWS[table]
      skip ? @source.rows(table).reject(&skip) : @source.rows(table)
    end
  end
end
