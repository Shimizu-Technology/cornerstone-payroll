# frozen_string_literal: true

module W2c
  # Writes for W-2c correction batches. Every write takes the canonical lock
  # chain (Organization -> Company -> CompanyModuleSwitch -> W2cCorrectionBatch
  # -> ClientDocument) and requires the corrected filings switch to be on.
  # Recorded batches stay readable after the switch is turned off.
  class BatchService
    class Error < StandardError; end
    class ValidationError < Error; end
    class NotFound < Error; end
    class PracticeCopyBlocked < Error; end
    class Forbidden < Error; end

    class Conflict < Error
      def code
        "baseline_conflict"
      end
    end

    # A combined SSA + Guam DRT batch whose shared baselines diverged after
    # review; it must be split into single-agency batches.
    class CombinedBaselineDiverged < Conflict
      def code
        "combined_baseline_diverged"
      end
    end

    SWITCH_OFF_MESSAGE = "Corrected filings, notices & commit receipts is turned off for this company. Recorded W-2c batches stay read-only."
    PRACTICE_COPY_MESSAGE = "Test workspaces cannot prepare W-2c corrections."
    MARK_READY_FORBIDDEN_MESSAGE = "Marking a W-2c batch ready to file needs manager or admin access, or client management for this client."
    SSN_TEXT_MESSAGE = "cannot contain an SSN. Refer to the employee by name instead."
    # Changing any of these changes what Previously Reported was verified
    # against, so verification and the shared attestation are cleared.
    ORIGINAL_SOURCE_ATTRIBUTES = %w[
      ssa_original_filing_record_id drt_original_filing_record_id
      ssa_external_original_reference drt_external_original_reference
      ssa_external_original_document_id drt_external_original_document_id
    ].freeze

    def initialize(actor:, ip_address: nil, user_agent: nil, expected_organization_id: nil, revalidate: nil)
      @actor = actor
      @ip_address = ip_address
      @user_agent = user_agent
      @expected_organization_id = expected_organization_id
      @revalidate = revalidate
    end

    def create!(company:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      tax_year = parse_tax_year!(attrs[:tax_year])
      with_company_write_locks(company) do |locked_company|
        batch = W2cCorrectionBatch.new(
          company: locked_company,
          tax_year: tax_year,
          sequence_number: W2cCorrectionBatch.next_sequence_number(company_id: locked_company.id, tax_year: tax_year),
          target_agencies: parse_target_agencies!(attrs.fetch(:target_agencies, %w[ssa drt])),
          status: "draft",
          prepared_by: @actor
        )
        assign_editable_attributes!(batch, attrs)
        sync_channel_state!(batch, explicit_channel: attrs.key?(:ssa_submission_channel))
        batch.save!
        audit!(batch, "w2c_correction_batches#create", { tax_year: batch.tax_year, target_agencies: batch.target_agencies, ssa_submission_channel: batch.ssa_submission_channel })
        batch
      end
    end

    def update!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh|
        require_editable!(fresh)
        if attrs.key?(:target_agencies)
          agencies = parse_target_agencies!(attrs[:target_agencies])
          if agencies != fresh.target_agencies
            fresh.target_agencies = agencies
            clear_baseline_verification(fresh)
          end
        end
        assign_editable_attributes!(fresh, attrs)
        detached = detach_external_proof_for_in_app_originals(fresh)
        clear_baseline_verification(fresh) if (fresh.changed & ORIGINAL_SOURCE_ATTRIBUTES).any?
        sync_channel_state!(fresh, explicit_channel: attrs.key?(:ssa_submission_channel))
        fresh.save!
        audit!(fresh, "w2c_correction_batches#update", { changed: fresh.previous_changes.keys - %w[updated_at lock_version] })
        detached.each { |metadata| audit!(fresh, W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION, metadata) }
        fresh
      end
    end

    def upsert_item!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      employee_id = parse_positive_id!(attrs[:employee_id], "employee")
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh|
        require_editable!(fresh)
        employee = Employee.find_by(id: employee_id, company_id: fresh.company_id)
        raise NotFound, "Employee not found" unless employee

        item = fresh.items.find_or_initialize_by(employee_id: employee.id)
        item.company_id = fresh.company_id
        created = item.new_record?

        baseline_agency = attrs[:use_cumulative_baseline].to_s.presence
        if baseline_agency
          apply_cumulative_baseline!(fresh, item, baseline_agency, expected_fingerprint: attrs[:expected_baseline_fingerprint])
        else
          item.before_values = W2c::Fields.normalize(attrs[:before_values]) if attrs.key?(:before_values)
          item.before_ssn = W2c::Ssn.normalize!(attrs[:before_ssn], label: "Previously Reported SSN") if attrs[:before_ssn].present?
        end
        item.after_values = W2c::Fields.normalize(attrs[:after_values]) if attrs.key?(:after_values)
        if truthy?(attrs[:use_employee_ssn_for_after])
          raise ValidationError, "#{employee.full_name} has no valid SSN on file" unless employee.valid_filing_ssn?

          item.after_ssn = W2c::Ssn.normalize!(employee.ssn_encrypted)
        elsif truthy?(attrs[:clear_after_ssn])
          item.after_ssn = nil
        elsif attrs[:after_ssn].present?
          item.after_ssn = W2c::Ssn.normalize!(attrs[:after_ssn], label: "Correct SSN")
        end
        item.correction_reason = attrs[:correction_reason].to_s.strip.presence if attrs.key?(:correction_reason)
        item.save!

        clear_baseline_verification(fresh)
        fresh.items.reload
        sync_channel_state!(fresh, explicit_channel: false)
        touch_batch!(fresh)
        audit!(fresh, created ? "w2c_correction_batches#add_item" : "w2c_correction_batches#update_item", {
          item_id: item.id,
          employee_id: item.employee_id,
          changed_fields: item.changed_fields,
          ssn_changed: item.ssn_changed?
        })
        item
      end
    rescue W2c::Fields::InvalidValue, W2c::Ssn::InvalidSsn => e
      raise ValidationError, e.message
    end

    def destroy_item!(batch:, item_id:, lock_version:)
      id = parse_positive_id!(item_id, "correction item")
      with_batch_write_locks(batch, lock_version: lock_version) do |fresh|
        require_editable!(fresh)
        item = fresh.items.find_by(id: id)
        raise NotFound, "Correction item not found" unless item

        item.destroy!
        clear_baseline_verification(fresh)
        fresh.items.reload
        sync_channel_state!(fresh, explicit_channel: false)
        touch_batch!(fresh)
        audit!(fresh, "w2c_correction_batches#remove_item", { item_id: id, employee_id: item.employee_id })
        fresh
      end
    end

    def add_baseline_adjustment!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh|
        require_editable!(fresh)
        agency = attrs[:agency].to_s
        raise ValidationError, "Choose SSA or Guam DRT for the adjustment" unless fresh.targets?(agency)

        employee_id = parse_positive_id!(attrs[:employee_id], "employee")
        raise NotFound, "Employee not found" unless Employee.exists?(id: employee_id, company_id: fresh.company_id)

        source = attrs[:source].to_s
        raise ValidationError, "Choose agency examination or outside correction" unless source.in?(W2cCorrectionBatch::BASELINE_ADJUSTMENT_SOURCES)

        values = W2c::Fields.stringify(attrs[:values])
        raise ValidationError, "Enter at least one adjusted Previously Reported value" if values.empty?

        # Leaf-level: only the Box 12 codes and Box 13 checkboxes entered.
        partial = W2c::Fields.normalize_partial(values)
        verified_on = parse_past_date!(attrs[:verified_on], "Verified date")
        effective_on = attrs[:effective_on].present? ? parse_past_date!(attrs[:effective_on], "Agency effective date") : verified_on
        proof = attrs[:proof_reference].to_s.strip
        raise ValidationError, "Describe the proof for this adjustment (agency letter, notice number, or retained file)" if proof.empty?
        raise ValidationError, "The proof reference #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(proof)
        reason = attrs[:reason].to_s.strip
        raise ValidationError, "Explain why the baseline is adjusted" if reason.empty?
        raise ValidationError, "The adjustment reason #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(reason)

        fresh.baseline_adjustments = Array(fresh.baseline_adjustments) + [ {
          "agency" => agency,
          "employee_id" => employee_id,
          "values" => partial,
          "source" => source,
          "reason" => reason.first(1000),
          "proof_reference" => proof.first(255),
          "verified_on" => verified_on.iso8601,
          "effective_on" => effective_on.iso8601,
          "verified_by_id" => @actor&.id,
          "recorded_at" => Time.current.utc.iso8601(6)
        } ]
        clear_baseline_verification(fresh)
        fresh.save!
        audit!(fresh, "w2c_correction_batches#add_baseline_adjustment", { agency: agency, employee_id: employee_id, fields: partial.keys, source: source })
        fresh
      end
    rescue W2c::Fields::InvalidValue => e
      raise ValidationError, e.message
    end

    def verify_baseline!(batch:, lock_version:)
      with_batch_write_locks(batch, lock_version: lock_version) do |fresh|
        require_editable!(fresh)
        items = fresh.items.to_a
        raise ValidationError, "Add at least one employee correction before verifying Previously Reported values" if items.empty?
        ensure_proof_usable!(fresh)

        check_baselines!(fresh, items, stage: :verify)
        fresh.baseline_verified_at = Time.current
        fresh.baseline_verified_by = @actor
        fresh.save!
        audit!(fresh, "w2c_correction_batches#verify_baseline", { item_count: items.size })
        fresh
      end
    end

    def review!(batch:, lock_version:)
      with_batch_write_locks(batch, lock_version: lock_version) do |fresh|
        raise ValidationError, "Only draft batches can be marked reviewed" unless fresh.status == "draft"

        blockers = W2c::Readiness.review_blockers(fresh)
        raise ValidationError, blockers.join(" ") if blockers.any?

        check_baselines!(fresh, fresh.items.to_a, stage: :review)
        sync_channel_state!(fresh, explicit_channel: false)
        fresh.status = "reviewed"
        fresh.reviewed_by = @actor
        fresh.reviewed_at = Time.current
        fresh.save!
        audit!(fresh, "w2c_correction_batches#review", { item_count: fresh.items.size, ssa_submission_channel: fresh.ssa_submission_channel, manual_ssa_review_required: fresh.manual_ssa_review_required })
        fresh
      end
    end

    def confirm_ssa_complete!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh|
        raise ValidationError, "SSA Complete can be confirmed on draft or reviewed batches only" unless fresh.status.in?(%w[draft reviewed])
        raise ValidationError, "This batch does not target SSA" unless fresh.targets?("ssa")

        original = fresh.ssa_original_filing_record
        if original && original.status.in?(W2cCorrectionBatch::SSA_COMPLETE_BLOCKED_STATUSES)
          raise ValidationError, "The in-app SSA original is #{original.status.humanize.downcase}. A rejected or still-submitted original cannot be confirmed SSA Complete."
        end
        if original && !W2c::Readiness.current_original?(original, agency: "ssa")
          raise ValidationError, "The linked SSA original was replaced and is no longer the active original. Link the current original before confirming SSA Complete."
        end
        unless original || fresh.ssa_external_original_reference.present?
          raise ValidationError, "Link the SSA original before confirming SSA Complete"
        end

        verified_on = parse_past_date!(attrs[:verified_on], "SSA Complete verified date")
        note = attrs[:reference_or_note].to_s.strip
        raise ValidationError, "Enter the BSO status reference or a note describing how SSA Complete was verified" if note.empty?
        raise ValidationError, "The BSO reference or note #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(note)

        fresh.ssa_original_complete_verified = true
        existing_meta = (fresh.ssa_original_complete_metadata || {}).except(*W2cCorrectionBatch::SSA_COMPLETE_METADATA_KEYS)
        fresh.ssa_original_complete_metadata = existing_meta.merge({
          "verified_on" => verified_on.iso8601,
          "reference_or_note" => note.first(500),
          "verified_by_id" => @actor&.id,
          "verified_at" => Time.current.utc.iso8601,
          "original_source" => original ? "in_app" : "external",
          "original_status" => original&.status,
          # Binds the confirmation to this exact original; Readiness refuses
          # ready-to-file if the linked original no longer matches.
          "original_filing_record_id" => original&.id,
          "external_reference_fingerprint" => (fresh.ssa_external_reference_fingerprint unless original)
        }.compact)
        fresh.save!
        audit!(fresh, "w2c_correction_batches#confirm_ssa_complete", { verified_on: verified_on.iso8601, original_source: original ? "in_app" : "external" })
        fresh
      end
    end

    def record_form_8508_waiver!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh|
        raise ValidationError, "Form 8508 waivers can only be updated on draft or reviewed batches" unless fresh.status.in?(%w[draft reviewed])
        raise ValidationError, "This batch does not target SSA" unless fresh.targets?("ssa")

        meta = (fresh.ssa_original_complete_metadata || {}).deep_dup
        if truthy?(attrs[:clear])
          meta.delete("form_8508_waiver")
          meta.delete("manual_ssa_review")
          fresh.ssa_original_complete_metadata = meta
          fresh.ssa_submission_channel = nil if fresh.ssa_submission_channel == "paper_ssa"
          sync_channel_state!(fresh, explicit_channel: false)
          fresh.save!
          audit!(fresh, "w2c_correction_batches#record_form_8508_waiver", { cleared: true })
          return fresh
        end

        reference = attrs[:reference].to_s.strip
        raise ValidationError, "Enter the IRS Form 8508 waiver approval reference" if reference.empty?
        raise ValidationError, "The Form 8508 waiver reference #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(reference)

        approved_on = parse_past_date!(attrs[:approved_on], "Form 8508 waiver approval date")
        notes = attrs[:notes].to_s.strip.first(1000).presence
        raise ValidationError, "The Form 8508 waiver notes #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(notes)

        meta["form_8508_waiver"] = {
          "reference" => reference.first(120),
          "approved_on" => approved_on.iso8601,
          "notes" => notes,
          "recorded_by_id" => @actor&.id,
          "recorded_at" => Time.current.utc.iso8601
        }.compact
        meta.delete("manual_ssa_review")
        fresh.ssa_original_complete_metadata = meta
        fresh.ssa_submission_channel = "paper_ssa" if truthy?(attrs[:select_paper_ssa])
        sync_channel_state!(fresh, explicit_channel: truthy?(attrs[:select_paper_ssa]))
        fresh.save!
        audit!(fresh, "w2c_correction_batches#record_form_8508_waiver", {
          approved_on: approved_on.iso8601,
          ssa_submission_channel: fresh.ssa_submission_channel,
          manual_ssa_review_required: fresh.manual_ssa_review_required
        })
        fresh
      end
    end

    def attest_manual_ssa_review!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh, locked_company|
        require_ready_permission!(locked_company)
        raise ValidationError, "Manual SSA review sign-off can only be recorded on draft or reviewed batches" unless fresh.status.in?(%w[draft reviewed])
        raise ValidationError, "This batch does not target SSA" unless fresh.targets?("ssa")

        eligibility = W2c::ChannelEligibility.evaluate(fresh)
        unless eligibility.manual_ssa_review_required
          raise ValidationError, "This batch does not currently require manual SSA/CPA review sign-off"
        end

        reviewed_on = parse_past_date!(attrs[:reviewed_on], "Manual SSA review date")
        proof = attrs[:exception_proof_reference].to_s.strip
        raise ValidationError, "Enter the documented exception proof reference for manual SSA/CPA review" if proof.empty?
        raise ValidationError, "The exception proof reference #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(proof)

        notes = attrs[:notes].to_s.strip.first(1000).presence
        raise ValidationError, "The manual review notes #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(notes)

        meta = (fresh.ssa_original_complete_metadata || {}).deep_dup
        reason_codes = eligibility.manual_ssa_review_reason_codes.sort
        meta["manual_ssa_review"] = {
          "attested" => true,
          "reviewed_on" => reviewed_on.iso8601,
          "exception_proof_reference" => proof.first(255),
          "reason_codes" => reason_codes,
          "notes" => notes,
          "reviewed_by_id" => @actor&.id,
          "reviewed_at" => Time.current.utc.iso8601
        }.compact
        fresh.ssa_original_complete_metadata = meta
        fresh.manual_ssa_review_required = true
        fresh.save!
        audit!(fresh, "w2c_correction_batches#attest_manual_ssa_review", {
          reviewed_on: reviewed_on.iso8601,
          reasons_count: eligibility.manual_ssa_review_reasons.size,
          reason_codes: reason_codes
        })
        fresh
      end
    end

    # Confirms an SSA and Guam DRT combined batch's shared baselines when
    # neither agency has W-2c history that verifies them (first correction):
    # staff check each agency's filed original independently.
    def attest_shared_baseline!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh|
        require_editable!(fresh)
        raise ValidationError, "Only combined SSA and Guam DRT batches need this confirmation" unless fresh.combined?
        unless truthy?(attrs[:ssa_baseline_verified]) && truthy?(attrs[:drt_baseline_verified])
          raise ValidationError, "Check both the SSA original and the Guam DRT original, then confirm each one."
        end

        verified_on = parse_past_date!(attrs[:verified_on], "Verified date")
        note = attrs[:reference_or_note].to_s.strip
        raise ValidationError, "Describe how each agency's original was checked" if note.empty?
        raise ValidationError, "The note #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(note)

        fresh.shared_baseline_attestation = {
          "ssa_baseline_verified" => true,
          "drt_baseline_verified" => true,
          "verified_on" => verified_on.iso8601,
          "reference_or_note" => note.first(500),
          "verified_by_id" => @actor&.id,
          "verified_at" => Time.current.utc.iso8601
        }
        fresh.save!
        audit!(fresh, "w2c_correction_batches#attest_shared_baseline", { verified_on: verified_on.iso8601 })
        fresh
      end
    end

    def mark_ready!(batch:, lock_version:)
      with_batch_write_locks(batch, lock_version: lock_version) do |fresh, locked_company|
        require_ready_permission!(locked_company)
        raise ValidationError, "Only reviewed batches can be marked ready to file" unless fresh.status == "reviewed"
        ensure_proof_usable!(fresh)

        blockers = W2c::Readiness.ready_blockers(fresh)
        raise ValidationError, blockers.join(" ") if blockers.any?

        check_baselines!(fresh, fresh.items.to_a, stage: :ready)
        sync_channel_state!(fresh, explicit_channel: false)
        fresh.status = "ready_to_file"
        fresh.inputs_fingerprint = fresh.compute_inputs_fingerprint
        fresh.save!
        audit!(fresh, "w2c_correction_batches#mark_ready", {
          inputs_fingerprint: fresh.inputs_fingerprint,
          ssa_submission_channel: fresh.ssa_submission_channel,
          manual_ssa_review_required: fresh.manual_ssa_review_required
        })
        fresh
      end
    end

    def void!(batch:, lock_version:, reason:)
      with_batch_write_locks(batch, lock_version: lock_version) do |fresh|
        raise ValidationError, "#{fresh.status.humanize} batches cannot be voided" unless fresh.voidable?
        if fresh.linked_to_amendment_filing?
          raise ValidationError, "This batch is linked to an SSA or Guam DRT amendment filing that was not rejected, so it stays on record. Record the agency outcome on that filing instead."
        end

        note = reason.to_s.strip
        raise ValidationError, "Explain why this batch is voided" if note.empty?
        raise ValidationError, "The void reason #{SSN_TEXT_MESSAGE}" if W2c::Fields.ssn_text?(note)

        previous = fresh.status
        fresh.status = "voided"
        fresh.save!
        audit!(fresh, "w2c_correction_batches#void", { from_status: previous, reason: note.first(500) })
        fresh
      end
    end

    def update_furnishing!(batch:, item_id:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      id = parse_positive_id!(item_id, "correction item")
      method = attrs[:furnishing_method].to_s
      raise ValidationError, "Choose how the W-2c copy was furnished" unless method.in?(W2cCorrectionItem::FURNISHING_METHODS)

      with_batch_write_locks(batch) do |fresh|
        raise ValidationError, "Voided batches cannot record furnishing" if fresh.status == "voided"

        item = fresh.items.lock.find_by(id: id)
        raise NotFound, "Correction item not found" unless item

        previous = item.furnishing_method
        if method == "pending"
          item.assign_attributes(furnishing_method: "pending", furnished_at: nil, furnished_by: nil)
        else
          furnished_on = attrs[:furnished_on].present? ? parse_past_date!(attrs[:furnished_on], "Furnished date") : PayrollBusinessClock.today
          item.assign_attributes(
            furnishing_method: method,
            furnished_at: ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE].local(furnished_on.year, furnished_on.month, furnished_on.day, 12),
            furnished_by: @actor
          )
        end
        item.save!
        audit!(fresh, "w2c_correction_batches#update_furnishing", {
          item_id: item.id, employee_id: item.employee_id, from: previous, to: item.furnishing_method
        })
        item
      end
    end

    def update_drt_sibling_tracking!(batch:, attributes:)
      attrs = attributes.to_h.symbolize_keys
      with_batch_write_locks(batch, lock_version: attrs[:lock_version]) do |fresh|
        raise ValidationError, "This batch does not target Guam DRT" unless fresh.targets?("drt")
        raise ValidationError, "Voided batches cannot be updated" if fresh.status == "voided"

        status = attrs[:status].to_s
        raise ValidationError, "Choose a valid Guam DRT W-2cGU status" unless status.in?(W2cCorrectionBatch::DRT_SIBLING_STATUSES)
        channel = attrs[:channel].to_s.presence
        if channel && !channel.in?(W2cCorrectionBatch::DRT_SIBLING_CHANNELS)
          raise ValidationError, "Choose GuamTax upload, paper, or in-person filing for the W-2cGU"
        end
        submitted_on = attrs[:submitted_on].present? ? parse_past_date!(attrs[:submitted_on], "W-2cGU submitted date") : nil
        if status.in?(%w[submitted accepted rejected]) && submitted_on.nil?
          raise ValidationError, "Enter the date the W-2cGU was submitted to Guam DRT"
        end

        fresh.drt_sibling_tracking = {
          "channel" => channel,
          "status" => status,
          "reference" => attrs[:reference].to_s.strip.first(255).presence,
          "submitted_on" => submitted_on&.iso8601,
          "notes" => attrs[:notes].to_s.strip.first(1000).presence,
          "updated_at" => Time.current.utc.iso8601,
          "updated_by_id" => @actor&.id
        }.compact
        fresh.save!
        audit!(fresh, "w2c_correction_batches#update_drt_sibling_tracking", { status: status, channel: channel })
        fresh
      end
    end

    # Uploads (or links an existing) client document as the agency's
    # external original proof. Replacing proof keeps the previous document
    # retained and records an immutable AuditLog replacement entry.
    def upload_external_evidence!(batch:, agency:, file:, lock_version:, title: nil)
      agency = parse_agency!(agency)
      raise ValidationError, "Choose a file to upload" unless file.present?
      unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename) && file.respond_to?(:content_type)
        raise ValidationError, "Please choose a file from your device and try again."
      end
      precheck_switch!(batch.company)

      # Proof file names reach JSON, the audit trail, and storage keys, so
      # SSN-shaped digits in them are redacted before anything is stored.
      file_name = W2c::Fields.redact_ssn_text(file.original_filename.to_s)
      content_type = begin
        ClientDocumentFileValidator.new(file).validate!
      rescue ClientDocumentFileValidator::InvalidFile => e
        raise ValidationError, "#{file_name}: #{e.message}"
      end

      file_key = upload_file_key(batch.company_id, file_name)
      storage = R2StorageService.new
      uploaded = false
      committed = false
      begin
        storage.upload(file_key, file.tempfile || file, content_type: content_type)
        uploaded = true
        result = with_batch_write_locks(batch, lock_version: lock_version) do |fresh, locked_company|
          require_external_original!(fresh, agency)
          document = ClientDocument.create_for_link!(
            company: locked_company,
            uploaded_by: @actor,
            title: W2c::Fields.redact_ssn_text(title.to_s.strip).presence || "#{fresh.display_name} #{agency.upcase} original proof — #{file_name}",
            category: "filing_evidence",
            file_name: file_name,
            file_key: file_key,
            content_type: content_type,
            file_size: file.size,
            preview_status: ClientDocument.initial_preview_status_for(file),
            visible_to_client: false,
            shared_by_staff: true,
            evidence_retained: true
          )
          link_locked_document!(fresh, agency, document, source: "upload")
          document.start_scan_after_link!
          [ fresh, document ]
        end
        committed = true
        result
      rescue StandardError
        cleanup_upload!(storage, file_key) if uploaded && !committed
        raise
      end
    end

    def link_external_evidence!(batch:, agency:, client_document_id:, lock_version:)
      agency = parse_agency!(agency)
      document_id = parse_positive_id!(client_document_id, "document")
      with_batch_write_locks(batch, lock_version: lock_version) do |fresh, locked_company|
        require_external_original!(fresh, agency)
        document = ClientDocument.find_by(id: document_id, company_id: locked_company.id)
        raise NotFound, "Document not found" unless document

        link_locked_document!(fresh, agency, document, source: "linked")
        [ fresh, document ]
      end
    end

    def self.evidence_document_ids(batch)
      ids = [ batch.ssa_external_original_document_id, batch.drt_external_original_document_id ]
      AuditLog.where(company_id: batch.company_id, record_type: "w2c_correction_batches", record_id: batch.id,
        action: W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION).find_each do |log|
        ids << log.metadata["new_document_id"] << log.metadata["previous_document_id"]
      end
      filing_record_ids = [ batch.ssa_filing_record_id, batch.drt_filing_record_id ].compact
      if filing_record_ids.any?
        ids.concat(
          PayrollFilingEvent.where(company_id: batch.company_id, payroll_filing_record_id: filing_record_ids)
            .where.not(evidence_document_id: nil)
            .pluck(:evidence_document_id)
        )
      end
      ids.compact.map(&:to_i).uniq
    end

    private

    def with_company_write_locks(company)
      expected_org_id = @expected_organization_id || company.organization_id
      ModuleSwitch.with_open_locks(company, [ W2cCorrectionBatch::SWITCH_KEY ], expected_organization_id: expected_org_id) do |locked|
        locked_company = locked.fetch(:company)
        raise PracticeCopyBlocked, PRACTICE_COPY_MESSAGE if locked_company.practice_copy?

        @revalidate&.call(locked_company)
        raise ModuleSwitch::Off, SWITCH_OFF_MESSAGE unless locked.fetch(:activations)[W2cCorrectionBatch::SWITCH_KEY]

        yield locked_company
      end
    end

    def with_batch_write_locks(batch, lock_version: :not_required)
      with_company_write_locks(batch.company) do |locked_company|
        fresh = W2cCorrectionBatch.lock.find_by(id: batch.id, company_id: locked_company.id)
        raise NotFound, "W-2c batch not found" unless fresh

        fresh.company = locked_company
        unless lock_version == :not_required
          expected = parse_lock_version!(lock_version)
          raise ActiveRecord::StaleObjectError.new(fresh, "update") if fresh.lock_version != expected
        end
        yield fresh, locked_company
      end
    end

    # Proof still being scanned, or that failed its scan, cannot back verified
    # Previously Reported values or a batch marked ready to file.
    def ensure_proof_usable!(batch)
      [ batch.ssa_external_original_document, batch.drt_external_original_document ].compact.each do |document|
        document.ensure_usable_for!(:download, staff_read: false)
      end
    end

    def precheck_switch!(company)
      raise PracticeCopyBlocked, PRACTICE_COPY_MESSAGE if company.practice_copy?
      raise ModuleSwitch::Off, SWITCH_OFF_MESSAGE unless ModuleSwitch.on?(company, W2cCorrectionBatch::SWITCH_KEY)
    end

    # Runs inside the batch lock: lock the document, recheck it is usable,
    # stamp it retained, move the batch pointer, and audit the replacement.
    def link_locked_document!(batch, agency, document, source:)
      field = "#{agency}_external_original_document_id"
      previous_id = batch.public_send(field)
      document.with_lock do
        raise ValidationError, "This file is archived. Choose an active file." if document.archived?

        document.ensure_linkable!
        raise Conflict, "This file is already the #{agency.upcase} original proof" if previous_id == document.id

        document.retain_as_evidence!
      end
      batch.public_send("#{field}=", document.id)
      clear_baseline_verification(batch)
      batch.save!
      audit!(batch, W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION, {
        field: field,
        agency: agency,
        previous_document_id: previous_id,
        new_document_id: document.id,
        file_name: W2c::Fields.redact_ssn_text(document.file_name),
        source: source
      })
    end

    # Recheck under the lock chain, after the controller's revalidation locked
    # the actor row, so a revoked role cannot mark a batch ready.
    def require_ready_permission!(company)
      actor = @actor && User.find_by(id: @actor.id)
      return if actor && StaffRolePolicy.allowed?(actor, :manage_client_administration, company: company)

      raise Forbidden, MARK_READY_FORBIDDEN_MESSAGE
    end

    # Choosing the in-app original replaces external proof: clear the batch
    # pointer, keep the document retained and listed in proof history, and
    # return the evidence audit entries to record after save.
    def detach_external_proof_for_in_app_originals(batch)
      W2cCorrectionBatch::AGENCIES.filter_map do |agency|
        field = "#{agency}_external_original_document_id"
        previous_id = batch.public_send(field)
        next unless batch.public_send("#{agency}_original_filing_record_id").present? && previous_id.present?

        # Linking stamped the document retained; the flag can never be cleared.
        document = ClientDocument.lock.find_by(id: previous_id, company_id: batch.company_id)
        batch.public_send("#{field}=", nil)
        {
          field: field,
          agency: agency,
          previous_document_id: previous_id,
          new_document_id: nil,
          file_name: W2c::Fields.redact_ssn_text(document&.file_name),
          source: "switched_to_in_app"
        }
      end
    end

    def require_editable!(batch)
      return if batch.editable?

      raise ValidationError, "#{batch.status.humanize} batches are read-only. Void it and start a new batch to change corrections."
    end

    def require_external_original!(batch, agency)
      require_editable!(batch)
      raise ValidationError, "This batch does not target #{W2cCorrectionBatch::AGENCY_LABELS.fetch(agency)}" unless batch.targets?(agency)
      return unless batch.original_filing_record_for(agency)

      raise ValidationError, "#{W2cCorrectionBatch::AGENCY_LABELS.fetch(agency)} uses the in-app original. Remove that link before adding external proof."
    end

    def assign_editable_attributes!(batch, attrs)
      batch.reason_summary = attrs[:reason_summary].to_s.strip.presence if attrs.key?(:reason_summary)
      if attrs.key?(:ssa_submission_channel)
        channel = attrs[:ssa_submission_channel].to_s.strip.presence
        if channel && !channel.in?(W2cCorrectionBatch::SSA_SUBMISSION_CHANNELS)
          raise ValidationError, "Choose a valid SSA submission channel"
        end
        if channel != batch.ssa_submission_channel
          meta = (batch.ssa_original_complete_metadata || {}).deep_dup
          meta.delete("manual_ssa_review")
          batch.ssa_original_complete_metadata = meta
        end
        batch.ssa_submission_channel = channel
      end
      if attrs.key?(:original_return_count)
        meta = (batch.ssa_original_complete_metadata || {}).deep_dup
        raw_count = attrs[:original_return_count]
        if raw_count.nil? || raw_count.to_s.strip.empty?
          meta.delete("original_return_count")
        else
          parsed_count = Integer(raw_count.to_s.strip, exception: false)
          raise ValidationError, "Original return count must be a non-negative integer" unless parsed_count && parsed_count >= 0 && parsed_count < 100_000_000

          meta["original_return_count"] = parsed_count
        end
        meta.delete("manual_ssa_review")
        batch.ssa_original_complete_metadata = meta
      end
      W2cCorrectionBatch::AGENCIES.each do |agency|
        record_key = :"#{agency}_original_filing_record_id"
        if attrs.key?(record_key)
          raw = attrs[record_key]
          if raw.blank?
            batch.public_send("#{record_key}=", nil)
          else
            record = PayrollFilingRecord.find_by(id: parse_positive_id!(raw, "original filing"), company_id: batch.company_id)
            raise NotFound, "Original filing record not found" unless record

            batch.public_send("#{record_key}=", record.id)
          end
          batch.ssa_original_complete_verified = false if agency == "ssa" && batch.will_save_change_to_ssa_original_filing_record_id?
        end

        reference_key = :"#{agency}_external_original_reference"
        next unless attrs.key?(reference_key)

        batch.public_send("#{reference_key}=", normalize_external_reference(attrs[reference_key], agency))
        batch.ssa_original_complete_verified = false if agency == "ssa" && batch.will_save_change_to_ssa_external_original_reference?
      end
      unless batch.ssa_original_complete_verified?
        batch.ssa_original_complete_metadata = (batch.ssa_original_complete_metadata || {}).except(*W2cCorrectionBatch::SSA_COMPLETE_METADATA_KEYS)
      end
    end

    def sync_channel_state!(batch, explicit_channel:)
      eligibility = W2c::ChannelEligibility.evaluate(batch)
      unless batch.targets?("ssa")
        if explicit_channel && batch.ssa_submission_channel.present? && batch.ssa_submission_channel != W2c::ChannelEligibility::NOT_APPLICABLE_CHANNEL
          raise ValidationError, "Guam DRT-only batches are not submitted to SSA"
        end
        batch.ssa_submission_channel = W2c::ChannelEligibility::NOT_APPLICABLE_CHANNEL
        batch.manual_ssa_review_required = false
        return
      end

      if explicit_channel && batch.ssa_submission_channel.present?
        if batch.ssa_submission_channel == W2c::ChannelEligibility::NOT_APPLICABLE_CHANNEL
          raise ValidationError, "Switch target agencies to Guam DRT only instead of selecting not_applicable_guam_only on an SSA batch"
        end
        original_known = eligibility.original_medium.present? || !eligibility.efile_required_for_original.nil?
        if original_known && !eligibility.channel_allowed?(batch.ssa_submission_channel)
          raise ValidationError, eligibility.blocked_channels[batch.ssa_submission_channel] || "Selected SSA submission channel is not permitted for this batch"
        end
      elsif batch.ssa_submission_channel.blank? || batch.ssa_submission_channel == W2c::ChannelEligibility::NOT_APPLICABLE_CHANNEL
        if eligibility.recommended_channel.present? && (eligibility.channel_allowed?(eligibility.recommended_channel) || eligibility.recommended_channel == W2c::ChannelEligibility::NOT_APPLICABLE_CHANNEL)
          batch.ssa_submission_channel = eligibility.recommended_channel
        end
      end

      # Re-evaluate with updated ssa_submission_channel to keep manual_ssa_review_required in sync.
      updated = W2c::ChannelEligibility.evaluate(batch)
      batch.manual_ssa_review_required = updated.manual_ssa_review_required
    end

    def normalize_external_reference(raw, agency)
      return nil if raw.blank?

      hash = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      raise ValidationError, "External original reference must be an object" unless hash.is_a?(Hash)

      hash = hash.transform_keys(&:to_s)
      forbidden = hash.keys & PayrollFilingRecord::FORBIDDEN_EXTERNAL_ORIGINAL_REFERENCE_KEYS
      raise ValidationError, "Upload or link the proof file instead of entering a document ID" if forbidden.any?

      unknown = hash.keys - W2cCorrectionBatch::EXTERNAL_REFERENCE_KEYS
      raise ValidationError, "Unknown external original field: #{W2c::Fields.echo(unknown.first)}" if unknown.any?

      result = {
        "provider_label" => hash["provider_label"].to_s.strip.first(120).presence,
        "confirmation_number" => hash["confirmation_number"].to_s.strip.first(120).presence,
        "original_filed_on" => hash["original_filed_on"].to_s.strip.presence,
        "original_medium" => hash["original_medium"].to_s.strip.presence,
        "notes" => hash["notes"].to_s.strip.first(1000).presence
      }
      efile_required = ActiveModel::Type::Boolean.new.cast(hash["efile_required_for_original"])
      result["efile_required_for_original"] = efile_required if agency == "ssa" && !efile_required.nil?
      result.compact
    end

    # Stores the live cumulative baseline, recomputed under the batch lock.
    # The editor sends the fingerprint of the baseline it previewed; if
    # accepted history or a verified adjustment changed since, the save is a
    # 409 so staff reload instead of storing Correct values typed against an
    # older baseline.
    def apply_cumulative_baseline!(batch, item, agency, expected_fingerprint:)
      raise ValidationError, "Choose SSA or Guam DRT history for Previously Reported" unless batch.targets?(agency)

      result = W2c::CumulativeBaselineResolver.new(company_id: batch.company_id, tax_year: batch.tax_year, excluding_batch_id: batch.id)
        .resolve(agency: agency, employee_id: item.employee_id)
      raise ValidationError, "No accepted W-2c history exists for this employee and agency. Enter Previously Reported from the original filing." unless result

      expected = expected_fingerprint.to_s
      raise ValidationError, "Reload accepted W-2c history before saving Previously Reported from it." if expected.empty?
      unless ActiveSupport::SecurityUtils.secure_compare(expected, result.fingerprint)
        raise Conflict, "Accepted #{W2cCorrectionBatch::AGENCY_LABELS.fetch(agency)} history for this employee changed after this correction was opened. " \
          "Reload it to see the updated Previously Reported values, check Correct Information, and save again."
      end

      item.before_values = result.values
      item.before_ssn = result.ssn_digits
    end

    # Recheck frozen Previously Reported against every target agency's
    # verified cumulative baseline, and refuse combined batches whose SSA and
    # Guam DRT shared baselines diverge.
    #
    # At ready-to-file, divergence means a newer accepted single-agency change
    # landed after review: that is a 409 conflict with split guidance.
    def check_baselines!(batch, items, stage:)
      resolver = W2c::CumulativeBaselineResolver.new(company_id: batch.company_id, tax_year: batch.tax_year, excluding_batch_id: batch.id)
      if batch.combined?
        divergent = items.filter_map do |item|
          fields = resolver.divergent_shared_leaves(item: item)
          "#{item.employee.full_name} (#{fields.map { |f| W2c::Fields.label(f) }.join(', ')})" if fields.any?
        end
        if divergent.any?
          split = "Create separate SSA-only and Guam DRT-only batches instead of one combined batch."
          if stage == :ready
            raise CombinedBaselineDiverged, "Since this batch was reviewed, accepted history changed so SSA and Guam DRT Previously Reported values " \
              "now differ outside Guam Boxes 1-2 for #{divergent.to_sentence}. Void this batch. #{split}"
          end
          raise ValidationError, "SSA and Guam DRT Previously Reported values differ outside Guam Boxes 1-2 for #{divergent.to_sentence}. #{split}"
        end

        unverified = items.select { |item| resolver.shared_baseline_unverified?(item: item) }
        if unverified.any? && !batch.shared_baseline_attested?
          raise ValidationError, "No accepted W-2c history confirms that SSA and Guam DRT hold the same names, SSN, and Boxes 3-14 for " \
            "#{unverified.map { |item| item.employee.full_name }.to_sentence}. Check both filed originals and confirm them before continuing, " \
            "or use separate SSA-only and Guam DRT-only batches."
        end
      end

      stale = batch.target_agencies.flat_map do |agency|
        items.filter_map do |item|
          fields = resolver.mismatches(item: item, agency: agency)
          "#{W2cCorrectionBatch::AGENCY_LABELS.fetch(agency)}: #{item.employee.full_name} (#{fields.map { |f| W2c::Fields.label(f) }.join(', ')})" if fields.any?
        end
      end
      return if stale.empty?

      raise Conflict, "Previously Reported no longer matches the verified cumulative baseline after a newer accepted correction. " \
        "Update Previously Reported for #{stale.to_sentence}, then verify again."
    end

    def clear_baseline_verification(batch)
      batch.baseline_verified_at = nil
      batch.baseline_verified_by = nil
      batch.shared_baseline_attestation = {}
      if batch.ssa_original_complete_metadata.is_a?(Hash) && batch.ssa_original_complete_metadata.key?("manual_ssa_review")
        batch.ssa_original_complete_metadata = batch.ssa_original_complete_metadata.except("manual_ssa_review")
      end
    end

    def touch_batch!(batch)
      batch.changed? ? batch.save! : batch.touch
    end

    def parse_tax_year!(raw)
      year = raw.to_s
      raise ValidationError, "Choose a valid tax year" unless year.match?(/\A\d{4}\z/)

      year = year.to_i
      raise ValidationError, "Choose a valid tax year" unless year.between?(2000, PayrollBusinessClock.today.year)

      year
    end

    def parse_target_agencies!(raw)
      list = Array(raw).map(&:to_s).reject(&:empty?)
      ordered = W2cCorrectionBatch::AGENCIES.select { |agency| list.include?(agency) }
      unless list.uniq.size == list.size && ordered.size == list.size && W2cCorrectionBatch::TARGET_AGENCY_SETS.include?(ordered)
        raise ValidationError, "Choose SSA and Guam DRT, SSA only, or Guam DRT only"
      end

      ordered
    end

    def parse_agency!(raw)
      agency = raw.to_s
      raise ValidationError, "Choose SSA or Guam DRT" unless agency.in?(W2cCorrectionBatch::AGENCIES)

      agency
    end

    def parse_positive_id!(raw, label)
      text = raw.to_s
      raise ValidationError, "Choose a valid #{label}" unless text.match?(/\A[1-9]\d{0,18}\z/)

      text.to_i
    end

    def parse_lock_version!(raw)
      text = raw.to_s
      raise ValidationError, "lock_version is required to change a W-2c batch" if raw.nil? || text.empty?
      raise ValidationError, "lock_version must be a non-negative integer" unless text.match?(/\A(?:0|[1-9]\d*)\z/)

      text.to_i
    end

    def parse_past_date!(raw, label)
      date = Date.iso8601(raw.to_s)
      raise ValidationError, "#{label} cannot be in the future" if date > PayrollBusinessClock.today

      date
    rescue Date::Error
      raise ValidationError, "#{label} must be a valid date"
    end

    def truthy?(value)
      ActiveModel::Type::Boolean.new.cast(value) == true
    end

    def upload_file_key(company_id, original_filename)
      sanitized = File.basename(original_filename.to_s).gsub(/[^A-Za-z0-9.\-_]/, "_")
      StagingStoragePolicy.new_key("client_documents/company_#{company_id}/#{Time.current.strftime('%Y/%m')}/#{SecureRandom.uuid}_#{sanitized}")
    end

    def cleanup_upload!(storage, file_key)
      return if ClientDocument.where(file_key: file_key).exists?

      storage.delete(file_key)
    rescue StandardError => e
      Rails.logger.error("Unable to clean failed W-2c proof upload: #{e.class}")
    end

    def audit!(batch, action, metadata)
      AuditLog.record!(
        user: @actor,
        company_id: batch.company_id,
        organization_id: batch.company.organization_id,
        action: action,
        record_type: "w2c_correction_batches",
        record_id: batch.id,
        subject_name: batch.display_name,
        metadata: metadata,
        ip_address: @ip_address,
        user_agent: @user_agent,
        event_category: "activity"
      )
    end
  end
end
