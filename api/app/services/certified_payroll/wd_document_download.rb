# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # Reads a wage determination's stored PDF back and checks it against the size
  # and SHA-256 recorded when it was uploaded, the way a signed form scan is
  # (docs/certified-payroll/BUILD_PLAN.md CP-0.4).
  class WdDocumentDownload
    class IntegrityError < StandardError; end

    Result = Struct.new(:bytes, :filename, :content_type, keyword_init: true)

    def initialize(wage_determination:, storage: R2StorageService.new)
      @wage_determination = wage_determination
      @storage = storage
    end

    def fetch_verified_bytes!
      wd = @wage_determination
      raise IntegrityError, "This revision has no document." unless wd.document?

      bytes = @storage.download_with_limit(wd.source_document_storage_key, max_bytes: WdDocumentValidator::MAX_FILE_SIZE)
      unless bytes && bytes.bytesize == wd.source_document_byte_size && Digest::SHA256.hexdigest(bytes) == wd.source_document_sha256
        Rails.error.report(
          StandardError.new("Wage determination #{wd.id} document is missing or failed SHA-256 verification"), handled: true
        )
        raise IntegrityError, "The stored file could not be verified. Contact Cornerstone."
      end

      Result.new(bytes: bytes, filename: wd.source_document_filename, content_type: wd.source_document_content_type)
    rescue R2StorageService::DownloadError, Seahorse::Client::NetworkingError => error
      Rails.error.report(error, handled: true)
      raise IntegrityError, "The stored file could not be retrieved. Please try again or contact Cornerstone."
    end
  end
end
