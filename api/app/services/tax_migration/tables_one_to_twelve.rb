# frozen_string_literal: true

require "digest"
require "securerandom"

module TaxMigration
  # Migrates cornerstone-tax Tables 1-12 (spec section 6) into one Payroll
  # organization (#994). Runner calls it inside an audited Tax system scope
  # after its own guards; it never runs on its own.
  #
  # Every row is found again by legacy ID on a rerun (the legacy_tax_id_mappings
  # crosswalk for clients, service types, service tasks and returns, and
  # legacy_source_id for the rest), and rewritten only if the source changed,
  # so running it twice writes nothing the second time. Each native row and
  # its crosswalk entry commit together.
  #
  # Defaults where Payroll is stricter than the legacy app (each is counted in
  # adjustments, never silent):
  # - A filed return, or one in a stage that requires a signature, whose
  #   legacy signature_status is neither signed nor waived is imported waived.
  # - A discount with no reason gets DISCOUNT_REASON.
  # - A dependent or income source with no name gets a placeholder name.
  # - Legacy intake statuses map onto Payroll's reviewed statuses
  #   (INTAKE_STATUSES); a legacy intake always created its own client and
  #   return, so none is pending review. needs_review ones are counted so
  #   staff resolve them before cutover.
  #
  # Assigned, reviewing, event and uploading users are named from the source
  # users table (legacy_*_name); p4.03 binds active staff to Payroll users.
  class TablesOneToTwelve
    TABLES = {
      "clients" => "tax_clients", "client_contacts" => "tax_client_contacts", "dependents" => "tax_dependents",
      "service_types" => "practice_service_types", "service_tasks" => "practice_service_tasks",
      "client_service_types" => "tax_client_service_types", "workflow_stages" => "tax_workflow_stages",
      "tax_returns" => "tax_returns", "income_sources" => "tax_return_income_sources",
      "workflow_events" => "tax_return_workflow_events", "documents" => "tax_return_documents",
      "intake_submissions" => "tax_intake_submissions"
    }.freeze
    FILING_STATUSES = { "qualifying_widow" => "qualifying_surviving_spouse", "hoh" => "head_of_household" }.freeze
    INTAKE_STATUSES = {
      "received" => "approved_new", "needs_review" => "kept_separate", "reviewed" => "kept_separate",
      "linked" => "merged", "archived" => "kept_separate"
    }.freeze
    # Staff drafts stay hidden from the portal; every other legacy document
    # was visible on a published return, so it stays visible.
    STAFF_DRAFT_CATEGORIES = %w[draft_return].freeze
    DISCOUNT_REASON = "Discount carried over from the legacy Tax app"
    UNNAMED_DEPENDENT = "Unnamed dependent"
    UNKNOWN_PAYER = "Unknown payer"
    INTAKE_UPLOADER = "Public intake form"
    LEGACY_STAGE_SUFFIX = "_legacy"
    # Fixed at import (attr_readonly, and scan-owned in the database guard).
    DOCUMENT_IDENTITY = %w[tax_return_id filename content_type byte_size].freeze

    attr_reader :stats, :bank, :adjustments

    def initialize(source:, objects:, organization:, operator:, bank_decryptor:, storage:, enqueue_scans:)
      @source = source
      @organization = organization
      @operator = operator
      @bank_decryptor = bank_decryptor
      @storage = storage
      @objects = objects
      @copier = DocumentCopier.new(objects: objects, storage: storage)
      @enqueue_scans = enqueue_scans
      @actors = LegacyActors.new(source)
      @crosswalk = {}
      @stage_ids = {}
      @stats = TABLES.keys.index_with { { "created" => 0, "updated" => 0, "unchanged" => 0 } }
      @bank = { "encrypted" => 0, "plaintext" => 0 }
      @adjustments = Hash.new(0)
    end

    def run!
      import_clients
      import_client_contacts
      import_dependents
      import_service_types
      import_service_tasks
      import_client_service_types
      import_workflow_stages
      import_tax_returns
      import_income_sources
      import_workflow_events
      import_documents
      import_intake_submissions
      self
    end

    private

    # 1. clients -> tax_clients (crosswalk tax_client)
    def import_clients
      existing = mapped_records(TaxClient, "tax_client")
      each_row("clients") do |row|
        if row["system_kind"] == "internal"
          client = TaxClient.find_or_create_internal(@organization).first
          client.legacy_source_id ||= row["id"].to_s
        else
          client = existing[mapped("tax_client", row["id"])] || adopted(TaxClient, row) || new_record(TaxClient)
          assign("clients", row, client, client_attributes(row, client))
        end
        write("clients", client, "tax_client", row)
      end
    end

    def client_attributes(row, client)
      routing = bank_value(row["bank_routing_number_encrypted"])
      account = bank_value(row["bank_account_number_encrypted"])
      archived_at = row["archived_at"]
      {
        client_type: row["client_type"].presence || "individual",
        first_name: text(row["first_name"]), last_name: text(row["last_name"]), business_name: text(row["business_name"]),
        email: text(row["email"])&.downcase, phone: text(row["phone"]), mailing_address: text(row["mailing_address"]),
        filing_status: filing_status(row["filing_status"]), date_of_birth: iso_date(row["date_of_birth"]),
        spouse_name: text(row["spouse_name"]), spouse_dob: iso_date(row["spouse_dob"]),
        notification_preference: row["notification_preference"].presence || "email",
        has_tax_returns: row["has_tax_returns"] != false, is_new_client: row["is_new_client"] != false,
        has_prior_year_return: row["has_prior_year_return"] == true,
        changes_from_prior_year: text(row["changes_from_prior_year"]), denied_eic_actc: row["denied_eic_actc"] == true,
        denied_eic_actc_year: row["denied_eic_actc_year"], has_crypto_transactions: row["has_crypto_transactions"] == true,
        other_income: text(row["other_income"]), comments: text(row["comments"]),
        wants_direct_deposit: row["wants_direct_deposit"] == true, bank_account_type: text(row["bank_account_type"])&.downcase,
        bank_routing_number: routing, bank_account_number: account,
        archived_at: archived_at, archived_by_id: archived_by_id(client, archived_at),
        legacy_source_id: row["id"].to_s, created_at: row["created_at"], updated_at: row["updated_at"]
      }
    end

    # The operator archives a newly archived client; a client still archived
    # at the same moment keeps whoever archived it on an earlier run.
    def archived_by_id(client, archived_at)
      return nil if archived_at.nil?
      return client.archived_by_id if client.persisted? && client.archived_by_id &&
        client.archived_at == TaxClient.type_for_attribute(:archived_at).cast(archived_at)

      @operator.id
    end

    # Decrypted (or legacy plaintext) strictly in memory, then handed to
    # TaxClient's own encrypted attribute; never logged or kept.
    def bank_value(raw)
      result = @bank_decryptor.read(raw)
      @bank[result.kind.to_s] += 1 unless result.kind == :blank
      bank_digits(result.value)
    end

    # TaxClient#digits_or_original: digits with spaces or dashes become
    # digits; anything else is kept for its validation to refuse.
    def bank_digits(value)
      value = value.to_s.strip
      return nil if value.empty?

      value.match?(/\A[\d\s-]+\z/) ? value.delete("^0-9") : value
    end

    # 2. client_contacts -> tax_client_contacts
    def import_client_contacts
      existing = legacy_records(TaxClientContact)
      each_row("client_contacts") do |row|
        contact = existing[row["id"].to_s] || new_record(TaxClientContact)
        assign("client_contacts", row, contact,
          tax_client_id: required_mapping("tax_client", row["client_id"]), first_name: text(row["first_name"]),
          last_name: text(row["last_name"]), email: text(row["email"])&.downcase, phone: text(row["phone"]),
          role: text(row["role"]), is_primary: row["is_primary"] == true, **legacy_keys(row)
        )
        write("client_contacts", contact)
      end
    end

    # 3. dependents -> tax_dependents
    def import_dependents
      existing = legacy_records(TaxDependent)
      each_row("dependents") do |row|
        dependent = existing[row["id"].to_s] || new_record(TaxDependent)
        assign("dependents", row, dependent,
          tax_client_id: required_mapping("tax_client", row["client_id"]),
          name: placeholder(text(row["name"]), UNNAMED_DEPENDENT, "dependent_name_filled"),
          date_of_birth: iso_date(row["date_of_birth"]), relationship: text(row["relationship"]),
          months_lived_with_client: row["months_lived_with_client"], is_student: row["is_student"] == true,
          is_disabled: row["is_disabled"] == true, can_be_claimed_by_other: row["can_be_claimed_by_other"] == true,
          **legacy_keys(row)
        )
        write("dependents", dependent)
      end
    end

    # 4. service_types -> practice_service_types (crosswalk practice_service_type).
    # A same-named type already in the catalog is adopted, not duplicated.
    # TaxServiceCatalogSync stays suppressed (Runner), so nothing reaches
    # live timekeeping before p4.05.
    def import_service_types
      existing = mapped_records(PracticeServiceType, "practice_service_type")
      each_row("service_types") do |row|
        name = squished(row["name"], 120).to_s
        type = existing[mapped("practice_service_type", row["id"])] ||
          PracticeServiceType.for_organization(@organization).find_by("lower(name) = ?", name.downcase) ||
          new_record(PracticeServiceType)
        assign("service_types", row, type,
          name: name, description: limited(row["description"], 2_000), color: color(row["color"]),
          position: position(row["position"]), is_active: row["is_active"] != false
        )
        write("service_types", type, "practice_service_type", row)
      end
    end

    # 5. service_tasks -> practice_service_tasks (crosswalk practice_service_task)
    def import_service_tasks
      existing = mapped_records(PracticeServiceTask, "practice_service_task")
      each_row("service_tasks") do |row|
        type_id = required_mapping("practice_service_type", row["service_type_id"])
        name = squished(row["name"], 120).to_s
        task = existing[mapped("practice_service_task", row["id"])] ||
          PracticeServiceTask.for_organization(@organization).where(practice_service_type_id: type_id)
            .find_by("lower(name) = ?", name.downcase) ||
          new_record(PracticeServiceTask)
        assign("service_tasks", row, task,
          practice_service_type_id: type_id, name: name, description: limited(row["description"], 2_000),
          position: position(row["position"]), is_active: row["is_active"] != false
        )
        write("service_tasks", task, "practice_service_task", row)
      end
    end

    # 6. client_service_types -> tax_client_service_types, keyed by its pair.
    def import_client_service_types
      each_row("client_service_types") do |row|
        link = TaxClientServiceType.for_organization(@organization).find_or_initialize_by(
          tax_client_id: required_mapping("tax_client", row["client_id"]),
          practice_service_type_id: required_mapping("practice_service_type", row["service_type_id"])
        )
        link.assign_attributes(created_at: row["created_at"], updated_at: row["updated_at"]) if link.new_record?
        write("client_service_types", link)
      end
    end

    # 7. workflow_stages -> tax_workflow_stages, keyed by slug. A legacy
    # default slug takes that platform default's behavior flags explicitly;
    # a custom stage has none. Each Payroll stage is claimed by at most one
    # legacy stage: a legacy default adopts the stage with its
    # platform_default_key (wherever an admin renamed it), and a custom slug
    # adopts only a custom stage. When the slug is held by a stage it can't
    # adopt, the legacy stage gets "<slug>_legacy", found again on a rerun.
    def import_workflow_stages
      stages = TaxWorkflowStage.for_organization(@organization).to_a
      claimed = Set.new.compare_by_identity
      each_row("workflow_stages") do |row|
        slug = row.fetch("slug").to_s
        default = TaxWorkflowStage::PLATFORM_DEFAULTS.find { |stage| stage[:platform_default_key] == slug }
        stage = adoptable_stage(stages, claimed, slug, default) || new_stage(stages, row, slug, default)
        claimed << stage
        assign("workflow_stages", row, stage,
          name: squished(row["name"], 80).to_s, description: limited(row["description"], 500), color: color(row["color"]),
          position: position(row["position"]), is_active: row["is_active"] != false,
          notify_client: row["notify_client"] == true,
          requires_signature_before_entry: default&.dig(:requires_signature_before_entry) == true,
          requests_signature_on_entry: default&.dig(:requests_signature_on_entry) == true,
          is_terminal: default&.dig(:is_terminal) == true, portal_action_kind: default&.dig(:portal_action_kind) || "none"
        )
        write("workflow_stages", stage)
        @stage_ids[Integer(row["id"])] = stage
      end
    end

    def adoptable_stage(stages, claimed, slug, default)
      open = stages.reject { |stage| claimed.include?(stage) }
      custom = ->(candidate) { open.find { |stage| stage.slug == candidate && stage.platform_default_key.nil? } }
      return open.find { |stage| stage.platform_default_key == slug } || custom.call(slug) if default

      stage_slugs(slug).lazy.filter_map { |candidate| custom.call(candidate) }.first
    end

    def new_stage(stages, row, slug, default)
      taken = stages.map(&:slug)
      candidate = stage_slugs(slug).find { |option| taken.exclude?(option) }
      raise RecordFailed, "workflow_stages legacy row #{Integer(row['id'])} failed: slug conflict" unless candidate

      @adjustments["workflow_stage_slug_disambiguated"] += 1 unless candidate == slug
      stage = new_record(TaxWorkflowStage)
      stage.slug = candidate
      stage.platform_default_key = slug if default && stages.none? { |other| other.platform_default_key == slug }
      stages << stage
      stage
    end

    def stage_slugs(slug)
      [ slug, "#{slug.first(60 - LEGACY_STAGE_SUFFIX.length)}#{LEGACY_STAGE_SUFFIX}" ]
    end

    # 8. tax_returns -> tax_returns (crosswalk tax_return). Written without
    # TaxReturn's callbacks, which would restamp or rederive legacy values;
    # the database checks and the signature-before-entry trigger still apply.
    def import_tax_returns
      existing = mapped_records(TaxReturn, "tax_return")
      each_row("tax_returns") do |row|
        tax_return = existing[mapped("tax_return", row["id"])] || adopted(TaxReturn, row) || new_record(TaxReturn)
        assign("tax_returns", row, tax_return, return_attributes(row))
        write("tax_returns", tax_return, "tax_return", row, validate: false)
      end
    end

    def return_attributes(row)
      stage = row["workflow_stage_id"] && @stage_ids.fetch(Integer(row["workflow_stage_id"])) do
        raise RecordFailed, "tax_returns legacy row #{Integer(row['id'])} failed: unmigrated workflow stage"
      end
      discount = Integer(row["discount_amount_cents"] || 0)
      {
        tax_client_id: required_mapping("tax_client", row["client_id"]), tax_year: row["tax_year"],
        return_type: row["return_type"], form_type: text(row["form_type"])&.first(60) || "general",
        jurisdiction: row["jurisdiction"], source: row["source"], priority: row["priority"], due_on: row["due_on"],
        # assigned_to_id and reviewed_by_id stay as they are: nil on a new
        # return, and p4.03's active-staff binding on a rerun.
        tax_workflow_stage_id: stage&.id,
        legacy_assigned_actor_name: @actors.name(row["assigned_to_id"]),
        legacy_reviewed_actor_name: @actors.name(row["reviewed_by_id"]),
        filing_status: row["filing_status"], filed_at: row["filed_at"], drt_confirmation: text(row["drt_confirmation"]),
        irs_confirmation: text(row["irs_confirmation"]), signature_status: signature_status(row, stage),
        signature_requested_at: row["signature_requested_at"], signed_at: row["signed_at"],
        tax_outcome_status: row["tax_outcome_status"], tax_outcome_amount_cents: Integer(row["tax_outcome_amount_cents"] || 0),
        tax_outcome_notes: text(row["tax_outcome_notes"]), base_fee_cents: Integer(row["base_fee_cents"] || 0),
        fee_line_items: fee_line_items(row["fee_line_items"]), discount_amount_cents: discount,
        discount_reason: discount.positive? ? placeholder(text(row["discount_reason"]), DISCOUNT_REASON, "discount_reason_filled") : text(row["discount_reason"]),
        amount_paid_cents: Integer(row["amount_paid_cents"] || 0), payment_status: row["payment_status"],
        paid_at: row["paid_at"], payment_notes: text(row["payment_notes"]), portal_visible: row["portal_visible"] == true,
        documents_enabled: row["documents_enabled"] != false, notes: text(row["notes"]), received_at: row["received_at"],
        completed_at: row["completed_at"], legacy_source_id: row["id"].to_s,
        created_at: row["created_at"], updated_at: row["updated_at"]
      }
    end

    def signature_status(row, stage)
      status = row["signature_status"].presence || "not_needed"
      return status if TaxReturn::SIGNATURE_COMPLETE_STATUSES.include?(status)

      filed = TaxReturn::FILED_STATUSES.include?(row["filing_status"]) || row["filed_at"].present?
      return status unless filed || stage&.requires_signature_before_entry

      @adjustments["signature_waived_for_history"] += 1
      "waived"
    end

    def fee_line_items(items)
      Array(items).map do |item|
        item = item.to_h
        label = [ item["label"], item["description"], item["name"] ].map { |value| squished(value, 120) }.compact.first
        { "label" => label || "Fee", "amount_cents" => Integer(item["amount_cents"] || 0) }
      end
    end

    # 9. income_sources -> tax_return_income_sources
    def import_income_sources
      existing = legacy_records(TaxReturnIncomeSource)
      each_row("income_sources") do |row|
        source = existing[row["id"].to_s] || new_record(TaxReturnIncomeSource)
        assign("income_sources", row, source,
          tax_return_id: required_mapping("tax_return", row["tax_return_id"]), source_type: text(row["source_type"])&.downcase,
          payer_name: placeholder(squished(row["payer_name"], 200), UNKNOWN_PAYER, "payer_name_filled"),
          notes: limited(row["notes"], 2_000), **legacy_keys(row)
        )
        write("income_sources", source)
      end
    end

    # 10. workflow_events -> tax_return_workflow_events (append-only, so an
    # event is written once and never rewritten). A user's event is
    # attributed by name, never to a Payroll login.
    def import_workflow_events
      existing = legacy_records(TaxReturnWorkflowEvent)
      each_row("workflow_events") do |row|
        next count("workflow_events", "unchanged") if existing.key?(row["id"].to_s)

        actor = if row["user_id"]
          { actor_type: "legacy", legacy_actor_name: @actors.name(row["user_id"]) || "Former user ##{Integer(row['user_id'])}",
            legacy_actor_email: @actors.email(row["user_id"]) }
        else
          { actor_type: "system" }
        end
        event = new_record(TaxReturnWorkflowEvent)
        event.assign_attributes(
          tax_return_id: required_mapping("tax_return", row["tax_return_id"]), event_type: row["event_type"],
          description: (text(row["description"]) || row["event_type"].to_s.humanize).first(500),
          old_value: text(row["old_value"])&.first(500), new_value: text(row["new_value"])&.first(500),
          metadata: {}, occurred_at: row["created_at"], legacy_source_id: row["id"].to_s, **actor
        )
        write("workflow_events", event)
      end
    end

    # 11. documents -> tax_return_documents. The file is copied and verified
    # (DocumentCopier) before its row is written, and lands pending in
    # quarantine for the malware scan, which alone promotes it to the vault.
    def import_documents
      existing = legacy_records(TaxReturnDocument)
      each_row("documents") do |row|
        category = document_category(row)
        @adjustments["documents_hidden_staff_drafts"] += 1 if STAFF_DRAFT_CATEGORIES.include?(category)
        tax_return = TaxReturn.for_organization(@organization).find(required_mapping("tax_return", row["tax_return_id"]))
        filename = document_filename(row["filename"])
        content_type = document_content_type(row, filename)
        if (document = existing[row["id"].to_s])
          verify_document_identity!(row, document, tax_return_id: tax_return.id, filename: filename, content_type: content_type,
            byte_size: @objects.byte_size(row.fetch("s3_key")))
          next count("documents", "unchanged")
        end

        key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: @organization.id,
          tax_return_id: tax_return.id, filename: filename, token: DocumentCopier.token(row["id"]))
        copy = @copier.copy!(legacy_key: row.fetch("s3_key"), destination_key: key, content_type: content_type)

        document = new_record(TaxReturnDocument)
        document.assign_attributes(
          tax_client_id: tax_return.tax_client_id, tax_return_id: tax_return.id, category: category, filename: filename,
          content_type: content_type, byte_size: copy.byte_size, checksum_sha256: copy.checksum_sha256,
          client_visible: STAFF_DRAFT_CATEGORIES.exclude?(category), scan_status: "pending", quarantine_key: copy.key,
          upload_source: "legacy_import", legacy_uploaded_by_name: uploaded_by_name(row), **legacy_keys(row),
          # Its pending scan starts now: the scan recovery sweep ages a pending
          # document from updated_at, so a legacy one would read as stuck.
          updated_at: Time.current
        )
        begin
          write("documents", document)
        rescue StandardError
          # Leave no orphan in quarantine: the row is what makes the file findable.
          DocumentCopier.discard(@storage, copy.key) unless copy.reused
          raise
        end
        ScanTaxReturnDocumentJob.perform_later(document.id, @organization.id) if @enqueue_scans
      end
    end

    # A migrated file never changes; a legacy row that now names another
    # return or a different file fails closed rather than reading unchanged.
    # (Parity re-checks the SHA-256.)
    def verify_document_identity!(row, document, **expected)
      drifted = DOCUMENT_IDENTITY.reject { |name| document.public_send(name) == expected.fetch(name.to_sym) }
      return if drifted.empty?

      raise RecordFailed, "documents legacy row #{Integer(row['id'])} failed: source changed #{drifted.join(', ')}"
    end

    def document_category(row)
      type = row["document_type"].to_s.strip.downcase
      TaxReturnDocument::CATEGORIES.include?(type) ? type : "other"
    end

    def document_filename(name)
      cleaned = name.to_s.gsub(%r{[/\\[:cntrl:]]}, "_").squish
      cleaned.present? ? cleaned.last(255) : "document"
    end

    def document_content_type(row, filename)
      allowed = ClientDocumentFileValidator::TYPES.values.uniq
      return row["content_type"] if allowed.include?(row["content_type"])

      ClientDocumentFileValidator::TYPES.fetch(File.extname(filename).delete_prefix(".").downcase) do
        raise RecordFailed, "documents legacy row #{Integer(row['id'])} failed: unsupported content type"
      end
    end

    def uploaded_by_name(row)
      @actors.name(row["uploaded_by_id"]) || (INTAKE_UPLOADER if row["upload_source"] == "intake")
    end

    # 12. intake_submissions -> tax_intake_submissions. The payload is
    # written through TaxIntakeSubmission's encrypted attribute with bank
    # numbers scrubbed, and the submission gets a fresh, never-issued upload
    # token that is already revoked, so no old link can upload again.
    def import_intake_submissions
      existing = legacy_records(TaxIntakeSubmission)
      each_row("intake_submissions") do |row|
        submission = existing[row["id"].to_s] || new_record(TaxIntakeSubmission)
        tax_return = TaxReturn.for_organization(@organization).find(required_mapping("tax_return", row["tax_return_id"]))
        status = INTAKE_STATUSES.fetch(row["status"]) do
          raise RecordFailed, "intake_submissions legacy row #{Integer(row['id'])} failed: unknown status"
        end
        @adjustments["intake_needs_review_unresolved"] += 1 if row["status"] == "needs_review"
        reviewed_at = row["reviewed_at"] || row["submitted_at"]
        if submission.new_record?
          submission.assign_attributes(
            upload_token_digest: Digest::SHA256.hexdigest(SecureRandom.bytes(32)),
            upload_token_expires_at: time(row["submitted_at"]) + TaxIntakeSubmission::UPLOAD_TOKEN_TTL,
            upload_token_revoked_at: reviewed_at
          )
        end
        assign("intake_submissions", row, submission,
          tax_client_id: tax_return.tax_client_id, tax_return_id: tax_return.id,
          matched_tax_client_id: mapped("tax_client", row["matched_client_id"]), source: "public_intake",
          status: status, payload: intake_payload(row["payload"]), submitted_at: row["submitted_at"],
          reviewed_at: reviewed_at, **legacy_keys(row)
        )
        write("intake_submissions", submission)
      end
    end

    def intake_payload(payload)
      payload = payload.to_h.deep_dup
      return payload if (payload.keys & TaxIntakeSubmission::BANK_FIELDS).empty?

      @adjustments["intake_bank_values_scrubbed"] += 1
      payload.except(*TaxIntakeSubmission::BANK_FIELDS).merge("bank_details_scrubbed" => true)
    end

    # Shared plumbing.

    def each_row(table)
      @source.rows(table).each do |row|
        yield row
      rescue ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid, ActiveRecord::RecordNotFound, ArgumentError,
             TypeError => error
        # cause: nil keeps PostgreSQL's DETAIL (row values) off the error chain.
        raise TaxMigration.record_failed(table, row["id"], error), cause: nil
      rescue DecryptionFailed, DocumentVerificationFailed, SourceError, TaxDocumentStorage::StorageError => error
        # Already scrubbed; name the row and keep the class.
        raise error.class, TaxMigration.row_failure(table, row["id"], error.message), cause: nil
      end
    end

    # Saves record if it changed, and records its crosswalk entry in the
    # same transaction.
    def write(table, record, entity_type = nil, row = nil, validate: true)
      outcome = if record.new_record? then "created"
      elsif record.changed? then "updated"
      else "unchanged"
      end
      ActiveRecord::Base.transaction(requires_new: true) do
        record.save!(validate: validate) unless outcome == "unchanged"
        map!(entity_type, row.fetch("id"), record.id) if entity_type
      end
      count(table, outcome)
    end

    def count(table, outcome)
      @stats.fetch(table)[outcome] += 1
    end

    def crosswalk(entity_type)
      @crosswalk[entity_type] ||= LegacyTaxIdMapping.native_ids(@organization, entity_type)
    end

    def mapped(entity_type, legacy_id)
      legacy_id.nil? ? nil : crosswalk(entity_type)[Integer(legacy_id)]
    end

    def required_mapping(entity_type, legacy_id)
      mapped(entity_type, legacy_id) || raise(RecordFailed, "Unmigrated #{entity_type} legacy row #{legacy_id.inspect}")
    end

    def map!(entity_type, legacy_id, native_id)
      legacy_id = Integer(legacy_id)
      current = crosswalk(entity_type)[legacy_id]
      return if current == native_id
      raise RecordFailed, "#{entity_type} legacy row #{legacy_id} is already mapped elsewhere" if current

      LegacyTaxIdMapping.create!(organization: @organization, entity_type: entity_type, legacy_id: legacy_id, native_id: native_id)
      crosswalk(entity_type)[legacy_id] = native_id
    end

    def mapped_records(model, entity_type)
      model.for_organization(@organization).where(id: crosswalk(entity_type).values).index_by(&:id)
    end

    def legacy_records(model)
      model.for_organization(@organization).where.not(legacy_source_id: nil).index_by(&:legacy_source_id)
    end

    # A row written earlier by legacy_source_id without a crosswalk entry
    # (a live-migration CSV import) is adopted rather than duplicated.
    def adopted(model, row)
      model.for_organization(@organization).find_by(legacy_source_id: row["id"].to_s)
    end

    # Assigns attributes, leaving out a read-only column whose value is
    # unchanged on a migrated row. A source change to one (a legacy return
    # moved to another client) fails closed rather than diverging.
    def assign(table, row, record, attributes)
      if record.persisted?
        readonly = attributes.slice(*record.class.readonly_attributes.map(&:to_sym))
        changed = readonly.reject { |name, value| record.public_send(name) == record.class.type_for_attribute(name).cast(value) }
        if changed.any?
          raise RecordFailed, "#{table} legacy row #{Integer(row['id'])} failed: read-only #{changed.keys.sort.join(', ')} changed"
        end
        attributes = attributes.except(*readonly.keys)
      end
      record.assign_attributes(attributes)
    end

    def new_record(model)
      model.new(organization_id: @organization.id)
    end

    def legacy_keys(row)
      { legacy_source_id: row["id"].to_s, created_at: row["created_at"], updated_at: row["updated_at"] }.compact
    end

    def text(value)
      value.to_s.strip.presence
    end

    # Squished like the models' name callbacks and cut to their length, so a
    # rerun compares equal to what was saved.
    def squished(value, limit)
      value.to_s.squish.first(limit).strip.presence
    end

    def limited(value, limit)
      text(value)&.first(limit)&.strip.presence
    end

    # A live snapshot hands over Times (keeping microseconds); a string is parsed.
    def time(value)
      value.is_a?(Time) ? value : Time.zone.parse(value.to_s)
    end

    def placeholder(value, fallback, adjustment)
      return value if value

      @adjustments[adjustment] += 1
      fallback
    end

    def iso_date(value)
      return nil if value.blank?

      value.is_a?(Date) ? value.iso8601 : Date.iso8601(value.to_s.first(10)).iso8601
    rescue Date::Error
      value.to_s
    end

    def filing_status(value)
      value = text(value)&.downcase
      FILING_STATUSES.fetch(value, value)
    end

    def color(value)
      value.to_s.match?(/\A#\h{6}\z/) ? value : nil
    end

    def position(value)
      Integer(value || 0).clamp(0, 10_000)
    end
  end
end
