# frozen_string_literal: true

module TaxMigration
  # Runs the 23-table migration from a read-only cornerstone-tax snapshot into
  # one organization (#994, #995), and returns a Report (counts only): users'
  # staff bindings first (so every table can bind its staff columns), Tables
  # 1-12, Tables 13-22, the invited portal clients, then Parity.
  #
  # Before it writes a single row or object it refuses:
  # - a demo organization (demo: true) or one that isn't active;
  # - an operator who isn't an active staff user (a deactivated login or a
  #   Tax client portal user);
  # - an isolated Tax runtime that RlsDatabase.verify_isolated_runtime! can't
  #   verify (fail closed);
  # - a source or object store that isn't a read-only TaxMigration adapter;
  # - a snapshot holding any enum value it can't map (EnumAudit), named by
  #   table.column and counts, never by value.
  #
  # It then runs inside one audited TenantScope.as_tax_system entry, with
  # TaxServiceCatalogSync suppressed so the legacy catalog never reaches live
  # timekeeping before the p4.05 switchover. The source and its bucket are
  # only ever read.
  #
  # operator is the Payroll user running the import; the audit entry names
  # them, and a legacy archived client records them as archived_by.
  #
  #   TaxMigration::Runner.new(organization:, operator:, source:, objects:, bank_decryptor:).run!
  class Runner
    REASON = "Migrate cornerstone-tax Tables 1-23 into Tax Practice"
    ACTION = "tax_migration_tables_1_23"

    Report = Data.define(:organization_id, :stats, :bank, :adjustments, :parity) do
      def ok?
        parity.ok?
      end

      def to_h
        { "organization_id" => organization_id, "ok" => ok?, "stats" => stats, "bank" => bank,
          "adjustments" => adjustments, "parity" => parity.to_h }
      end
    end

    def initialize(organization:, operator:, source:, objects:, bank_decryptor:, storage: nil, enqueue_scans: true)
      @organization = organization
      @operator = operator
      @source = source
      @objects = objects
      @bank_decryptor = bank_decryptor
      @storage = storage
      @enqueue_scans = enqueue_scans
    end

    def run!
      refuse_unless_ready!
      storage = @storage || TaxDocumentStorage.new
      report = TaxServiceCatalogSync.suppressed do
        TenantScope.as_tax_system(reason: REASON, actor: @operator, organization_id: @organization.id, action: ACTION) do
          users = LegacyUsers.new(source: @source, organization: @organization).bind_staff!
          first = TablesOneToTwelve.new(source: @source, objects: @objects, organization: @organization, operator: @operator,
            bank_decryptor: @bank_decryptor, storage: storage, enqueue_scans: @enqueue_scans, staff: users).run!
          later = TablesThirteenToTwentyTwo.new(source: @source, organization: @organization, staff: users).run!
          users.stage_clients!
          parity = Parity.new(source: @source, objects: @objects, organization: @organization, storage: storage).call
          adjustments = [ first, later, users ].map(&:adjustments).reduce { |sum, counts| sum.merge(counts) { |_key, a, b| a + b } }
          Report.new(organization_id: @organization.id, stats: first.stats.merge(later.stats, users.stats), bank: first.bank,
            adjustments: adjustments.sort.to_h, parity: parity)
        end
      end
      PayrollTelemetry.log(:info, ACTION, organization_id: @organization.id, ok: report.ok?,
        bank: report.bank, adjustments: report.adjustments)
      report
    end

    private

    def refuse_unless_ready!
      unless @organization.is_a?(Organization) && @organization.persisted?
        raise Refused, "Tax migration needs a saved destination organization"
      end

      @organization.reload
      raise Refused, "Tax migration refuses a demo organization" if @organization.demo?
      raise Refused, "Tax migration needs an active destination organization" unless @organization.active?
      raise Refused, "Tax migration needs a saved operator user" unless @operator.is_a?(User) && @operator.persisted?
      @operator.reload
      raise Refused, "Tax migration needs an active staff operator" unless @operator.active? && !@operator.tax_client?
      raise Refused, "Tax migration reads only a TaxMigration::Source" unless @source.is_a?(Source)
      raise Refused, "Tax migration reads only a TaxMigration::ObjectSource" unless @objects.is_a?(ObjectSource)
      raise Refused, "Tax migration needs a LegacyBankDecryptor" unless @bank_decryptor.is_a?(LegacyBankDecryptor)

      audit = EnumAudit.new(source: @source).call
      unless audit.ok?
        columns = audit.unmapped.map { |column, counts| "#{column} (affected rows: #{counts['affected_rows']})" }
        raise Refused, "Tax migration refused: unmapped legacy values in #{columns.join(', ')}"
      end

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
      raise Refused, "Tax migration refused: #{error.message}", cause: nil
    end
  end
end
