# frozen_string_literal: true

require "digest"

module Api
  module V1
    module Admin
      class PayrollFilingRecordsController < BaseController
        def index
          identity = filing_identity
          return if performed?

          originals = load_original_chain(identity)
          amendment_identity = amendment_lookup_identity(identity)
          amendments = load_amendment_chain(amendment_identity)
          record = PayrollFilingRecord.preferred_original_from(originals)
          current_source = current_source_snapshot(current_company, identity) if originals.any? || amendments.any?
          downloads = annual_downloads(current_company, identity[:tax_year], identity[:filing_type])
          logs = downloads.logs.to_a
          # Only built when there is a file to label: the inputs can't always
          # be read (a 1099 year with no reporting threshold yet).
          current = downloads.current_fingerprint if logs.any? && identity[:quarter].nil? && identity[:tax_year] >= YearEnd::Checklist::FIRST_TAX_YEAR
          legacy_originals = if identity[:filing_type] == "w2_gu_w3_ss" && identity[:agency] != "legacy"
            load_original_chain(identity.merge(agency: "legacy"))
          else
            []
          end
          legacy = PayrollFilingRecord.preferred_original_from(legacy_originals)
          chain_legacy_originals = if identity[:filing_type] == "w2_gu_w3_ss" && identity[:tax_year] < YearEnd::Checklist::FIRST_TAX_YEAR
            identity[:agency] == "legacy" ? originals : legacy_originals
          else
            []
          end
          chain_summary = build_amendment_chains(
            identity: amendment_identity,
            originals: chain_originals_for(identity: identity, amendment_identity: amendment_identity, originals: originals),
            amendments: amendments,
            legacy_originals: chain_legacy_originals
          )
          render json: {
            filing: record ? serialize_record(record, current_source: current_source) : nil,
            filings: originals.map { |attempt| serialize_record(attempt, current_source: current_source) },
            amendments: amendments.map { |attempt| serialize_record(attempt, current_source: current_source) },
            amendment_chains: chain_summary[:chains],
            chain_head_id: chain_summary[:chain_head_id],
            effective_baseline_id: chain_summary[:effective_baseline_id],
            legacy_filing: legacy ? serialize_record(legacy, current_source: current_source) : nil,
            downloads: logs.map { |log| { id: log.id, created_at: log.created_at.iso8601, actor_name: log.actor_name, file_digest: log.metadata["file_digest"], current: current.present? && log.metadata["readiness_fingerprint"] == current } }
          }
        end

        def create_event
          identity = filing_identity(for_event: true)
          return if performed?
          return render json: { error: "Idempotency key is required" }, status: :unprocessable_entity if params[:idempotency_key].blank?

          if params[:file].present? && !valid_uploaded_file?(params[:file])
            return render json: { error: "Upload a valid receipt or response file" }, status: :unprocessable_entity
          end

          existing_event = find_idempotent_event
          return render_idempotent_event(existing_event, identity) if existing_event

          unless params[:file].present? || (!amendment_request? && identity[:quarter].nil? && identity[:tax_year] >= YearEnd::Checklist::FIRST_TAX_YEAR)
            return render json: { error: "Choose the agency receipt or response file" }, status: :unprocessable_entity
          end

          digest = uploaded_file_digest
          uploaded_keys = []
          committed = false
          evidence_builder = if params[:file].present?
            lambda do |_locked_company|
              upload_result = upload_evidence(identity)
              uploaded_keys.concat(upload_result.uploaded_keys)
              upload_result.documents.fetch(0)
            end
          end

          event, replayed = ModuleSwitch.with_open_locks(current_company, ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS,
            expected_organization_id: authorized_company_organization_id,
            company_lock: "FOR NO KEY UPDATE") do |locked|
            recorder = PayrollFilingEvidenceRecorder.new(
              company: locked.fetch(:company),
              actor: current_user,
              attributes: identity.merge(event_attributes),
              evidence_document_builder: evidence_builder,
              uploaded_file_digest: digest
            )
            recorded_event = recorder.call

            unless recorder.replayed?
              AuditLog.record!(
                user: current_user,
                company_id: current_company_id,
                action: "payroll_filing_records##{recorded_event.event_type}",
                record_type: "payroll_filing_records",
                record_id: recorded_event.payroll_filing_record_id,
                subject_name: recorded_event.payroll_filing_record.display_name,
                metadata: {
                  event_id: recorded_event.id,
                  filing_type: recorded_event.payroll_filing_record.filing_type,
                  filing_kind: recorded_event.payroll_filing_record.filing_kind,
                  amendment_track: recorded_event.payroll_filing_record.amendment_track,
                  sequence_number: recorded_event.payroll_filing_record.sequence_number,
                  supersedes_filing_record_id: recorded_event.payroll_filing_record.supersedes_filing_record_id,
                  effective_baseline_filing_record_id: recorded_event.payroll_filing_record.effective_baseline_filing_record_id,
                  correction_group_id: recorded_event.payroll_filing_record.correction_group_id,
                  correction_record_type: recorded_event.correction_record_type,
                  correction_record_id: recorded_event.correction_record_id,
                  external_original_document_id: recorded_event.payroll_filing_record.external_original_document_id,
                  tax_year: recorded_event.payroll_filing_record.tax_year,
                  quarter: recorded_event.payroll_filing_record.quarter,
                  reference_number: recorded_event.reference_number,
                  evidence_document_id: recorded_event.evidence_document_id,
                  agency: recorded_event.payroll_filing_record.agency,
                  download_audit_id: recorded_event.download_audit_id,
                  file_digest: recorded_event.file_digest,
                  source_fingerprint: recorded_event.source_fingerprint
                },
                ip_address: request.remote_ip,
                user_agent: request.user_agent
              )
            end
            [ recorded_event, recorder.replayed? ]
          end
          committed = true

          return render_event_response(event, identity, status: :ok) if replayed

          render_event_response(event, identity, status: :created)
        rescue PayrollFilingEvidenceRecorder::Conflict => e
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          existing_event = find_idempotent_event
          return render_idempotent_event(existing_event, identity) if existing_event

          render json: { error: e.message }, status: :conflict
        rescue PayrollFilingEvidenceRecorder::Error => e
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          existing_event = find_idempotent_event
          return render_idempotent_event(existing_event, identity) if existing_event

          render json: { error: e.message }, status: :unprocessable_entity
        rescue ArgumentError => e
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          existing_event = find_idempotent_event
          return render_idempotent_event(existing_event, identity) if existing_event

          render json: { error: "The filing changed while this evidence was being saved. Refresh and try again." }, status: :conflict
        rescue ActiveRecord::RecordNotFound
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          render json: { error: "Company or filing record not found" }, status: :not_found
        rescue ActiveRecord::RecordInvalid => e
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        rescue R2StorageService::UploadError => e
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          render json: { error: e.message }, status: :unprocessable_entity
        rescue R2StorageService::DownloadError
          # Replaying an older event can need its stored evidence; an outage
          # there is retryable, not a conflict for this idempotency key.
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          render json: { error: "Unable to verify the earlier filing evidence right now. Try again." }, status: :service_unavailable
        rescue StandardError
          cleanup_uploaded_keys(uploaded_keys, committed: committed)
          raise
        end

        private

        def amendment_request?
          params[:filing_kind].to_s == "amendment"
        end

        def filing_identity(for_event: false)
          filing_type = params[:filing_type].to_s
          unless filing_type.in?(PayrollFilingRecord::FILING_TYPES)
            render json: { error: "Unsupported filing type" }, status: :unprocessable_entity
            return {}
          end

          tax_year = Integer(params[:tax_year], exception: false)
          unless tax_year&.in?(2000..2200)
            render json: { error: "tax_year must be a valid tax year" }, status: :unprocessable_entity
            return {}
          end

          annual = filing_type.in?(PayrollFilingRecord::ANNUAL_TYPES)
          quarter = annual ? nil : Integer(params[:quarter], exception: false)
          if !annual && !quarter&.in?(1..4)
            render json: { error: "quarter must be 1, 2, 3, or 4" }, status: :unprocessable_entity
            return {}
          end

          agency = if !annual
            ""
          elsif filing_type == "form_1099_nec"
            "drt"
          elsif for_event && amendment_request?
            params[:agency].presence.to_s
          elsif tax_year < YearEnd::Checklist::FIRST_TAX_YEAR
            "legacy"
          else
            params[:agency].presence || "legacy"
          end

          { company_id: current_company_id, filing_type: filing_type, tax_year: tax_year, quarter: quarter, agency: agency }
        end

        def amendment_lookup_identity(identity)
          if identity[:filing_type] == "w2_gu_w3_ss"
            requested_agency = params[:agency].presence.to_s
            return identity.merge(agency: requested_agency) if requested_agency.in?(%w[ssa drt])

            if requested_agency.blank? ||
                (requested_agency == "legacy" && identity[:tax_year] < YearEnd::Checklist::FIRST_TAX_YEAR)
              return identity.merge(agency: %w[ssa drt legacy])
            end
          end

          identity
        end

        def chain_originals_for(identity:, amendment_identity:, originals:, orig_identity: identity)
          if amendment_identity[:agency].is_a?(Array)
            return identity[:tax_year] >= YearEnd::Checklist::FIRST_TAX_YEAR ? load_original_chain(identity.merge(agency: %w[ssa drt])) : []
          end

          orig_identity[:agency] == amendment_identity[:agency] ? originals : []
        end

        def original_lookup_identity(identity)
          if identity[:filing_type] == "w2_gu_w3_ss" && identity[:tax_year] < YearEnd::Checklist::FIRST_TAX_YEAR
            return identity.merge(agency: "legacy")
          end

          identity
        end

        def event_params
          params.permit(
            :filing_kind,
            :amendment_track,
            :filing_record_id,
            :expected_head_id,
            :expected_effective_baseline_id,
            :expected_sequence_number,
            :sequence_number,
            :correction_group_id,
            :correction_record_type,
            :correction_record_id,
            :external_original_document_id,
            :download_audit_id,
            :event_type,
            :occurred_at,
            :reference_number,
            :preparer_name,
            :signer_name,
            :signer_title,
            :notes,
            :idempotency_key,
            :mef_processing_rejection,
            :mef_submission_id,
            :rejected_at
          )
        end

        # Pass external_original_reference and structured MeF rejection params
        # without silently dropping unknown or malformed fields so
        # PayrollFilingEventRequestMatcher explicitly rejects them.
        def event_attributes
          attrs = event_params.to_h
          if params.key?(:external_original_reference)
            raw_ref = params[:external_original_reference]
            attrs["external_original_reference"] = raw_ref.is_a?(ActionController::Parameters) ? raw_ref.to_unsafe_h : raw_ref
          end
          if params.key?(:reject_codes)
            raw_codes = params[:reject_codes]
            attrs["reject_codes"] = raw_codes.is_a?(ActionController::Parameters) ? raw_codes.to_unsafe_h : raw_codes
          end
          if params.key?(:mef_rejection)
            raw_mef = params[:mef_rejection]
            attrs["mef_rejection"] = raw_mef.is_a?(ActionController::Parameters) ? raw_mef.to_unsafe_h : raw_mef
          end
          attrs
        end

        def load_original_chain(identity)
          PayrollFilingRecord.includes(:external_original_document, events: [ :recorded_by, :evidence_document, :download_audit ])
            .originals
            .where(identity)
            .ordered_lineage
            .to_a
        end

        def load_amendment_chain(identity)
          PayrollFilingRecord.includes(:external_original_document, events: [ :recorded_by, :evidence_document, :download_audit ])
            .amendments
            .where(identity)
            .order(:amendment_track, :sequence_number, :id)
            .to_a
        end

        def amendment_chain_key(chain_agency, track)
          "#{chain_agency}:#{track}"
        end

        def build_amendment_chains(identity:, originals:, amendments:, legacy_originals:)
          if identity[:agency].is_a?(Array)
            chains = %w[ssa drt].each_with_object({}) do |chain_agency, acc|
              agency_originals = originals.select { |row| row.agency == chain_agency }
              agency_amendments = amendments.select { |row| row.agency == chain_agency }
              state = PayrollFilingRecord.amendment_chain_state(
                records: agency_originals + agency_amendments,
                amendment_track: "",
                legacy_originals: legacy_originals
              )
              acc[amendment_chain_key(chain_agency, "")] = {
                agency: chain_agency,
                amendment_track: "",
                chain_head_id: state[:chain_head]&.id,
                effective_baseline_id: state[:effective_baseline]&.id,
                in_flight_amendment_id: state[:in_flight_amendment]&.id
              }
            end

            return {
              chains: chains,
              chain_head_id: nil,
              effective_baseline_id: nil
            }
          end

          chain_agency = identity[:agency].to_s
          tracks = identity[:filing_type] == "federal_941" ? PayrollFilingRecord::AMENDMENT_TRACKS : [ "" ]
          chains = tracks.each_with_object({}) do |track, acc|
            state = PayrollFilingRecord.amendment_chain_state(
              records: originals + amendments,
              amendment_track: track,
              legacy_originals: legacy_originals
            )
            acc[amendment_chain_key(chain_agency, track)] = {
              agency: chain_agency,
              amendment_track: track,
              chain_head_id: state[:chain_head]&.id,
              effective_baseline_id: state[:effective_baseline]&.id,
              in_flight_amendment_id: state[:in_flight_amendment]&.id
            }
          end

          selected_track = if identity[:filing_type] == "federal_941"
            requested = params[:amendment_track].to_s
            requested.in?(PayrollFilingRecord::AMENDMENT_TRACKS) ? requested : nil
          else
            ""
          end
          selected_key = selected_track ? amendment_chain_key(chain_agency, selected_track) : nil

          {
            chains: chains,
            chain_head_id: selected_key ? chains.dig(selected_key, :chain_head_id) : nil,
            effective_baseline_id: selected_key ? chains.dig(selected_key, :effective_baseline_id) : nil
          }
        end

        def render_event_response(event, identity, status:)
          orig_identity = original_lookup_identity(identity)
          originals = load_original_chain(orig_identity)
          amendment_identity = amendment_lookup_identity(identity)
          amendments = load_amendment_chain(amendment_identity)
          legacy_originals = if identity[:filing_type] == "w2_gu_w3_ss" &&
              identity[:tax_year] < YearEnd::Checklist::FIRST_TAX_YEAR
            orig_identity[:agency] == "legacy" ? originals : load_original_chain(identity.merge(agency: "legacy"))
          else
            []
          end
          recorded = (originals + amendments).find { |attempt| attempt.id == event.payroll_filing_record_id } ||
            PayrollFilingRecord.includes(:external_original_document, events: [ :recorded_by, :evidence_document, :download_audit ]).find(event.payroll_filing_record_id)
          preferred_original = PayrollFilingRecord.preferred_original_from(originals)
          response_filing = if recorded.amendment? && recorded.external_original_reference.present?
            nil
          else
            preferred_original
          end
          current_source = current_source_snapshot(recorded.company, identity)
          chain_summary = build_amendment_chains(
            identity: amendment_identity,
            originals: chain_originals_for(
              identity: identity,
              amendment_identity: amendment_identity,
              originals: originals,
              orig_identity: orig_identity
            ),
            amendments: amendments,
            legacy_originals: legacy_originals
          )
          render json: {
            filing: response_filing ? serialize_record(response_filing, current_source: current_source) : nil,
            recorded_filing: serialize_record(recorded, current_source: current_source),
            filings: originals.map { |attempt| serialize_record(attempt, current_source: current_source) },
            amendments: amendments.map { |attempt| serialize_record(attempt, current_source: current_source) },
            amendment_chains: chain_summary[:chains],
            chain_head_id: chain_summary[:chain_head_id],
            effective_baseline_id: chain_summary[:effective_baseline_id]
          }, status: status
        end

        def current_source_snapshot(company, identity)
          PayrollFilingSourceSnapshot.new(
            company: company,
            tax_year: identity[:tax_year],
            quarter: identity[:quarter]
          ).call
        end

        def upload_evidence(identity)
          label = PayrollFilingRecord.new(identity.except(:company_id).merge(
            filing_kind: amendment_request? ? "amendment" : "original",
            status: "submitted",
            submitted_at: Time.current,
            confirmation_number: "pending",
            source_fingerprint: "0" * 64
          )).display_name
          upload_params = ActionController::Parameters.new(
            file: params[:file],
            title: "#{label} #{params[:event_type].to_s.humanize} evidence",
            category: "filing_evidence",
            notes: params[:notes],
            visible_to_client: false
          )
          ClientDocumentUploadService.new(
            company_id: current_company_id,
            current_user: current_user,
            params: upload_params,
            for_link: true
          ).upload!
        end

        def cleanup_uploaded_keys(uploaded_keys, committed:)
          return if committed || uploaded_keys.blank?

          storage = R2StorageService.new
          uploaded_keys.uniq.each do |key|
            next if ClientDocument.where(file_key: key).exists?

            storage.delete(key)
          end
        rescue StandardError => e
          Rails.logger.error("Unable to clean failed filing-evidence upload: #{e.class}: #{e.message}")
        end

        def valid_uploaded_file?(file)
          file.respond_to?(:tempfile) &&
            file.tempfile.respond_to?(:read) &&
            file.respond_to?(:original_filename) &&
            file.respond_to?(:content_type)
        end

        def render_idempotent_event(event, identity)
          unless same_event_request?(event, identity)
            return render json: {
              error: "This idempotency key was already used for different filing evidence"
            }, status: :conflict
          end

          render_event_response(event, identity, status: :ok)
        end

        def find_idempotent_event
          PayrollFilingEvent.includes(:evidence_document).find_by(
            company_id: current_company_id,
            idempotency_key: params[:idempotency_key]
          )
        end

        def same_event_request?(event, identity)
          PayrollFilingEventRequestMatcher.same_request?(
            event: event,
            identity: identity,
            attributes: event_attributes,
            uploaded_file_digest: uploaded_file_digest
          )
        end

        def uploaded_file_digest
          return @uploaded_file_digest if defined?(@uploaded_file_digest)

          @uploaded_file_digest = if params[:file].present?
            file = params[:file]
            raise ArgumentError, "Upload a valid receipt or response file" unless valid_uploaded_file?(file)

            io = file.tempfile
            io.rewind if io.respond_to?(:rewind)
            digest = Digest::SHA256.hexdigest(io.read)
            io.rewind if io.respond_to?(:rewind)
            digest
          end
        end

        def serialize_record(record, current_source: nil)
          current_source ||= PayrollFilingSourceSnapshot.new(
            company: record.company,
            tax_year: record.tax_year,
            quarter: record.quarter
          ).call
          serialized = {
            id: record.id,
            filing_type: record.filing_type,
            display_name: record.display_name,
            agency: record.agency,
            agency_label: record.agency_label,
            tax_year: record.tax_year,
            quarter: record.quarter,
            filing_kind: record.filing_kind,
            sequence_number: record.sequence_number,
            amendment_track: record.amendment_track,
            lineage_preserved: record.lineage_preserved,
            superseded_at: record.superseded_at&.iso8601,
            supersedes_filing_record_id: record.supersedes_filing_record_id,
            effective_baseline_filing_record_id: record.effective_baseline_filing_record_id,
            correction_group_id: record.correction_group_id,
            external_original_reference: record.external_original_reference,
            external_original_document: record.external_original_document && {
              id: record.external_original_document.id,
              file_name: record.external_original_document.file_name,
              content_type: record.external_original_document.content_type,
              preview_available: record.external_original_document.preview_available?
            },
            status: record.status,
            submitted_at: record.submitted_at&.iso8601,
            resolved_at: record.resolved_at&.iso8601,
            confirmation_number: record.confirmation_number,
            source_fingerprint: record.source_fingerprint,
            current_source_fingerprint: current_source.fingerprint,
            source_changed: source_changed?(record, current_source),
            events: record.events.map { |event| serialize_event(event) }
          }
          # Read from every amendment for the filing, not just the agency this
          # view shows, so the panel offers the same actions the recorder allows.
          serialized[:has_amendment_children] = record.filing_amended? if record.original?
          serialized
        end

        def source_changed?(record, current_source)
          return record.source_fingerprint != current_source.fingerprint unless record.annual?

          submitted = record.events.reverse.find { |event| event.download_audit_id.present? }
          return record.source_fingerprint != current_source.fingerprint unless submitted

          current = annual_downloads(record.company, record.tax_year, record.filing_type).readable_fingerprint
          current.nil? || submitted.download_audit.metadata["readiness_fingerprint"] != current
        end

        # One per filing per request: the downloads list and each record's
        # source-change check share the (costly) input fingerprint.
        def annual_downloads(company, year, filing_type)
          @annual_downloads ||= {}
          @annual_downloads[[ company.id, year, filing_type ]] ||= AnnualFilingDownloads.new(company: company, year: year, filing_type: filing_type)
        end

        def serialize_event(event)
          {
            id: event.id,
            event_type: event.event_type,
            from_status: event.from_status,
            to_status: event.to_status,
            occurred_at: event.occurred_at.iso8601,
            reference_number: event.reference_number,
            preparer_name: event.preparer_name,
            signer_name: event.signer_name,
            signer_title: event.signer_title,
            notes: event.notes,
            source_fingerprint: event.source_fingerprint,
            recorded_by: event.recorded_by.name,
            download_audit_id: event.download_audit_id,
            file_digest: event.file_digest,
            correction_record_type: event.correction_record_type,
            correction_record_id: event.correction_record_id,
            mef_rejection: event.mef_rejection_metadata,
            evidence_document: event.evidence_document && {
              id: event.evidence_document.id,
              file_name: event.evidence_document.file_name,
              content_type: event.evidence_document.content_type,
              preview_available: event.evidence_document.preview_available?
            }
          }
        end
      end
    end
  end
end
