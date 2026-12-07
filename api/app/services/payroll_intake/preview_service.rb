# frozen_string_literal: true

require "digest"
require "securerandom"
require "tempfile"

module PayrollIntake
  class PreviewService
    class ReplacementRequiredError < ArgumentError
      attr_reader :current_session

      def initialize(message, current_session:)
        @current_session = current_session
        super(message)
      end
    end

    SOURCE_ADAPTERS = {
      "spike_email" => PayrollIntake::Adapters::SpikeEmail,
      "mosa_revel" => PayrollIntake::Adapters::MosaRevel,
      "cornerstone_workbook" => PayrollIntake::Adapters::CornerstoneWorkbook
    }.freeze

    def self.source_reports_overtime?(source_type, company: nil, pay_period: nil)
      if company
        return PayrollIntake::EffectiveSettings.for(
          company: company,
          pay_period: pay_period,
          source_type: source_type
        ).source_reports_overtime?
      end

      descriptor = PayrollIntake::Registry.find(source_type)
      return descriptor.reports_overtime? if descriptor

      adapter = SOURCE_ADAPTERS[source_type.to_s]
      adapter.respond_to?(:reports_overtime?) && adapter.reports_overtime?
    end
    MAX_FILE_BYTES = PayrollIntake::AiExtractor::MAX_FILE_BYTES

    def initialize(pay_period:, source_type:, pasted_text: nil, files: [], actor: nil, storage: nil,
                   supersedes_package_id: nil, supersession_reason: nil, portal_documents: [], portal_submission: nil,
                   allow_disabled_retained_source: false, carry_forward: false, remove_roles: [], scanned_documents: {})
      @pay_period = pay_period
      @company = pay_period.company
      @source_type = source_type.to_s
      @pasted_text = pasted_text.to_s
      @files = Array(files).compact
      @portal_documents = portal_documents
      @portal_submission = portal_submission
      @scanned_documents = scanned_documents || {}
      @allow_disabled_retained_source = allow_disabled_retained_source
      @actor = actor
      @storage = storage
      @supersedes_package_id = supersedes_package_id.to_s.strip.presence
      @supersession_reason = supersession_reason.to_s.strip.presence
      @carry_forward = carry_forward
      @remove_roles = Array(remove_roles).map(&:to_s)
      @carry_warnings = []
      @carried_tempfiles = []
      @file_snapshots = []
      @stored_references = []
      @retention_committed = false
    end

    def call
      raise ArgumentError, "Cannot import into a committed pay period" unless pay_period.can_edit?
      raise ArgumentError, "Unsupported payroll intake source" unless adapter_class
      unless deterministic_adapter? || (adapter_class.respond_to?(:ai_extraction_instructions) && adapter_class.respond_to?(:ai_extraction_schema))
        raise ArgumentError, "Payroll intake adapter is missing extraction configuration"
      end
      unless company.payroll_intake_source_enabled?(source_type) || (@allow_disabled_retained_source && @portal_submission.present?)
        raise ArgumentError, "Payroll intake source is not enabled for this company"
      end
      raise ArgumentError, "Paste text or upload at least one source file" if pasted_text.blank? && files.empty? && !@carry_forward

      validate_adapter_settings!
      capture_workweek_evidence!

      ensure_uploaded_files_allowed!
      snapshot_files!
      carry_forward_sources! if @carry_forward
      raise ArgumentError, "Upload at least one source file" if pasted_text.blank? && file_snapshots.empty?
      prepare_portal_revision!
      duplicate = existing_duplicate_session
      if @portal_submission && duplicate&.superseded? && (current = latest_current_package)
        follow_current_package!(current, earlier: duplicate)
        duplicate = existing_duplicate_session
      end
      return duplicate_session_result(duplicate) if duplicate

      replacement_predecessor!

      extraction = extract_rows
      normalized = normalize_extraction(extraction)
      document_attributes = build_document_attributes

      session = nil
      concurrent_duplicate = nil
      ActiveRecord::Base.transaction do
        pay_period.lock!
        workweek_evidence_validator.validate_snapshot!(workweek_evidence)
        concurrent_duplicate = existing_duplicate_session
        unless concurrent_duplicate
          predecessor = replacement_predecessor!
          predecessor&.mark_superseded!(actor: actor)
          session = PayrollIntakeSession.create!(
            company: company,
            pay_period: pay_period,
            source_type: source_type,
            source_label: source_label,
            import_hash: import_hash,
            parser_version: parser_version,
            package_id: SecureRandom.uuid,
            package_revision: next_package_revision,
            package_schema_version: PayrollIntakeSession::PACKAGE_SCHEMA_VERSION,
            supersedes: predecessor,
            supersession_reason: supersession_reason,
            evidence_snapshot: normalized.fetch(:evidence)
              .merge("workweek" => workweek_evidence, "intake_settings" => effective_settings.to_evidence)
              .merge(import_hash == source_files_hash ? {} : { "source_import_hash" => source_files_hash })
              .merge(@revision_evidence || {})
              .merge(@source_changes ? { "source_changes" => @source_changes } : {}),
            status: "draft",
            created_by: actor
          )

          persist_documents!(session, document_attributes)

          normalized[:rows].each do |row_attrs|
            session.rows.create!(row_attrs)
          end

          session.mark_previewed!(warnings: normalized[:warnings], totals: normalized[:totals])
          invalidate_prior_calculation!(session, predecessor)
        end
      end

      if concurrent_duplicate
        cleanup_uploaded_sources!
        return duplicate_session_result(concurrent_duplicate)
      end

      @retention_committed = true

      { session: session.reload, duplicate: false }
    rescue ActiveRecord::RecordNotUnique
      cleanup_uploaded_sources!
      duplicate = existing_duplicate_session
      return duplicate_session_result(duplicate) if duplicate

      raise
    rescue StandardError => e
      cleanup_uploaded_sources! unless @retention_committed
      session&.mark_failed!(e.message) if session&.id && PayrollIntakeSession.exists?(session.id)
      raise
    ensure
      @carried_tempfiles.each(&:close!)
    end

    private

    attr_reader :pay_period, :company, :source_type, :pasted_text, :files, :actor, :storage, :file_snapshots,
                :supersedes_package_id, :supersession_reason

    def descriptor
      @descriptor ||= PayrollIntake::Registry.find(source_type)
    end

    def adapter_class
      descriptor&.adapter_class || SOURCE_ADAPTERS[source_type]
    end

    def parser_version
      return adapter_class::PARSER_VERSION if adapter_class&.const_defined?(:PARSER_VERSION, false)

      descriptor&.parser_version
    end

    def source_label
      return adapter_class::SOURCE_LABEL if adapter_class&.const_defined?(:SOURCE_LABEL, false)

      descriptor&.source_label
    end

    def ensure_uploaded_files_allowed!
      files.each_with_index do |file, index|
        if (portal_document = @portal_documents[index])
          portal_document.client_document.ensure_usable_for!(:intake)
        elsif (scanned_document = @scanned_documents[index])
          ClientDocumentScanner.ensure_allowed!(scanned_document, purpose: :intake)
        else
          filename = file.respond_to?(:original_filename) ? file.original_filename : nil
          candidate = PayrollIntakeDocument.new(
            filename: sanitize_filename(filename.to_s.presence || "upload"),
            scan_status: ClientDocumentScanner.adapter.initial_status
          )
          ClientDocumentScanner.ensure_allowed!(candidate, purpose: :intake)
        end
      end
    end

    def snapshot_files!
      @file_snapshots = files.map do |file|
        io = file.tempfile || file
        io.rewind if io.respond_to?(:rewind)
        data = io.read(MAX_FILE_BYTES + 1) || ""
        raise ArgumentError, "Attachment exceeds #{MAX_FILE_BYTES} bytes" if data.bytesize > MAX_FILE_BYTES

        io.rewind if io.respond_to?(:rewind)
        {
          file: file,
          data: data,
          filename: sanitize_filename(file.original_filename.to_s.presence || "upload"),
          content_type: file.content_type.to_s.presence || "application/octet-stream",
          sha256: Digest::SHA256.hexdigest(data)
        }
      end
    end

    # Identifies the source files alone. Client revisions compare against it,
    # so it keeps the formula that earlier packages were stored with.
    def source_files_hash
      @source_files_hash ||= begin
        digest = Digest::SHA256.new
        digest << source_type
        digest << "\n"
        digest << parser_version.to_s
        digest << "\n"
        digest << JSON.generate(workweek_evidence)
        digest << "\n"
        digest << pasted_text.strip
        file_snapshots.each do |snapshot|
          digest << "\n--file--\n"
          digest << snapshot[:filename]
          digest << snapshot[:content_type]
          digest << snapshot[:sha256]
        end
        digest.hexdigest
      end
    end

    # MoSa matches only active workers and reconciles each worker's Employee
    # Loans. The same files need a new reviewed package after a worker returns
    # or a loan is set up, resumed or paid, rather than the old preview.
    def import_hash
      @import_hash ||= if descriptor&.idempotency == "files_period_roster_loans_and_workweek" || source_type == "mosa_revel"
        Digest::SHA256.hexdigest("#{roster_import_hash}\n--employee-loans--\n#{loan_setup_signature}")
      else
        source_files_hash
      end
    end

    # The latest status event keeps a roster that returns to an earlier state
    # from reusing a superseded review. Packages stored before loans joined the
    # key carry this hash.
    def roster_import_hash
      @roster_import_hash ||= begin
        roster = JSON.generate(company.employees.active.order(:id).pluck(:id))
        latest_status_event_id = EmployeeStatusEvent.where(company_id: company.id).maximum(:id)
        Digest::SHA256.hexdigest("#{source_files_hash}\n--active-roster--\n#{roster}\n#{latest_status_event_id}")
      end
    end

    def loan_setup_signature
      rows = relevant_loans.order(:id)
        .pluck(:id, :employee_id, :status, :current_balance, :payment_amount, :first_deduction_date, :balance_as_of, :paid_off_date)
      JSON.generate(rows.map { |row| row.map { |value| value.is_a?(BigDecimal) ? value.to_s("F") : value.to_s } })
    end

    def loans_changed_since?(session)
      relevant_loans.where("updated_at > ?", session.created_at).exists?
    end

    # Loans reach a review only through workbook rows and owners' setup rows,
    # so another worker's loan activity does not make the same files a new review.
    def relevant_loans
      ids = loan_employee_ids
      ids ? EmployeeLoan.where(company_id: company.id, employee_id: ids) : EmployeeLoan.where(company_id: company.id)
    end

    # Active owners plus the workers the workbook names; nil (every loan) when
    # the workbook can't be read here, which the extraction then reports.
    def loan_employee_ids
      return @loan_employee_ids if defined?(@loan_employee_ids)

      @loan_employee_ids = begin
        employees = company.employees.active.preload(:employee_compensation_changes).to_a
        ids = employees.filter_map { |employee| employee.id if employee.payroll_compensation_on(pay_period.end_date).variable_salary? }
        workbook = file_snapshots.find { |snapshot| snapshot_role(snapshot) == "supplemental_workbook" }
        if workbook
          matcher = PayrollImport::NameMatcher.new(employees)
          PayrollImport::LoanTipExcelParser.parse_file(workbook[:file]).each do |row|
            id = row[:employee_id].presence&.to_i || matcher.match_excel_name(row[:last_name], row[:first_name])&.dig(:employee_id)
            ids << id if id
          end
        end
        ids.uniq.sort
      rescue StandardError
        nil
      end
    end

    # File identity remains the default idempotency key. Only a selected newer
    # client revision may replace an applied package with the same source bytes.
    # The new key, predecessor and reason retain the correction as separate evidence.
    def prepare_portal_revision!
      submission = @portal_submission
      return unless submission

      period = submission.period
      # Lock the row without reloading it: a pay-run selection may carry an
      # unsaved period claim that is persisted only on a successful apply.
      PayrollSubmissionPeriod.lock.find(period.id)
      unless submission.company_id == company.id && period.pay_period_id == pay_period.id &&
          period.start_date == pay_period.start_date && period.end_date == pay_period.end_date
        raise ArgumentError, "Portal source and import must belong to the same company and period"
      end
      if submission.submission_imports.where.not(applied_at: nil).exists?
        raise ArgumentError, "This client revision was already applied. Send a newer revision to correct its changes."
      end

      source_hash = source_files_hash
      revision_hash = Digest::SHA256.hexdigest("#{import_hash}\nclient-revision:#{submission.id}")
      if PayrollIntakeSession.exists?(pay_period: pay_period, source_type: source_type, import_hash: revision_hash)
        @import_hash = revision_hash
        return
      end
      # A revision package keyed before loans joined the key, while loans are unchanged.
      legacy_hash = Digest::SHA256.hexdigest("#{roster_import_hash}\nclient-revision:#{submission.id}")
      legacy = PayrollIntakeSession.find_by(pay_period: pay_period, source_type: source_type, import_hash: legacy_hash)
      if legacy && !legacy.superseded? && !loans_changed_since?(legacy)
        @import_hash = legacy_hash
        return
      end
      current = PayrollIntakeSession.current.find_by(pay_period: pay_period, source_type: source_type)
      same_files = ->(session) { (session.evidence_snapshot["source_import_hash"] || session.import_hash) == source_hash }
      # An earlier changes-only correction may still be an unapplied draft. Walk
      # back through same-file corrections to the package that was applied.
      applied = current
      applied = applied.supersedes while applied && !applied.applied_at && same_files.call(applied) && applied.supersedes
      return unless current && applied&.applied_at && same_files.call(current) && same_files.call(applied)

      prior = PayrollSubmissionImport.joins(:payroll_import)
        .where(payroll_imports: { payroll_intake_session_id: applied.id }).where.not(applied_at: nil)
        .order(id: :desc).first&.payroll_submission
      unless prior && prior.payroll_submission_period_id == period.id && prior.revision < submission.revision &&
          period.current_submission.id == submission.id
        raise ArgumentError, "Identical applied files require a newer current client revision linked to the earlier import."
      end
      if prior.change_rows == submission.change_rows && prior.no_changes == submission.no_changes
        raise ArgumentError, "This client revision repeats the already-applied files and changes. No payroll changes were imported. Send a revision with corrected changes."
      end
      if supersedes_package_id && !supersedes_package_id.in?([ current.id.to_s, current.package_id ])
        raise ReplacementRequiredError.new("The selected source is no longer current. Refresh the review.", current_session: current)
      end

      @import_hash = revision_hash
      @supersedes_package_id = current.package_id
      @supersession_reason = "client revision #{submission.revision}: changes only"
      @revision_evidence = { "source_import_hash" => source_hash, "payroll_submission_id" => submission.id }
    end

    def existing_duplicate_session
      PayrollIntakeSession.find_by(pay_period: pay_period, source_type: source_type, import_hash: import_hash) ||
        legacy_duplicate_session
    end

    # MoSa packages stored before the roster joined the key carry the file-only
    # hash. A plain retry still reuses one until a worker's status changes or
    # a new active worker is added.
    def legacy_duplicate_session
      return if import_hash == source_files_hash || @revision_evidence || @follows_current

      # Keyed with the roster before loans joined the key.
      # A superseded one can't be reopened; the same files become a new version.
      session = PayrollIntakeSession.find_by(pay_period: pay_period, source_type: source_type, import_hash: roster_import_hash)
      return session if session && !session.superseded? && !loans_changed_since?(session)

      session = PayrollIntakeSession.find_by(pay_period: pay_period, source_type: source_type, import_hash: source_files_hash)
      return unless session
      return if EmployeeStatusEvent.where(company_id: company.id).where("created_at > ?", session.created_at).exists?
      return if company.employees.active.where("created_at > ?", session.created_at).exists?
      return if loans_changed_since?(session)

      session
    end

    def duplicate_session_result(session)
      duplicate_warning = {
        code: "duplicate_source",
        message: session.superseded? ?
          "This exact payroll source is retained as superseded revision #{session.package_revision}. Use the current corrected source." :
          "This exact payroll source has already been previewed for this pay period.",
        severity: session.applied_at.present? || session.superseded? ? "error" : "warning"
      }
      current_warnings = Array(session.warnings)
      session.update!(warnings: [ duplicate_warning, *current_warnings ].uniq { |warning| warning["code"] || warning[:code] })
      { session: session.reload, duplicate: true }
    end

    def latest_current_package
      PayrollIntakeSession.current
                          .where(pay_period: pay_period, source_type: source_type)
                          .order(package_revision: :desc, id: :desc)
                          .first
    end

    # A source's files can arrive separately. The new package keeps every file
    # of the current package that was not uploaded again, re-verified against
    # its retained fingerprint and stored as this package's own copy. Adding a
    # missing file, or matching the same files again after the roster changed,
    # completes an unapplied package without a typed reason. A file whose bytes
    # differ from one already received is a correction and still needs one.
    def carry_forward_sources!
      current = latest_current_package
      return unless current

      known_roles = PayrollIntake::SourceCompleteness.roles_for(source_type).keys
      uploaded_roles = file_snapshots.map { |snapshot| snapshot_role(snapshot) }
      existing = current.documents.in_package_order.select do |document|
        document.source_role.in?(known_roles) && document.verification_status != "legacy_unverified"
      end
      carried = existing.reject { |document| document.source_role.in?(uploaded_roles + @remove_roles) }
      removed = existing.map(&:source_role) & @remove_roles
      # A file saved before files were fingerprinted cannot be re-verified, so
      # it is not carried. Say so, rather than quietly dropping it.
      unverified = current.documents.in_package_order.select do |document|
        document.source_role.in?(known_roles) && document.verification_status == "legacy_unverified" &&
          !document.source_role.in?(uploaded_roles + @remove_roles)
      end
      completeness = PayrollIntake::SourceCompleteness.new(session: current, company: company)
      unverified_labels = completeness.labels_for(unverified.map(&:source_role).uniq)
      if unverified_labels.any?
        @carry_warnings << {
          code: "unverified_source_not_kept",
          message: "The #{unverified_labels.to_sentence} in import version #{current.package_revision} was saved before files were " \
                   "verified, so it was not kept in this version. Upload it again.",
          severity: "warning"
        }
      end
      verifier = PayrollIntake::SourcePackageVerifier.new(session: current, storage: storage_service)
      carried_snapshots = carried.map { |document| carried_snapshot(document, verifier.verified_bytes!(document)) }
      replaced = file_snapshots.filter_map do |snapshot|
        document = existing.find { |candidate| candidate.source_role == snapshot_role(snapshot) }
        document.source_role if document && document.sha256 != snapshot[:sha256]
      end
      added = uploaded_roles - existing.map(&:source_role)

      # Package order stays the same however the files arrived, so a package
      # completed in two steps has the same identity as one uploaded at once.
      @file_snapshots = (file_snapshots + carried_snapshots).each_with_index
        .sort_by { |snapshot, index| [ known_roles.index(snapshot_role(snapshot)) || known_roles.length, index ] }
        .map(&:first)
      @files = file_snapshots.map { |snapshot| snapshot[:file] }
      @source_changes = {
        "added" => added, "replaced" => replaced, "removed" => removed,
        "not_kept_unverified" => unverified.map { |document| { "role" => document.source_role, "document_id" => document.id } },
        "carried" => carried.map { |document| { "role" => document.source_role, "document_id" => document.id, "sha256" => document.sha256 } }
      }

      return unless current.applyable? && replaced.empty?
      return if supersedes_package_id.present? && !supersedes_package_id.in?([ current.id.to_s, current.package_id ])

      @supersedes_package_id = current.package_id
      @supersession_reason ||= [
        added.any? ? "Added: #{completeness.labels_for(added).to_sentence}" : "Matched the same files again after the employee list changed",
        unverified_labels.any? ? "Not kept (saved before files were verified): #{unverified_labels.to_sentence}" : nil
      ].compact.join(". ")
      follow_current_package!(current) unless @portal_submission
    end

    # A correction can return to files from a superseded version. Give those
    # files an identity tied to the package they now replace, so both reviews
    # retain their own evidence.
    def follow_current_package!(current, earlier: nil)
      earlier ||= PayrollIntakeSession.find_by(pay_period: pay_period, source_type: source_type, import_hash: import_hash)
      return unless earlier&.superseded?

      # The current version may already be these same files following its
      # predecessor. Reuse it, so a retry doesn't create version after version.
      if current.supersedes && current.import_hash == Digest::SHA256.hexdigest("#{import_hash}\nafter-package:#{current.supersedes.package_id}")
        @import_hash = current.import_hash
        return
      end

      @follows_current = true
      @import_hash = Digest::SHA256.hexdigest("#{import_hash}\nafter-package:#{current.package_id}")
    end

    def carried_snapshot(document, data)
      tempfile = Tempfile.new([ "payroll-intake-source", File.extname(document.filename.to_s) ])
      @carried_tempfiles << tempfile
      tempfile.binmode
      tempfile.write(data)
      tempfile.rewind
      {
        file: ActionDispatch::Http::UploadedFile.new(tempfile: tempfile, filename: document.filename, type: document.content_type),
        data: data,
        filename: document.filename,
        content_type: document.content_type,
        sha256: Digest::SHA256.hexdigest(data),
        carried_from_document_id: document.id,
        portal_document: document.payroll_submission_document
      }
    end

    def snapshot_role(snapshot)
      source_role_for(filename: snapshot[:filename], content_type: snapshot[:content_type], position: 0, pasted: false)
    end

    def replacement_predecessor!
      current = latest_current_package
      if current.blank?
        if supersedes_package_id.present?
          raise ArgumentError, "The source package selected for replacement is no longer current. Refresh and review the latest package."
        end
        return nil
      end

      unless supersedes_package_id.present?
        raise ReplacementRequiredError.new(
          "A current source package already exists. Confirm that this corrected source replaces revision #{current.package_revision} and enter the reason for the change.",
          current_session: current
        )
      end
      unless supersedes_package_id.in?([ current.id.to_s, current.package_id ])
        raise ReplacementRequiredError.new(
          "Revision #{current.package_revision} is now the current source. Refresh and confirm that your corrected source replaces it.",
          current_session: current
        )
      end
      if supersession_reason.blank?
        raise ReplacementRequiredError.new(
          "Enter why this corrected source replaces revision #{current.package_revision}.",
          current_session: current
        )
      end

      current
    end

    def invalidate_prior_calculation!(session, predecessor)
      return if pay_period.draft? && !pay_period.intake_stale? && predecessor&.applied_at.blank?

      reason = if predecessor.present?
        "Source revision #{session.package_revision} replaced revision #{predecessor.package_revision}: #{supersession_reason}"
      else
        "Source revision #{session.package_revision} was received after payroll calculation began."
      end

      pay_period.mark_intake_stale!(
        session: session,
        reason: reason
      )
    end

    def normalize_extraction(extraction)
      adapter = adapter_class.new(pay_period: pay_period, company: company)
      normalize_kwargs = {
        extracted_rows: extraction[:rows],
        detected_period: extraction[:detected_period]
      }
      if adapter.method(:normalize).parameters.any? { |type, name| name == :trusted_source || type == :keyrest }
        normalize_kwargs[:trusted_source] = extraction.fetch(:trusted_source, true)
      end
      normalized = adapter.normalize(**normalize_kwargs)
      warnings = Array(extraction[:warnings]) + Array(normalized[:warnings]) + @carry_warnings
      if workweek_evidence["aligned_with_pay_period"] == false
        warnings << {
          code: "pay_period_workweek_offset",
          message: "This pay period starts on a different day than the client's saved overtime workweek. " \
                   "Overtime is used exactly as the source reports it. Update the workweek in Cornerstone if it is wrong.",
          severity: "warning"
        }
      end

      if normalized[:rows].empty?
        warnings << { code: "no_rows_detected", message: "No payroll rows were detected. Paste a clearer table or upload a clearer screenshot.", severity: "warning" }
      end

      normalized.merge(warnings: warnings)
    end

    def effective_settings
      @effective_settings ||= PayrollIntake::EffectiveSettings.for(
        company: company,
        pay_period: pay_period,
        source_type: source_type
      )
    end

    def validate_adapter_settings!
      return unless adapter_class&.method_defined?(:validate_overtime_setting!)

      adapter_class.new(pay_period: pay_period, company: company).validate_overtime_setting!
    end

    def capture_workweek_evidence!
      @workweek_evidence = workweek_evidence_validator.capture!
    end

    def workweek_evidence_validator
      PayrollIntake::WorkweekEvidence.new(
        pay_period: pay_period,
        allow_misaligned: effective_settings.allow_misaligned_workweek?,
        overtime_mode: effective_settings.overtime_mode,
        workweek_alignment: effective_settings.workweek_alignment
      )
    end

    def workweek_evidence
      @workweek_evidence || capture_workweek_evidence!
    end

    def build_document_attributes
      attributes = []
      if pasted_text.present?
        source_bytes = pasted_text.b
        attributes << {
          document_type: "pasted_text",
          source_role: source_role_for(filename: "pasted-text.txt", content_type: "text/plain", position: attributes.length, pasted: true),
          position: attributes.length,
          text_content: pasted_text,
          byte_size: source_bytes.bytesize,
          sha256: Digest::SHA256.hexdigest(source_bytes),
          verification_status: "verified",
          verified_at: Time.current,
          metadata: { character_count: pasted_text.length }
        }
      end

      attributes.concat(uploaded_document_attributes(starting_position: attributes.length))
    end

    def uploaded_document_attributes(starting_position:)
      document_uuid = SecureRandom.uuid
      file_snapshots.map.with_index do |snapshot, index|
        key = StagingStoragePolicy.new_key("payroll-intake/#{company.id}/#{pay_period.id}/#{document_uuid}/#{index}-#{snapshot[:filename]}")
        @stored_references << key
        storage_service.upload(key, snapshot[:data], content_type: snapshot[:content_type])
        verify_retained_source!(key, snapshot)
        {
          payroll_submission_document: snapshot[:portal_document] || @portal_documents[index],
          document_type: document_type_for(snapshot),
          source_role: source_role_for(
            filename: snapshot[:filename],
            content_type: snapshot[:content_type],
            position: starting_position + index,
            pasted: false
          ),
          position: starting_position + index,
          filename: snapshot[:filename],
          content_type: snapshot[:content_type],
          storage_reference: key,
          scan_status: ClientDocumentScanner.adapter.initial_status,
          byte_size: snapshot[:data].bytesize,
          sha256: snapshot[:sha256],
          verification_status: "verified",
          verified_at: Time.current,
          metadata: { bytes: snapshot[:data].bytesize, carried_from_document_id: snapshot[:carried_from_document_id] }.compact
        }
      end
    end

    def persist_documents!(session, document_attributes)
      document_attributes.each do |attributes|
        session.documents.create!(attributes)
      end
    end

    def extract_rows
      if deterministic_adapter?
        return adapter_class.new(pay_period: pay_period, company: company).extract(files: files, pasted_text: pasted_text)
      end

      text_extraction = extract_rows_from_text
      return text_extraction.merge(trusted_source: true) if text_extraction[:rows].present?

      ai_extraction = PayrollIntake::AiExtractor.new(
        source_type: source_type,
        adapter: adapter_class,
        text: pasted_text,
        files: files
      ).call
      {
        rows: ai_extraction[:rows],
        detected_period: ai_extraction[:detected_period] || text_extraction[:detected_period],
        warnings: Array(text_extraction[:warnings]) + Array(ai_extraction[:warnings]),
        trusted_source: false
      }
    end

    def extract_rows_from_text
      parser_class = adapter_class.respond_to?(:text_parser_class) ? adapter_class.text_parser_class : nil
      return empty_extraction unless pasted_text.present? && parser_class

      parser_class.new(pasted_text).call
    end

    def empty_extraction
      { rows: [], warnings: [], detected_period: nil }
    end

    def storage_service
      @storage ||= R2StorageService.new
    end

    def verify_retained_source!(key, snapshot)
      retained = storage_service.download_with_limit(key, max_bytes: MAX_FILE_BYTES)
      valid = retained.present? && retained.bytesize == snapshot[:data].bytesize &&
        ActiveSupport::SecurityUtils.secure_compare(Digest::SHA256.hexdigest(retained), snapshot[:sha256])
      return if valid

      raise R2StorageService::UploadError, "Payroll source could not be verified after upload"
    end

    def cleanup_uploaded_sources!
      @stored_references.each do |key|
        storage_service.delete(key)
      rescue StandardError => e
        Rails.logger.error("Payroll intake source cleanup failed for #{key}: #{e.class}: #{e.message}")
      end
      @stored_references.clear
    end

    def next_package_revision
      PayrollIntakeSession.where(pay_period: pay_period).maximum(:package_revision).to_i + 1
    end

    def document_type_for(snapshot)
      content_type = snapshot[:content_type]
      return "pdf" if content_type == "application/pdf" || File.extname(snapshot[:filename]).casecmp(".pdf").zero?
      return "image" if content_type.start_with?("image/")

      "other"
    end

    def deterministic_adapter?
      descriptor&.deterministic? || adapter_class&.instance_methods(false)&.include?(:extract)
    end

    def source_role_for(filename:, content_type:, position:, pasted:)
      return "pasted_email" if pasted
      return "email_attachment" unless adapter_class.respond_to?(:source_role_for)

      adapter_class.source_role_for(filename: filename, content_type: content_type, position: position)
    end

    def sanitize_filename(filename)
      filename.gsub(/[^a-zA-Z0-9.\-_]+/, "-").presence || "upload"
    end
  end
end
