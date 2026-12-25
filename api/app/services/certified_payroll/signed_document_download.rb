# frozen_string_literal: true

require "digest"

module CertifiedPayroll
  # Reads a signed report's stored document back (docs/certified-payroll/
  # BUILD_PLAN.md CP-1.7): the stamped WH-347 for an electronic signature, the
  # uploaded scan for a wet one. The bytes are sent only when their size and
  # SHA-256 equal what the signature recorded, so a download is the signed
  # document byte for byte.
  class SignedDocumentDownload
    class IntegrityError < StandardError; end

    Result = Struct.new(:bytes, :filename, :content_type, keyword_init: true)

    def initialize(signature:, storage: R2StorageService.new)
      @signature = signature
      @storage = storage
    end

    def fetch_verified_bytes!
      signature = @signature
      bytes = @storage.download_with_limit(signature.pdf_storage_key, max_bytes: [ signature.pdf_byte_size, 1 ].max)
      unless bytes && bytes.bytesize == signature.pdf_byte_size && Digest::SHA256.hexdigest(bytes) == signature.pdf_sha256
        Rails.error.report(StandardError.new("Certified payroll signature #{signature.id} document failed SHA-256 verification"), handled: true)
        raise IntegrityError, "The signed report could not be verified. Contact Cornerstone."
      end

      Result.new(bytes: bytes, filename: filename, content_type: signature.pdf_content_type)
    rescue R2StorageService::DownloadError, Seahorse::Client::NetworkingError => error
      Rails.error.report(error, handled: true)
      raise IntegrityError, "The signed report could not be retrieved. Please try again or contact Cornerstone."
    end

    private

    def filename
      report = @signature.report
      base = Wh347Pdf.new(report: report, stamp: Wh347Pdf::Stamp.new).filename.delete_suffix("_SIGNED.pdf")
      extension = { "image/png" => "png", "image/jpeg" => "jpg" }.fetch(@signature.pdf_content_type, "pdf")
      "#{base}_#{@signature.wet? ? 'WET_SIGNED' : 'SIGNED'}.#{extension}"
    end
  end
end
