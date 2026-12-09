# frozen_string_literal: true

module FulfillmentSteps
  # Attaches proof to one fulfillment step: a new staff-only upload, or an
  # existing staff-only file of the same company. Takes the same locks as
  # TransitionService. An upload is created with ClientDocument.create_for_link!
  # and handed to the scanner after it is linked, in the same transaction, so
  # it is never readable before its safety check passes.
  #
  # Replacing proof records proof_replaced with the new file. The earlier
  # file stays referenced by its own proof_attached (or proof_replaced)
  # event, so both stay protected from deletion and archival by the
  # ClientDocument retention triggers, including after switch-off.
  class ProofService
    class NotFound < StandardError; end

    TAX_CHECK_STEPS = Generator::TAX_CHECK_STEPS

    class << self
      def upload!(pay_period:, step_id:, actor:, expected_lock_version:, file:, title: nil)
        raise TransitionService::Invalid, "Choose a file to upload." if file.blank?
        unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename) && file.respond_to?(:content_type)
          raise TransitionService::Invalid, "Please choose a file from your device and try again."
        end
        if file.size.to_i > ClientDocumentUploadService::MAX_TOTAL_BYTES
          raise TransitionService::Invalid, "This file is larger than 50 MB. Upload a smaller copy of the receipt."
        end
        # Checked again under the locks; this only avoids storing a file that
        # can't be linked.
        raise TransitionService::Off, TransitionService::OFF_MESSAGE unless ModuleSwitch.on?(pay_period.company, ModuleSwitch::FIRM_OPS_KEY)

        content_type = begin
          ClientDocumentFileValidator.new(file).validate!
        rescue ClientDocumentFileValidator::InvalidFile => error
          raise TransitionService::Invalid, "#{file.original_filename}: #{error.message}"
        end

        storage = R2StorageService.new
        file_key = build_file_key(pay_period.company_id, file.original_filename)
        uploaded = false
        committed = false
        begin
          storage.upload(file_key, file.tempfile || file, content_type: content_type)
          uploaded = true
          step = TransitionService.with_step_locks(pay_period: pay_period, step_id: step_id, actor: actor,
            expected_lock_version: expected_lock_version) do |context|
            locked_step = context.fetch(:step)
            document = ClientDocument.create_for_link!(
              company: context.fetch(:company),
              uploaded_by: actor,
              title: title.to_s.strip.presence&.first(255) || "#{locked_step.label} proof — #{file.original_filename}".first(255),
              category: category_for(locked_step),
              file_name: file.original_filename,
              file_key: file_key,
              content_type: content_type,
              file_size: file.size,
              preview_status: ClientDocument.initial_preview_status_for(file),
              visible_to_client: false,
              shared_by_staff: true
            )
            document.ensure_linkable!
            attach!(context, document, actor, source: "upload")
            document.start_scan_after_link!
            locked_step
          end
          committed = true
          step
        ensure
          cleanup_unreferenced_upload!(storage, file_key) if uploaded && !committed
        end
      end

      def link!(pay_period:, step_id:, actor:, expected_lock_version:, client_document_id:)
        raw_id = client_document_id.to_s
        raise TransitionService::Invalid, "Choose a file to link." unless raw_id.match?(/\A[1-9]\d{0,18}\z/)

        TransitionService.with_step_locks(pay_period: pay_period, step_id: step_id, actor: actor,
          expected_lock_version: expected_lock_version) do |context|
          # Scoped to the locked company, so another company's file id is
          # simply not found.
          document = ClientDocument.lock.find_by(id: raw_id.to_i, company_id: context.fetch(:company).id)
          raise NotFound, "File not found" unless document
          if document.visible_to_client?
            raise TransitionService::Invalid, "Only staff-only files can be step proof. Choose a file that isn't shared with the client."
          end

          document.ensure_usable_for!(:download, staff_read: false)
          attach!(context, document, actor, source: "linked")
          context.fetch(:step)
        end
      end

      def category_for(step)
        TAX_CHECK_STEPS.include?(step.step_key) ? "filing_evidence" : "misc"
      end

      private

      def attach!(context, document, actor, source:)
        step = context.fetch(:step)
        raise TransitionService::Invalid, "This file is already the step's proof." if step.proof_document_id == document.id

        previous_id = step.proof_document_id
        step.proof_document = document
        step.save!
        event_type = previous_id ? "proof_replaced" : "proof_attached"
        TransitionService.record_events!(step, actor, [
          { event_type: event_type, from_status: step.status, to_status: step.status, note: document.title, client_document_id: document.id }
        ])
        AuditLog.record!(
          user: actor,
          organization_id: context.fetch(:company).organization_id,
          company_id: step.company_id,
          action: "pay_period_fulfillment_step##{event_type}",
          record_type: "PayPeriodFulfillmentStep",
          record_id: step.id,
          subject_name: step.label,
          event_category: "activity",
          metadata: {
            "pay_period_id" => step.pay_period_id, "step_key" => step.step_key, "client_document_id" => document.id,
            "previous_client_document_id" => previous_id, "source" => source, "file_name" => document.file_name
          }
        )
      end

      def build_file_key(company_id, original_filename)
        sanitized_name = File.basename(original_filename.to_s).gsub(/[^A-Za-z0-9.\-_]/, "_")
        StagingStoragePolicy.new_key("client_documents/company_#{company_id}/#{Time.current.strftime('%Y/%m')}/#{SecureRandom.uuid}_#{sanitized_name}")
      end

      def cleanup_unreferenced_upload!(storage, file_key)
        return if ClientDocument.where(file_key: file_key).exists?

        storage.delete(file_key)
      rescue StandardError => error
        Rails.logger.error("Unable to clean failed fulfillment step proof upload: #{error.class}")
      end
    end
  end
end
