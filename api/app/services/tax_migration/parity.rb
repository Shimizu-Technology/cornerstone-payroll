# frozen_string_literal: true

module TaxMigration
  # Parity between a source snapshot and one organization across all 23
  # tables (#994, #995): row counts per table, exact cent sums on fees,
  # payments and outcomes, every migrated document's SHA-256 against its
  # legacy file, the crosswalk entries, remapped template task ID arrays,
  # transmittal numbers, and no long digit run left in imported audit
  # metadata. Counts only; it reports no taxpayer value. Call it inside a
  # Tax system scope (Runner does).
  #
  # A table is at parity when source == migrated + excluded, where excluded
  # counts the rows the migration leaves out by rule, decided here from the
  # source alone: timekeeping-only audit entries, settings that aren't firm
  # branding, staff kept only as a historical name, and client logins with
  # no migrated client (or a second login for one).
  class Parity
    CENT_FIELDS = %w[base_fee_cents fee_line_items_cents discount_amount_cents amount_paid_cents tax_outcome_amount_cents].freeze
    CROSSWALK_TABLES = {
      "clients" => [ TaxClient, "tax_client" ], "service_types" => [ PracticeServiceType, "practice_service_type" ],
      "service_tasks" => [ PracticeServiceTask, "practice_service_task" ], "tax_returns" => [ TaxReturn, "tax_return" ],
      "operation_template_tasks" => [ PracticeOperationTemplateTask, "practice_operation_template_task" ]
    }.freeze
    LEGACY_SOURCE_TABLES = {
      "client_contacts" => TaxClientContact, "dependents" => TaxDependent, "income_sources" => TaxReturnIncomeSource,
      "workflow_events" => TaxReturnWorkflowEvent, "documents" => TaxReturnDocument, "intake_submissions" => TaxIntakeSubmission,
      "operation_templates" => PracticeOperationTemplate, "client_operation_assignments" => PracticeClientOperationAssignment,
      "operation_cycles" => PracticeOperationCycle, "operation_tasks" => PracticeOperationTask, "daily_tasks" => PracticeDailyTask,
      "transmittals" => TaxTransmittal, "notifications" => TaxPracticeNotification
    }.freeze

    Result = Data.define(:tables, :cents, :documents, :crosswalk, :users, :remapped, :transmittal_numbers,
      :unredacted_digit_runs) do
      def ok?
        tables.values.all? { |counts| counts["source"] == counts["migrated"] + counts["excluded"] } &&
          cents.values.all? { |sums| sums["source"] == sums["migrated"] } &&
          documents["mismatched"].zero? && documents["verified"] == documents["source"] &&
          remapped.values.all? { |counts| counts["source"] == counts["matched"] } &&
          transmittal_numbers["source"] == transmittal_numbers["matched"] && unredacted_digit_runs.zero?
      end

      def to_h
        { "ok" => ok?, "tables" => tables, "cents" => cents, "documents" => documents, "crosswalk" => crosswalk,
          "users" => users, "remapped" => remapped, "transmittal_numbers" => transmittal_numbers,
          "unredacted_digit_runs" => unredacted_digit_runs }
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
        crosswalk: LegacyTaxIdMapping.for_organization(@organization).group(:entity_type).count, users: users,
        remapped: remapped, transmittal_numbers: transmittal_numbers, unredacted_digit_runs: unredacted_digit_runs)
    end

    private

    def tables
      counts = Source::MIGRATED_TABLES.index_with { |table| { "source" => @source.count(table), "migrated" => 0, "excluded" => 0 } }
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
      counts["settings"].merge!(settings_counts)
      counts["audit_logs"].merge!(audit_log_counts)
      counts["users"].merge!("migrated" => users.values_at("active_staff", "invited_clients").sum,
        "excluded" => users.values_at("historical_staff", "clients_without_client", "clients_sharing_client").sum)
      counts
    end

    # A firm setting is migrated when the organization's settings hold its
    # normalized value; every other key is excluded by rule.
    def settings_counts
      setting = TaxPracticeSetting.for_organization(@organization).first
      @source.rows("settings").each_with_object({ "migrated" => 0, "excluded" => 0 }) do |row, counts|
        field = TablesThirteenToTwentyTwo::SETTINGS[row["key"].to_s]
        next counts["excluded"] += 1 unless field

        limit = TablesThirteenToTwentyTwo::SETTING_LIMITS.fetch(field)
        expected = TaxPracticeSetting.new.assign_normalized(field => row["value"].to_s.strip.first(limit)).public_send(field)
        counts["migrated"] += 1 if setting && setting.public_send(field) == expected
      end
    end

    def audit_log_counts
      excluded, included = @source.rows("audit_logs").partition { |row| TablesThirteenToTwentyTwo.timekeeping_audit_log?(row) }
      migrated = TaxAuditLog.where(organization_id: @organization.id, legacy_source_id: included.map { |row| row["id"].to_s }).count
      { "migrated" => migrated, "excluded" => excluded.size }
    end

    # Each legacy user in exactly one group: staff bound now and recorded in
    # the tax_user crosswalk, staff kept as a historical name only, a client
    # login staged on its migrated client's self link, or a client login
    # with no migrated client (or a second one for the same client).
    def users
      @users ||= begin
        unlinked = LegacyUsers.unlinked(@source)
        links = TaxClientAccountLink.for_organization(@organization).where(relationship: "self").where.not(status: "revoked")
          .distinct.pluck(:tax_client_id).to_set
        seen = Set.new
        groups = %w[active_staff historical_staff invited_clients clients_without_client clients_sharing_client].index_with { 0 }
        @source.rows("users").each do |row|
          group = if LegacyUsers::STAFF_ROLES.include?(row["role"])
            payroll_user_id = LegacyUsers.eligible_payroll_user_id(row, organization: @organization, unlinked: unlinked)
            next groups["historical_staff"] += 1 unless payroll_user_id
            next unless crosswalk("tax_user")[Integer(row["id"])] == payroll_user_id

            "active_staff"
          else
            tax_client_id = row["client_id"] && crosswalk("tax_client")[Integer(row["client_id"])]
            next groups["clients_without_client"] += 1 unless row["role"] == "client" && tax_client_id
            next groups["clients_sharing_client"] += 1 unless seen.add?(tax_client_id)
            next unless links.include?(tax_client_id)

            "invited_clients"
          end
          groups[group] += 1
        end
        groups
      end
    end

    # Template task dependencies and assignment exclusions hold exactly the
    # legacy IDs, remapped through the crosswalk. A legacy ID that isn't a
    # template task in this snapshot never matches, whatever an earlier run
    # recorded for it.
    def remapped
      tasks = PracticeOperationTemplateTask.for_organization(@organization).pluck(:id, :dependency_template_task_ids).to_h
      assignments = PracticeClientOperationAssignment.for_organization(@organization).where.not(legacy_source_id: nil)
        .pluck(:legacy_source_id, :excluded_template_task_ids).to_h
      {
        "dependency_template_task_ids" => matched_lists(@source.rows("operation_template_tasks"), "dependency_template_task_ids") do |row|
          tasks[crosswalk("practice_operation_template_task")[Integer(row["id"])]]
        end,
        "excluded_template_task_ids" => matched_lists(@source.rows("client_operation_assignments"), "excluded_template_task_ids") do |row|
          assignments[row["id"].to_s]
        end
      }
    end

    def matched_lists(rows, column)
      matched = rows.count do |row|
        expected = Array(row[column]).map do |id|
          @source.find("operation_template_tasks", id) && crosswalk("practice_operation_template_task")[Integer(id)]
        end.uniq
        expected.none?(&:nil?) && yield(row) == expected
      end
      { "source" => rows.size, "matched" => matched }
    end

    def transmittal_numbers
      numbers = TaxTransmittal.for_organization(@organization).where.not(legacy_source_id: nil)
        .pluck(:legacy_source_id, :transmittal_number).to_h
      rows = @source.rows("transmittals")
      { "source" => rows.size, "matched" => rows.count { |row| numbers[row["id"].to_s] == row["transmittal_number"].to_s.strip } }
    end

    # Imported audit entries whose metadata still holds a run of eight or
    # more digits (a possible bank number); always 0 after a migration.
    def unredacted_digit_runs
      TaxAuditLog.where(organization_id: @organization.id).where.not(legacy_source_id: nil)
        .where("metadata::text ~ ?", TablesThirteenToTwentyTwo::DIGIT_RUN_PATTERN).count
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
      slugs = @source.rows("workflow_stages").map { |row| TablesOneToTwelve.stage_slug(row) }
      stages = TaxWorkflowStage.for_organization(@organization).pluck(:slug, :platform_default_key)
      slugs.count { |slug| stages.any? { |stage| stage.include?(slug) } }
    end

    def cents
      source_rows = @source.rows("tax_returns")
      native = TaxReturn.for_organization(@organization).where(id: native_ids("tax_return", source_rows.map { |row| row["id"] }))
      acted_on = TaxReturnWorkflowEvent.for_organization(@organization).staff_review_actions.select(:tax_return_id)
      preserved_ids = native.where(id: acted_on).or(native.where.not(review_approval_event_id: nil)).pluck(:id).to_set
      # Payroll-reviewed returns still count toward row parity. Their current
      # figures and the matching legacy figures are both outside this comparison.
      source_rows = source_rows.reject { |row| preserved_ids.include?(crosswalk("tax_return")[Integer(row["id"])]) }
      migrated = native.where.not(id: preserved_ids.to_a).to_a
      CENT_FIELDS.index_with do |field|
        { "source" => source_rows.sum { |row| cents_of(row, field) },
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
