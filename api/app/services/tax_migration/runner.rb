# frozen_string_literal: true

module TaxMigration
  # Runs the Tables 1-12 migration from a read-only cornerstone-tax snapshot
  # into one organization (#994), and returns a Report (counts only).
  #
  # Before it writes a single row or object it refuses:
  # - a demo organization (demo: true) or one that isn't active;
  # - an operator who isn't an active staff user (a deactivated login or a
  #   Tax client portal user);
  # - an isolated Tax runtime that RlsDatabase.verify_isolated_runtime! can't
  #   verify (fail closed);
  # - a source or object store that isn't a read-only TaxMigration adapter.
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
    REASON = "Migrate cornerstone-tax Tables 1-12 into Tax Practice"
    ACTION = "tax_migration_tables_1_12"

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
          tables = TablesOneToTwelve.new(source: @source, objects: @objects, organization: @organization, operator: @operator,
            bank_decryptor: @bank_decryptor, storage: storage, enqueue_scans: @enqueue_scans).run!
          parity = Parity.new(source: @source, objects: @objects, organization: @organization, storage: storage).call
          Report.new(organization_id: @organization.id, stats: tables.stats, bank: tables.bank,
            adjustments: tables.adjustments.sort.to_h, parity: parity)
        end
      end
      PayrollTelemetry.log(:info, "tax_migration_tables_1_12", organization_id: @organization.id, ok: report.ok?,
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

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
      raise Refused, "Tax migration refused: #{error.message}", cause: nil
    end
  end
end
