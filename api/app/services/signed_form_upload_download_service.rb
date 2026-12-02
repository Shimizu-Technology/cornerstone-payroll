# frozen_string_literal: true

require "digest"

class SignedFormUploadDownloadService
  class IntegrityError < StandardError; end

  Result = Struct.new(:bytes, :filename, :content_type, keyword_init: true)

  def initialize(upload:, storage: R2StorageService.new)
    @upload = upload
    @storage = storage
  end

  def fetch_verified_bytes!
    @upload.ensure_usable_for!(:download)

    bytes = @storage.download_with_limit(@upload.storage_key, max_bytes: EmployeeSignedFormUpload::MAX_FILE_SIZE)
    unless bytes && bytes.bytesize == @upload.byte_size && Digest::SHA256.hexdigest(bytes) == @upload.sha256
      Rails.error.report(
        StandardError.new("Signed form upload #{@upload.id} is missing or failed SHA-256 verification"),
        handled: true
      )
      raise IntegrityError, "The stored file could not be verified. Contact Cornerstone."
    end

    Result.new(
      bytes: bytes,
      filename: @upload.download_filename,
      content_type: @upload.content_type
    )
  rescue R2StorageService::DownloadError => error
    Rails.error.report(error, handled: true)
    raise IntegrityError, "The stored file could not be retrieved. Please try again or contact Cornerstone."
  end
end
