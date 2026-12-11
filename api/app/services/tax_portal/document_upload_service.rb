# frozen_string_literal: true

module TaxPortal
  # A Tax Client Portal upload onto a published return (#984), the same way a
  # staff upload enters the Tax Documents Vault (#973): up to 50 MB, checked
  # against the allowed types by its bytes, stored in quarantine first, then
  # saved pending (upload_source portal, client_visible true) with its audit
  # entry in one transaction, and scanned by ScanTaxReturnDocumentJob. It
  # refuses (Unavailable) without a real malware scanner or configured Tax
  # storage.
  #
  # Call it inside the portal scope: the tax_portal_insert policy accepts only
  # this shape of row, on a portal_visible return that takes documents.
  class DocumentUploadService
    # Categories a taxpayer supplies; draft and final returns come from staff.
    CATEGORIES = (TaxReturnDocument::CATEGORIES - %w[draft_return final_return]).freeze

    class Refused < StandardError
      attr_reader :code, :fields

      def initialize(code, message, fields: [])
        @code = code
        @fields = fields
        super(message)
      end
    end

    class Unavailable < StandardError
      attr_reader :code, :detail

      def initialize(code, message, detail: nil)
        @code = code
        @detail = detail
        super(message)
      end
    end

    def initialize(tax_return:, user:, file:, category:, description:, storage: nil)
      @tax_return = tax_return
      @user = user
      @file = file
      @category = category.to_s.strip.downcase.presence || "other"
      @description = description
      @storage = storage
    end

    # Yields the saved document inside its transaction so the caller writes
    # the audit entry there; a failed audit rolls the row back and removes
    # the quarantined object.
    def call
      unless @file.respond_to?(:tempfile) && @file.respond_to?(:original_filename) && @file.respond_to?(:size)
        raise Refused.new("tax_document_file_required", "Choose a file to upload", fields: %w[file])
      end
      unless CATEGORIES.include?(@category)
        raise Refused.new("tax_document_invalid", "Choose a valid document category", fields: %w[category])
      end
      if (failure = TaxDocumentScanner.readiness_failure || TaxDocumentStorage.configuration_failure)
        raise Unavailable.new("tax_document_uploads_unavailable", failure)
      end

      document = build_document
      unless document.valid?
        raise Refused.new("tax_document_invalid", "Validation failed", fields: document.errors.attribute_names.map(&:to_s).uniq.sort)
      end

      store!(document)
      begin
        TaxReturnDocument.transaction do
          document.save!
          yield document if block_given?
        end
      rescue StandardError => error
        discard(document)
        raise unless error.is_a?(ActiveRecord::RecordInvalid)

        raise Refused.new("tax_document_invalid", "Validation failed",
          fields: document.errors.attribute_names.map(&:to_s).uniq.sort)
      end
      enqueue_scan(document)
      document
    end

    private

    def build_document
      content_type = ClientDocumentFileValidator.new(@file, max_bytes: TaxReturnDocument::MAX_BYTES,
        max_mb: TaxReturnDocument::MAX_MB).validate!
      document = TaxReturnDocument.new(organization_id: @tax_return.organization_id, tax_return: @tax_return,
        tax_client_id: @tax_return.tax_client_id, category: @category, description: @description, client_visible: true,
        filename: display_filename(@file.original_filename), content_type: content_type, byte_size: @file.size,
        checksum_sha256: TaxDocumentStorage.sha256_io(@file.tempfile), scan_status: "pending", upload_source: "portal",
        uploaded_by: @user)
      document.quarantine_key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX,
        organization_id: @tax_return.organization_id, tax_return_id: @tax_return.id, filename: document.filename)
      document
    rescue ClientDocumentFileValidator::InvalidFile => error
      raise Refused.new("tax_document_file_invalid", "The file #{error.message}", fields: %w[file])
    end

    def store!(document)
      storage.put_quarantine(document.quarantine_key, @file.tempfile, content_type: document.content_type,
        checksum: document.checksum_sha256)
    rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
      raise Unavailable.new("tax_document_storage_unavailable", "Tax document storage is unavailable. Try again shortly.",
        detail: error.class.name)
    end

    def discard(document)
      storage.delete(document.quarantine_key)
    rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError => error
      PayrollTelemetry.log(:warn, "tax_document_storage_cleanup_failed", organization_id: @tax_return.organization_id,
        error_class: error.class.name)
    end

    # The upload has committed; a failed enqueue leaves it pending (and
    # undownloadable) for a retry.
    def enqueue_scan(document)
      ScanTaxReturnDocumentJob.perform_later(document.id, document.organization_id)
    rescue StandardError => error
      PayrollTelemetry.log(:error, "tax_document_scan_enqueue_failed", tax_return_document_id: document.id,
        organization_id: document.organization_id, error_class: error.class.name)
    end

    def storage
      @storage ||= TaxDocumentStorage.new
    end

    # The file's own name without any path or control characters.
    def display_filename(name)
      base = File.basename(name.to_s.tr("\\", "/")).gsub(/[[:cntrl:]]/, "").squish
      base = "upload" if base.blank? || base.match?(/\A\.+\z/)
      base.last(255)
    end
  end
end
