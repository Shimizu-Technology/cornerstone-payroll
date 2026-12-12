# frozen_string_literal: true

module TaxMigration
  # Tables 1-12 parity between a source snapshot and one organization (#994):
  # row counts per table, exact cent sums on fees, payments and outcomes,
  # every migrated document's SHA-256 against its legacy file, and the
  # crosswalk entries. Counts only; it reports no taxpayer value. Call it
  # inside a Tax system scope (Runner does).
  class Parity
    CENT_FIELDS = %w[base_fee_cents fee_line_items_cents discount_amount_cents amount_paid_cents tax_outcome_amount_cents].freeze
    CROSSWALK_TABLES = {
      "clients" => [ TaxClient, "tax_client" ], "service_types" => [ PracticeServiceType, "practice_service_type" ],
      "service_tasks" => [ PracticeServiceTask, "practice_service_task" ], "tax_returns" => [ TaxReturn, "tax_return" ]
    }.freeze
    LEGACY_SOURCE_TABLES = {
      "client_contacts" => TaxClientContact, "dependents" => TaxDependent, "income_sources" => TaxReturnIncomeSource,
      "workflow_events" => TaxReturnWorkflowEvent, "documents" => TaxReturnDocument, "intake_submissions" => TaxIntakeSubmission
    }.freeze

    Result = Data.define(:tables, :cents, :documents, :crosswalk) do
      def ok?
        tables.values.all? { |counts| counts["source"] == counts["migrated"] } &&
          cents.values.all? { |sums| sums["source"] == sums["migrated"] } &&
          documents["mismatched"].zero? && documents["verified"] == documents["source"]
      end

      def to_h
        { "ok" => ok?, "tables" => tables, "cents" => cents, "documents" => documents, "crosswalk" => crosswalk }
      end
    end

    def initialize(source:, objects:, organization:, storage:)
      @source = source
      @objects = objects
      @organization = organization
      @storage = storage
    end

    def call
      Result.new(tables: tables, cents: cents, documents: documents,
        crosswalk: LegacyTaxIdMapping.for_organization(@organization).group(:entity_type).count)
    end

    private

    def tables
      counts = TablesOneToTwelve::TABLES.keys.index_with { |table| { "source" => @source.count(table), "migrated" => 0 } }
      CROSSWALK_TABLES.each do |table, (model, entity_type)|
        native = native_ids(entity_type, @source.rows(table).map { |row| row["id"] })
        counts[table]["migrated"] = model.for_organization(@organization).where(id: native).count
      end
      LEGACY_SOURCE_TABLES.each do |table, model|
        counts[table]["migrated"] = model.for_organization(@organization)
          .where(legacy_source_id: @source.rows(table).map { |row| row["id"].to_s }).count
      end
      counts["client_service_types"]["migrated"] = client_service_type_count
      counts["workflow_stages"]["migrated"] = workflow_stage_count
      counts
    end

    def client_service_type_count
      clients = crosswalk("tax_client")
      types = crosswalk("practice_service_type")
      pairs = @source.rows("client_service_types").map do |row|
        [ clients[Integer(row["client_id"])], types[Integer(row["service_type_id"])] ]
      end
      return 0 if pairs.empty? || pairs.flatten.include?(nil)

      existing = TaxClientServiceType.for_organization(@organization)
        .where(tax_client_id: pairs.map(&:first)).pluck(:tax_client_id, :practice_service_type_id)
      (pairs.uniq & existing).size
    end

    def workflow_stage_count
      slugs = @source.rows("workflow_stages").map { |row| row["slug"].to_s }
      stages = TaxWorkflowStage.for_organization(@organization).pluck(:slug, :platform_default_key)
      slugs.count { |slug| stages.any? { |stage| stage.include?(slug) } }
    end

    def cents
      native = native_ids("tax_return", @source.rows("tax_returns").map { |row| row["id"] })
      migrated = TaxReturn.for_organization(@organization).where(id: native).to_a
      CENT_FIELDS.index_with do |field|
        { "source" => @source.rows("tax_returns").sum { |row| cents_of(row, field) },
          "migrated" => migrated.sum { |tax_return| cents_of(tax_return.attributes, field) } }
      end
    end

    def cents_of(row, field)
      return Integer(row[field] || 0) unless field == "fee_line_items_cents"

      Array(row["fee_line_items"]).sum { |item| Integer(item.to_h["amount_cents"] || 0) }
    end

    # Each migrated document's stored bytes (in quarantine until it scans
    # clean, then in the vault) must hash to its checksum and to its legacy
    # file.
    def documents
      rows = @source.rows("documents").index_by { |row| row["id"].to_s }
      result = { "source" => rows.size, "verified" => 0, "mismatched" => 0 }
      TaxReturnDocument.for_organization(@organization).where(legacy_source_id: rows.keys).find_each do |document|
        legacy = rows.fetch(document.legacy_source_id)
        stored = stored_sha256(document)
        # A scan may have promoted it to the vault since it was loaded: read
        # it again once, at its current key. A missing object stays a failure.
        if stored.nil? && (current = TaxReturnDocument.find_by(id: document.id)) &&
            current.slice(:storage_key, :quarantine_key) != document.slice(:storage_key, :quarantine_key)
          document = current
          stored = stored_sha256(document)
        end
        expected = DocumentCopier.source_sha256(@objects, legacy.fetch("s3_key"))
        result[stored == expected && stored == document.checksum_sha256 ? "verified" : "mismatched"] += 1
      end
      result
    end

    def stored_sha256(document)
      key, prefix = if document.storage_key
        [ document.storage_key, TaxDocumentStorage::VAULT_PREFIX ]
      else
        [ document.quarantine_key, TaxDocumentStorage::QUARANTINE_PREFIX ]
      end
      return nil unless key

      @storage.with_tempfile(key, prefix: prefix, max_bytes: document.byte_size) { |file| TaxDocumentStorage.sha256_io(file) }
    rescue TaxDocumentStorage::StorageError
      nil
    end

    def crosswalk(entity_type)
      (@crosswalk ||= {})[entity_type] ||= LegacyTaxIdMapping.native_ids(@organization, entity_type)
    end

    def native_ids(entity_type, legacy_ids)
      crosswalk(entity_type).values_at(*legacy_ids.map { |id| Integer(id) }).compact
    end
  end
end
