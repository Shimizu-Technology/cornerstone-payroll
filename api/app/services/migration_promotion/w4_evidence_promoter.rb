# frozen_string_literal: true

require "digest"
require "set"

module MigrationPromotion
  # Promotes employee W-4 compliance evidence and linked elections from a
  # migration rehearsal to its live client without weakening append-only
  # triggers, same-worker composite FKs, or RLS policies.
  #
  # Table policy:
  # - w4_ceremony_versions: copy (or reuse identical version on live); refuse on version conflict.
  # - employee_tax_id_history (W-4 SSN rows, w9_tin_key IS NULL): copy with deduplication via
  #   EmployeeTaxIdHistory's transaction-local RLS helpers.
  # - employee_w4_assisted_sessions: copy terminal sessions preserving exact cryptographic digests;
  #   refuse if any open (pending_handoff/active) session exists or if a conflicting digest exists on live.
  # - employee_w4_signatures: copy with remapped ceremony/session/account-link IDs and newly uploaded
  #   private R2 PDF objects (verified by SHA-256); refuse if a self-service signature has no matching
  #   live EmployeeAccountLink or if stored PDF bytes fail verification.
  # - employee_withholding_letters: copy in topological order preserving corrects_letter_id chains
  #   and remapping comparison_grid["retained_election_id"] for current_w4_kept letters.
  # - employee_change_requests (kind = w4): copy in dependency order preserving created_at with remapped
  #   signature, supersedes_w4_request_id, requested_by_link_id, and original_values election IDs;
  #   refuse on dual-pending W-4 request conflict.
  # - employee_w4_elections: copy preserving source, receipt_method, received_on, exempt/NRA flags,
  #   and remapped employee_w4_signature_id, employee_change_request_id, employee_withholding_letter_id,
  #   and corrects_election_id; reuse identical same-year system_exempt_lapse or refuse on conflict.
  # - employee_signed_form_uploads (form_kind = w4): copy in topological replaces_upload_id order
  #   preserving created_at with remapped election/request links and newly uploaded private R2 objects
  #   (verified by byte_size + SHA-256).
  # - employee_w9_*, live applied W-9 profile divergences, and paper I-9 records/scans: explicitly
  #   scoped out and refused fail-closed so no contractor W-9 or paper I-9 evidence is silently
  #   dropped or overwritten.
  class W4EvidencePromoter
    UPLOAD_EXTENSIONS = {
      "application/pdf" => "pdf",
      "image/png" => "png",
      "image/jpeg" => "jpg",
      "image/webp" => "webp"
    }.freeze

    LAPSE_MATCH_ATTRIBUTES = %w[
      effective_on filing_status allowances additional_withholding w4_dependent_credit
      w4_step2_multiple_jobs w4_step4a_other_income w4_step4b_deductions w4_form_version
      w4_signed_on withholding_exempt exempt_tax_year nonresident_alien
      receipt_method received_on employee_w4_signature_id employee_change_request_id
      employee_withholding_letter_id corrects_election_id
    ].freeze

    LIVE_W9_BACKED_ATTRIBUTES = %w[
      first_name middle_name last_name name_suffix
      w9_on_file contractor_type business_name contractor_ein ssn_encrypted
    ].freeze

    def self.cleanup_uncommitted_uploads!(company_id:, keys:, storage: nil)
      pending_keys = Array(keys).compact_blank.uniq
      return if pending_keys.empty?

      resolved_storage = storage || R2StorageService.new
      pending_keys.each do |key|
        next if EmployeeW4Signature.where(company_id: company_id, pdf_storage_key: key).exists?
        next if EmployeeSignedFormUpload.where(company_id: company_id, storage_key: key).exists?

        begin
          resolved_storage.delete(key)
        rescue StandardError => error
          begin
            PortalUploadCleanup.find_or_create_by!(company_id: company_id, file_key: key)
          rescue StandardError => persistence_error
            Rails.logger.error("Promotion upload cleanup intent unavailable: #{persistence_error.class.name}")
          end
          Rails.logger.error("Promotion rolled back upload cleanup scheduled: #{error.class.name}")
        end
      end
    end

    def initialize(rehearsal:, target_company:, employee_map:, storage: nil)
      @rehearsal = rehearsal
      @target_company = target_company
      @employee_map = employee_map || {}
      @storage = storage
    end

    def blockers
      return [] unless target_company

      issues = []
      if EmployeeW4AssistedSession.open_sessions.where(company_id: rehearsal.id).exists?
        issues << "Finish or cancel open assisted W-4 signing sessions in the rehearsal before promoting"
      end
      if rehearsal_has_w9_evidence?
        issues << "Rehearsal contains Digital W-9 evidence, which is not promoted automatically. Record W-9 forms directly on the live client."
      end
      if rehearsal_has_i9_evidence?
        issues << "Rehearsal contains paper Form I-9 records or scans, which are not promoted automatically. Record I-9 information directly on the live client."
      end

      check_live_w9_profile_conflicts!(issues)
      check_ceremony_version_conflicts!(issues)
      check_assisted_session_conflicts!(issues)
      check_self_service_link_requirements!(issues)
      check_pending_w4_request_conflicts!(issues)
      check_exempt_lapse_conflicts!(issues)
      issues.uniq
    end

    def promote!(uploaded_keys:)
      current_blockers = blockers
      raise ArgumentError, current_blockers.join("; ") if current_blockers.any?

      ceremony_map = copy_ceremony_versions!
      tax_id_history_copied = 0
      assisted_session_map = {}
      signature_map = {}
      letter_map = {}
      request_map = {}
      election_map = {}
      upload_map = {}

      rehearsal.employees.order(:id).each do |source|
        target = employee_map.fetch(source.id)
        tax_id_history_copied += EmployeeTaxIdHistory.copy_w4_history_for_promotion!(
          source_employee: source,
          target_employee: target
        )
        employee_sessions = copy_assisted_sessions_for_employee!(source, target)
        assisted_session_map.merge!(employee_sessions)

        employee_signatures = copy_signatures_for_employee!(
          source,
          target,
          ceremony_map: ceremony_map,
          assisted_session_map: employee_sessions,
          uploaded_keys: uploaded_keys
        )
        signature_map.merge!(employee_signatures)

        employee_letters, employee_requests, employee_elections = copy_letters_requests_and_elections_for_employee!(
          source,
          target,
          signature_map: employee_signatures
        )
        letter_map.merge!(employee_letters)
        request_map.merge!(employee_requests)
        election_map.merge!(employee_elections)

        employee_uploads = copy_w4_uploads_for_employee!(
          source,
          target,
          election_map: employee_elections,
          request_map: employee_requests,
          uploaded_keys: uploaded_keys
        )
        upload_map.merge!(employee_uploads)
      end

      {
        w4_ceremony_versions: ceremony_map,
        w4_tax_id_history_count: tax_id_history_copied,
        w4_assisted_sessions: assisted_session_map,
        w4_signatures: signature_map,
        w4_withholding_letters: letter_map,
        w4_change_requests: request_map,
        w4_elections: election_map,
        w4_signed_form_uploads: upload_map
      }
    end

    private

    attr_reader :rehearsal, :target_company, :employee_map

    def storage
      @storage ||= R2StorageService.new
    end

    def rehearsal_has_w9_evidence?
      EmployeeW9Invite.where(company_id: rehearsal.id).exists? ||
        EmployeeW9Submission.where(company_id: rehearsal.id).exists? ||
        EmployeeW9ReviewRequest.where(company_id: rehearsal.id).exists? ||
        EmployeeSignedFormUpload.where(company_id: rehearsal.id, form_kind: "w9").exists?
    end

    def rehearsal_has_i9_evidence?
      EmployeeSignedFormUpload.where(company_id: rehearsal.id, form_kind: "i9").exists? ||
        EmployeeI9Record.where(company_id: rehearsal.id).where(
          "section1_completed_on IS NOT NULL OR section2_completed_on IS NOT NULL OR " \
          "supplement_b_completed_on IS NOT NULL OR reverified_on IS NOT NULL OR " \
          "first_work_day IS NOT NULL OR paper_location IS NOT NULL"
        ).exists?
    end

    def check_live_w9_profile_conflicts!(issues)
      mapped_target_ids = employee_map.values.map(&:id)
      return if mapped_target_ids.empty?

      applied_target_ids = EmployeeW9ReviewRequest.where(
        company_id: target_company.id,
        employee_id: mapped_target_ids,
        status: "applied"
      ).distinct.pluck(:employee_id).to_set
      return if applied_target_ids.empty?

      source_by_id = rehearsal.employees.where(id: employee_map.keys).index_by(&:id)
      employee_map.each do |source_id, target|
        next unless applied_target_ids.include?(target.id)

        source = source_by_id[source_id]
        next unless source
        next if same_w9_backed_attributes?(source, target)

        issues << "#{target.full_name} has an applied Digital W-9 on the live client whose tax profile differs from the rehearsal. Reconcile the rehearsal contractor profile before promoting."
      end
    end

    def same_w9_backed_attributes?(source, target)
      LIVE_W9_BACKED_ATTRIBUTES.all? do |attr|
        left = source.public_send(attr)
        right = target.public_send(attr)
        if %w[contractor_ein ssn_encrypted].include?(attr)
          left.to_s.gsub(/\D/, "") == right.to_s.gsub(/\D/, "")
        elsif %w[first_name middle_name last_name name_suffix business_name].include?(attr)
          left.to_s.strip == right.to_s.strip
        else
          left == right
        end
      end
    end

    def check_ceremony_version_conflicts!(issues)
      W4CeremonyVersion.where(company_id: rehearsal.id).order(:id).each do |source|
        existing = W4CeremonyVersion.find_by(company_id: target_company.id, version: source.version)
        next unless existing && !same_ceremony_version?(source, existing)

        issues << "Rehearsal W-4 ceremony version #{source.version.inspect} conflicts with an existing ceremony version on the live client"
      end
    end

    def check_assisted_session_conflicts!(issues)
      EmployeeW4AssistedSession.where(company_id: rehearsal.id, status: EmployeeW4AssistedSession::TERMINAL_STATUSES)
        .order(:id)
        .each do |source|
          if conflicting_assisted_session_exists?(source)
            issues << "Rehearsal assisted W-4 session conflicts with an existing session on the live client"
          end
        end
    end

    def check_self_service_link_requirements!(issues)
      EmployeeW4Signature.where(company_id: rehearsal.id, signing_mode: "self_service").includes(:employee).order(:id).each do |signature|
        target_employee = employee_map[signature.employee_id]
        next if target_employee && matching_account_link(target_employee, signature.user_id)

        issues << "#{signature.employee.full_name} has a self-service e-signed W-4 in the rehearsal without a matching live employee account link"
      end

      EmployeeChangeRequest.w4.where(company_id: rehearsal.id).where.not(requested_by_link_id: nil).includes(:employee).order(:id).each do |request|
        target_employee = employee_map[request.employee_id]
        next if target_employee && matching_account_link(target_employee, request.requested_by_id)

        issues << "#{request.employee.full_name} has a self-service W-4 change request in the rehearsal without a matching live employee account link"
      end
    end

    def check_pending_w4_request_conflicts!(issues)
      EmployeeChangeRequest.w4.pending.where(company_id: rehearsal.id).includes(:employee).order(:id).each do |request|
        target_employee = employee_map[request.employee_id]
        next unless target_employee
        next unless EmployeeChangeRequest.w4.pending.where(company_id: target_company.id, employee_id: target_employee.id).exists?

        issues << "#{target_employee.full_name} has a pending W-4 change request in both the rehearsal and the live client"
      end
    end

    def check_exempt_lapse_conflicts!(issues)
      EmployeeW4Election.where(company_id: rehearsal.id, source: "system_exempt_lapse").includes(:employee).order(:id).each do |lapse|
        target_employee = employee_map[lapse.employee_id]
        next unless target_employee

        existing = existing_target_lapse(target_employee, lapse.effective_on.year)
        next unless existing && !same_exempt_lapse?(lapse, existing)

        issues << "#{target_employee.full_name} already has a different #{lapse.effective_on.year} exempt-lapse W-4 election on the live client"
      end
    end

    def copy_ceremony_versions!
      W4CeremonyVersion.where(company_id: rehearsal.id).order(:id).each_with_object({}) do |source, map|
        existing = W4CeremonyVersion.find_by(company_id: target_company.id, version: source.version)
        if existing
          unless same_ceremony_version?(source, existing)
            raise ArgumentError, "Rehearsal W-4 ceremony version #{source.version.inspect} conflicts with an existing ceremony version on the live client"
          end

          map[source.id] = existing
          next
        end

        created = W4CeremonyVersion.create!(
          company: target_company,
          version: source.version,
          ceremony_kind: source.ceremony_kind,
          text: source.text,
          digest: source.digest,
          status: source.status,
          approved_at: source.approved_at,
          approval_reference: source.approval_reference,
          created_at: source.created_at
        )
        unless created.digest == source.digest
          raise ArgumentError, "Rehearsal W-4 ceremony version #{source.version.inspect} failed digest verification"
        end
        map[source.id] = created
      end
    end

    def copy_assisted_sessions_for_employee!(source_employee, target_employee)
      EmployeeW4AssistedSession.where(
        company_id: rehearsal.id,
        employee_id: source_employee.id,
        status: EmployeeW4AssistedSession::TERMINAL_STATUSES
      ).order(:id).each_with_object({}) do |source, map|
        if conflicting_assisted_session_exists?(source)
          raise ArgumentError, "Rehearsal assisted W-4 session conflicts with an existing session on the live client"
        end

        attrs = source.attributes.except("id", "created_at", "updated_at", "manager_clerk_session_id").merge(
          "company_id" => target_company.id,
          "employee_id" => target_employee.id,
          "manager_clerk_session_id" => nil,
          "created_at" => source.created_at
        )
        map[source.id] = EmployeeW4AssistedSession.create!(attrs)
      end
    end

    def copy_signatures_for_employee!(source_employee, target_employee, ceremony_map:, assisted_session_map:, uploaded_keys:)
      EmployeeW4Signature.where(company_id: rehearsal.id, employee_id: source_employee.id).order(:id).each_with_object({}) do |source, map|
        ceremony = ceremony_map.fetch(source.ceremony_version_id)
        new_pdf_key = copy_signature_pdf!(source, uploaded_keys: uploaded_keys)

        attrs = source.attributes.except("id", "created_at").merge(
          "company_id" => target_company.id,
          "employee_id" => target_employee.id,
          "ceremony_version_id" => ceremony.id,
          "pdf_storage_key" => new_pdf_key,
          "created_at" => source.created_at
        )
        if source.assisted_in_person?
          attrs["assisted_session_id"] = assisted_session_map.fetch(source.assisted_session_id).id
        else
          link = matching_account_link(target_employee, source.user_id)
          unless link
            raise ArgumentError, "#{target_employee.full_name} has a self-service e-signed W-4 in the rehearsal without a matching live employee account link"
          end

          attrs["employee_account_link_id"] = link.id
        end

        copy = EmployeeW4Signature.new(attrs)
        copy.allow_historical_ssn_match = true
        copy.save!
        unless copy.payload_sha256 == source.payload_sha256 && copy.ceremony_digest == source.ceremony_digest
          raise ArgumentError, "Promoted W-4 signature failed integrity verification"
        end
        map[source.id] = copy
      end
    end

    def copy_signature_pdf!(source_signature, uploaded_keys:)
      bytes = storage.download_with_limit(source_signature.pdf_storage_key, max_bytes: W4EvidenceCopy::MAX_PDF_BYTES)
      valid = bytes.present? && ActiveSupport::SecurityUtils.secure_compare(Digest::SHA256.hexdigest(bytes), source_signature.pdf_sha256)
      unless valid
        raise ArgumentError, "Signed W-4 PDF evidence could not be verified in storage"
      end

      new_key = StagingStoragePolicy.new_key("signed_w4/company_#{target_company.id}/#{SecureRandom.uuid}.pdf")
      upload_tracked_private!(new_key, bytes, content_type: "application/pdf", uploaded_keys: uploaded_keys)
      new_key
    rescue R2StorageService::DownloadError, R2StorageService::UploadError, R2StorageService::ConfigurationError => error
      raise ArgumentError, "Signed W-4 PDF evidence could not be copied: #{error.message}"
    end

    # Copies letters, W-4 change requests, and elections in dependency order while
    # preserving ascending letter id order (for W4WithholdingLetterTimeline tie-breaking)
    # and ascending election id order (for Employee#w4_election_on tie-breaking and
    # election_history_through_id baseline reconstruction).
    def copy_letters_requests_and_elections_for_employee!(source_employee, target_employee, signature_map:)
      source_letters = EmployeeWithholdingLetter.where(company_id: rehearsal.id, employee_id: source_employee.id).order(:id).to_a
      source_elections = source_employee.employee_w4_elections.order(:id).to_a
      source_requests = EmployeeChangeRequest.w4.where(company_id: rehearsal.id, employee_id: source_employee.id).order(:id).to_a
      letters_by_id = source_letters.index_by(&:id)
      elections_by_id = source_elections.index_by(&:id)
      requests_by_id = source_requests.index_by(&:id)
      letter_map = {}
      election_map = {}
      request_map = {}

      ensure_letter = nil
      ensure_request = nil
      ensure_election = nil

      ensure_elections_through = lambda do |max_election_id, visiting_elections, visiting_letters|
        source_elections.each do |candidate|
          break if candidate.id > max_election_id

          ensure_election.call(candidate, visiting_elections, visiting_letters)
        end
      end

      ensure_letter = lambda do |source_letter, visiting_letters, visiting_elections|
        return letter_map[source_letter.id] if letter_map.key?(source_letter.id)
        raise ArgumentError, "Circular withholding letter correction detected" if visiting_letters.include?(source_letter.id)

        visiting_letters.add(source_letter.id)
        corrected = source_letter.corrects_letter_id &&
          ensure_letter.call(letters_by_id.fetch(source_letter.corrects_letter_id), visiting_letters, visiting_elections)

        grid = source_letter.comparison_grid&.deep_dup
        if grid.is_a?(Hash) && grid["retained_election_id"].present?
          retained_id = Integer(grid["retained_election_id"], exception: false)
          retained_source = retained_id && elections_by_id[retained_id]
          unless retained_source
            raise ArgumentError, "Withholding letter #{source_letter.reference.inspect} references an unmapped retained W-4 election"
          end

          ensure_elections_through.call(retained_source.id, visiting_elections, visiting_letters)
          grid["retained_election_id"] = election_map.fetch(retained_source.id).id
        end

        attrs = source_letter.attributes.except("id", "created_at").merge(
          "company_id" => target_company.id,
          "employee_id" => target_employee.id,
          "corrects_letter_id" => corrected&.id,
          "comparison_grid" => grid,
          "created_at" => source_letter.created_at
        )
        letter_map[source_letter.id] = EmployeeWithholdingLetter.create!(attrs)
      end

      ensure_request = lambda do |source_request, visiting_requests|
        return request_map[source_request.id] if request_map.key?(source_request.id)
        raise ArgumentError, "Circular W-4 change request supersession detected" if visiting_requests.include?(source_request.id)

        visiting_requests.add(source_request.id)
        superseded = source_request.supersedes_w4_request_id &&
          ensure_request.call(requests_by_id.fetch(source_request.supersedes_w4_request_id), visiting_requests)
        signature = source_request.employee_w4_signature_id && signature_map.fetch(source_request.employee_w4_signature_id)
        link = if source_request.requested_by_link_id.present?
          if signature&.self_service?
            signature.employee_account_link
          else
            matching_account_link(target_employee, source_request.requested_by_id) ||
              raise(ArgumentError, "#{target_employee.full_name} has a self-service W-4 change request in the rehearsal without a matching live employee account link")
          end
        end

        attrs = source_request.attributes.except("id", "created_at", "updated_at").merge(
          "company_id" => target_company.id,
          "employee_id" => target_employee.id,
          "employee_w4_signature_id" => signature&.id,
          "requested_by_link_id" => link&.id,
          "supersedes_w4_request_id" => superseded&.id,
          "original_values" => remap_request_original_values(source_request.original_values, election_map, elections_by_id),
          "created_at" => source_request.created_at
        )
        request_map[source_request.id] = EmployeeChangeRequest.create!(attrs)
      end

      ensure_election = lambda do |source_election, visiting_elections, visiting_letters|
        return election_map[source_election.id] if election_map.key?(source_election.id)
        raise ArgumentError, "Circular W-4 election correction detected" if visiting_elections.include?(source_election.id)

        visiting_elections.add(source_election.id)
        if source_election.source == "system_exempt_lapse"
          existing = existing_target_lapse(target_employee, source_election.effective_on.year)
          if existing
            unless same_exempt_lapse?(source_election, existing)
              raise ArgumentError, "#{target_employee.full_name} already has a different #{source_election.effective_on.year} exempt-lapse W-4 election on the live client"
            end

            return election_map[source_election.id] = existing
          end
        end

        corrected = source_election.corrects_election_id &&
          ensure_election.call(elections_by_id.fetch(source_election.corrects_election_id), visiting_elections, visiting_letters)
        request = source_election.employee_change_request_id &&
          ensure_request.call(requests_by_id.fetch(source_election.employee_change_request_id), Set.new)
        signature = source_election.employee_w4_signature_id && signature_map.fetch(source_election.employee_w4_signature_id)
        letter = source_election.employee_withholding_letter_id &&
          ensure_letter.call(letters_by_id.fetch(source_election.employee_withholding_letter_id), visiting_letters, visiting_elections)

        attrs = source_election.promotion_copy_attributes.merge(
          "company_id" => target_company.id,
          "employee_id" => target_employee.id,
          "employee_w4_signature_id" => signature&.id,
          "employee_change_request_id" => request&.id,
          "employee_withholding_letter_id" => letter&.id,
          "corrects_election_id" => corrected&.id
        )
        election_map[source_election.id] = EmployeeW4Election.create!(attrs)
      end

      source_letters.each { |letter| ensure_letter.call(letter, Set.new, Set.new) }
      source_elections.each { |election| ensure_election.call(election, Set.new, Set.new) }
      source_requests.each { |request| ensure_request.call(request, Set.new) }

      [ letter_map, request_map, election_map ]
    end

    def copy_w4_uploads_for_employee!(source_employee, target_employee, election_map:, request_map:, uploaded_keys:)
      source_uploads = EmployeeSignedFormUpload.where(
        company_id: rehearsal.id,
        employee_id: source_employee.id,
        form_kind: "w4"
      ).order(:id).to_a
      uploads_by_id = source_uploads.index_by(&:id)
      upload_map = {}

      ensure_upload = lambda do |source, visiting|
        return upload_map[source.id] if upload_map.key?(source.id)
        raise ArgumentError, "Circular signed form upload replacement detected" if visiting.include?(source.id)

        visiting.add(source.id)
        replaces = source.replaces_upload_id && ensure_upload.call(uploads_by_id.fetch(source.replaces_upload_id), visiting)
        new_key = copy_signed_upload_file!(source, uploaded_keys: uploaded_keys)
        legacy_flag = source.linked_to_legacy_source.nil? ? source.linked_to_legacy_source? : source.linked_to_legacy_source

        attrs = source.attributes.except("id", "created_at", "updated_at").merge(
          "company_id" => target_company.id,
          "employee_id" => target_employee.id,
          "employee_w4_election_id" => source.employee_w4_election_id && election_map.fetch(source.employee_w4_election_id).id,
          "employee_change_request_id" => source.employee_change_request_id && request_map.fetch(source.employee_change_request_id).id,
          "replaces_upload_id" => replaces&.id,
          "linked_to_legacy_source" => legacy_flag,
          "storage_key" => new_key,
          "created_at" => source.created_at
        )
        upload_map[source.id] = EmployeeSignedFormUpload.create!(attrs)
      end

      source_uploads.each { |upload| ensure_upload.call(upload, Set.new) }
      upload_map
    end

    def copy_signed_upload_file!(source_upload, uploaded_keys:)
      bytes = storage.download_with_limit(source_upload.storage_key, max_bytes: EmployeeSignedFormUpload::MAX_FILE_SIZE)
      valid = bytes.present? && bytes.bytesize == source_upload.byte_size &&
        ActiveSupport::SecurityUtils.secure_compare(Digest::SHA256.hexdigest(bytes), source_upload.sha256)
      unless valid
        raise ArgumentError, "Signed W-4 upload #{source_upload.original_filename.inspect} could not be verified in storage"
      end

      extension = UPLOAD_EXTENSIONS.fetch(source_upload.content_type, "bin")
      date_segment = Time.current.utc.strftime("%Y/%m")
      new_key = StagingStoragePolicy.new_key(
        "signed_forms/company_#{target_company.id}/#{source_upload.form_kind}/#{date_segment}/#{SecureRandom.uuid}.#{extension}"
      )
      upload_tracked_private!(new_key, bytes, content_type: source_upload.content_type, uploaded_keys: uploaded_keys)
      new_key
    rescue R2StorageService::DownloadError, R2StorageService::UploadError, R2StorageService::ConfigurationError => error
      raise ArgumentError, "Signed W-4 upload could not be copied: #{error.message}"
    end

    # Check for a pre-existing key before attempting PUT (so a pre-existing
    # object is never scheduled for deletion), then track the key BEFORE sending
    # the PUT so rollback cleanup reconciles both ambiguous timeouts and AWS SDK
    # retry 412 (ObjectAlreadyExistsError) responses after R2 accepted the first
    # attempt. cleanup_uncommitted_uploads! still checks committed DB rows.
    def upload_tracked_private!(key, bytes, content_type:, uploaded_keys:)
      if storage.exists?(key)
        raise R2StorageService::ObjectAlreadyExistsError, "Storage object already exists"
      end

      uploaded_keys << key
      storage.upload_immutable_private(key, bytes, content_type: content_type)
    end

    def remap_request_original_values(original_values, election_map, source_elections_by_id)
      return {} unless original_values.is_a?(Hash)

      remapped = original_values.deep_dup
      if remapped.key?("election_id") && remapped["election_id"].present?
        source_id = Integer(remapped["election_id"], exception: false)
        remapped["election_id"] = source_id ? election_map[source_id]&.id : nil
      end
      if remapped.key?("election_history_ids")
        source_ids = Array(remapped["election_history_ids"]).filter_map { |id| Integer(id, exception: false) }
        remapped["election_history_ids"] = source_ids.filter_map { |src_id| election_map[src_id]&.id }.uniq
        if remapped.key?("election_history_through_id")
          remapped["election_history_through_id"] = remapped["election_history_ids"].max
        end
      elsif remapped.key?("election_history_through_id")
        if remapped["election_history_through_id"].present?
          source_id = Integer(remapped["election_history_through_id"], exception: false)
          if source_id
            ordered_sources = election_map.keys
              .select { |src_id| src_id <= source_id }
              .filter_map { |src_id| source_elections_by_id[src_id] }
              .sort_by { |election| [ election.effective_on, election.created_at, election.id ] }
              .reverse
            mapped_ids = ordered_sources.map { |election| election_map.fetch(election.id).id }.uniq
            remapped["election_history_through_id"] = mapped_ids.max
            remapped["election_history_ids"] = mapped_ids
          end
        else
          remapped["election_history_ids"] = []
        end
      end
      remapped
    end

    def matching_account_link(target_employee, user_id)
      return nil if target_employee.blank? || user_id.blank?

      EmployeeAccountLink.where(company_id: target_company.id, employee_id: target_employee.id, user_id: user_id)
        .order(Arel.sql("CASE status WHEN 'active' THEN 0 WHEN 'former' THEN 1 WHEN 'invited' THEN 2 ELSE 3 END, id DESC"))
        .first
    end

    def existing_target_lapse(target_employee, year)
      EmployeeW4Election.where(company_id: target_company.id, employee_id: target_employee.id, source: "system_exempt_lapse")
        .where("EXTRACT(YEAR FROM effective_on) = ?", year)
        .first
    end

    def same_exempt_lapse?(left, right)
      LAPSE_MATCH_ATTRIBUTES.all? { |attr| left.public_send(attr) == right.public_send(attr) }
    end

    def same_ceremony_version?(left, right)
      left.ceremony_kind == right.ceremony_kind &&
        left.digest == right.digest &&
        left.text == right.text &&
        left.status == right.status &&
        left.approval_reference == right.approval_reference &&
        same_timestamp?(left.approved_at, right.approved_at)
    end

    def conflicting_assisted_session_exists?(source)
      scope = EmployeeW4AssistedSession.where(company_id: target_company.id)
      return true if scope.where(launch_grant_digest: source.launch_grant_digest).exists?
      return true if source.session_token_digest.present? && scope.where(session_token_digest: source.session_token_digest).exists?

      false
    end

    def same_timestamp?(left, right)
      return true if left.nil? && right.nil?
      return false if left.nil? || right.nil?

      left.change(nsec: (left.nsec / 1000) * 1000) == right.change(nsec: (right.nsec / 1000) * 1000)
    end
  end
end
