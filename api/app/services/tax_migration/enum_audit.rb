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
  # CHECKS cover the other values an importer refuses outright: a document
  # type Payroll can't store, a workflow stage slug it can't hold, and a
  # custom schedule without a usable interval.
  #
  # The Result names each failing table.column with row and distinct-value
  # counts only; it never holds a value.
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
    # table => { column => whether a row fails }; its value is counted, never kept.
    CHECKS = {
      "workflow_stages" => { "slug" => ->(row) { !row["slug"].to_s.match?(TaxWorkflowStage::SLUG_FORMAT) } },
      "documents" => {
        "content_type" => lambda do |row|
          TablesOneToTwelve.document_content_type(row["content_type"], TablesOneToTwelve.document_filename(row["filename"])).nil?
        end
      },
      "operation_templates" => {
        "recurrence_interval" => ->(row) { EnumAudit.custom_interval?(row, "operation_templates", "recurrence_type", "recurrence_interval") }
      },
      "client_operation_assignments" => {
        "cadence_interval" => ->(row) { EnumAudit.custom_interval?(row, "client_operation_assignments", "cadence_type", "cadence_interval") }
      }
    }.freeze
    INTERVALS = 1..366

    Result = Data.define(:columns_checked, :unmapped) do
      def ok?
        unmapped.empty?
      end

      def to_h
        { "ok" => ok?, "columns_checked" => columns_checked, "unmapped" => unmapped }
      end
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

    def initialize(source:)
      @source = source
    end

    def call
      unmapped = {}
      columns_checked = 0
      RULES.each do |table, rules|
        rows = rows(table)
        rules.each do |column, rule|
          columns_checked += 1
          tally(unmapped, table, column, rows.select { |row| rule.map(row[column]).equal?(UNMAPPED) })
        end
      end
      CHECKS.each do |table, checks|
        rows = rows(table)
        checks.each do |column, check|
          columns_checked += 1
          tally(unmapped, table, column, rows.select(&check))
        end
      end
      Result.new(columns_checked: columns_checked, unmapped: unmapped.sort.to_h)
    end

    private

    def rows(table)
      skip = SKIPPED_ROWS[table]
      skip ? @source.rows(table).reject(&skip) : @source.rows(table)
    end

    def tally(unmapped, table, column, failing)
      return if failing.empty?

      unmapped["#{table}.#{column}"] = {
        "affected_rows" => failing.size, "distinct_unrecognized_values" => failing.map { |row| self.class.key(row[column]) }.uniq.size
      }
    end
  end
end
