# frozen_string_literal: true

require "aws-sdk-s3"
require "fileutils"

# Cloudflare R2 Storage Service
#
# R2 is S3-compatible, so we use the AWS SDK with custom endpoint.
#
# Required ENV vars:
#   R2_ACCOUNT_ID
#   R2_ACCESS_KEY_ID
#   R2_SECRET_ACCESS_KEY
#   R2_BUCKET
#   R2_PUBLIC_URL (optional, for public access)
#
# Usage:
#   service = R2StorageService.new
#
#   # Upload
#   url = service.upload("paystubs/emp_1_2026-02-05.pdf", pdf_binary)
#
#   # Download
#   data = service.download("paystubs/emp_1_2026-02-05.pdf")
#
#   # Signed URL (for temporary access)
#   url = service.signed_url("paystubs/emp_1_2026-02-05.pdf", expires_in: 1.hour)
#
class R2StorageService
  class ConfigurationError < StandardError; end
  class UploadError < StandardError; end
  class ObjectAlreadyExistsError < UploadError; end
  class DownloadError < StandardError; end
  class InvalidKeyError < StandardError; end
  LOCAL_STORAGE_ROOT = if Rails.env.test? && ENV["TEST_STORAGE_ROOT"].present?
    Pathname(ENV.fetch("TEST_STORAGE_ROOT")).join("local_r2_storage")
  else
    Rails.root.join("tmp", "local_r2_storage", Rails.env)
  end
  STAGING_STORAGE_ROOT = Rails.root.join("storage", "local_r2_storage")

  def initialize
    StagingOutboundPolicy.validate_storage!
    validate_configuration!
  end

  # Upload a file to R2
  #
  # @param key [String] The object key (path in bucket)
  # @param data [String, IO] Binary data or readable IO to upload
  # @param content_type [String] MIME type (default: application/pdf)
  # @return [String] The object URL
  def upload(key, data, content_type: "application/pdf")
    validate_staging_storage!
    StagingStoragePolicy.write!(key)
    return upload_locally(key, data) unless configured?

    client.put_object(
      bucket: bucket_name,
      key: key,
      body: rewindable_upload_body(data),
      content_type: content_type
    )

    object_url(key)
  rescue Aws::S3::Errors::ServiceError => e
    Rails.logger.error("R2 upload failed: #{e.message}")
    raise UploadError, "File upload failed. Please try again."
  end

  # Upload an immutable object to a private bucket only.
  # Refuses if R2_PUBLIC_URL is set, refuses overwriting an existing key, and
  # returns only the storage key (never a URL).
  def upload_immutable_private(key, data, content_type:)
    validate_staging_storage!
    StagingStoragePolicy.write!(key)
    if public_url.present?
      raise ConfigurationError, "Signed form uploads require a private R2 bucket (R2_PUBLIC_URL must not be set)"
    end
    return upload_locally_immutable(key, data) unless configured?

    client.put_object(
      bucket: bucket_name,
      key: key,
      body: rewindable_upload_body(data),
      content_type: content_type,
      if_none_match: "*"
    )

    key
  rescue Aws::S3::Errors::PreconditionFailed
    raise ObjectAlreadyExistsError, "Storage object already exists"
  rescue Aws::S3::Errors::ServiceError => e
    Rails.logger.error("R2 immutable private upload failed: #{e.message}")
    raise UploadError, "File upload failed. Please try again."
  end

  # Download a file from R2
  #
  # @param key [String] The object key
  # @return [String] Binary data
  def download(key)
    validate_staging_storage!
    return download_locally(key) unless configured?

    response = client.get_object(
      bucket: bucket_name,
      key: key
    )

    response.body.read
  rescue Aws::S3::Errors::NoSuchKey
    nil
  rescue Aws::S3::Errors::ServiceError => e
    Rails.logger.error("R2 download failed: #{e.message}")
    raise DownloadError, "File download failed. Please try again."
  end

  # Download a file only when the object is small enough to inline safely.
  #
  # @param key [String] The object key
  # @param max_bytes [Integer] Maximum allowed object size
  # @return [String, nil] Binary data
  def download_with_limit(key, max_bytes:)
    validate_staging_storage!
    return download_locally_with_limit(key, max_bytes: max_bytes) unless configured?

    metadata = client.head_object(bucket: bucket_name, key: key)
    if metadata.content_length.to_i > max_bytes
      raise DownloadError, "Object exceeds #{max_bytes} byte download limit"
    end

    # Metadata can change between HEAD and GET. Enforce the bound on the
    # streamed body too, before accumulating a replacement object's bytes.
    bytes = +"".b
    client.get_object(bucket: bucket_name, key: key) do |chunk|
      if chunk.bytesize > max_bytes - bytes.bytesize
        raise DownloadError, "Object exceeds #{max_bytes} byte download limit"
      end
      bytes << chunk
    end
    bytes
  rescue Aws::S3::Errors::NoSuchKey, Aws::S3::Errors::NotFound
    nil
  rescue Aws::S3::Errors::ServiceError => e
    Rails.logger.error("R2 metadata lookup failed: #{e.message}")
    raise DownloadError, "File lookup failed. Please try again."
  end

  # Check if an object exists
  #
  # @param key [String] The object key
  # @return [Boolean]
  def exists?(key)
    validate_staging_storage!
    return File.exist?(local_path_for(key)) unless configured?

    client.head_object(bucket: bucket_name, key: key)
    true
  rescue Aws::S3::Errors::NotFound
    false
  end

  # Delete an object. A certified payroll record under its retention period is
  # refused (CertifiedPayroll::RetentionHold::Held), whoever asks.
  #
  # @param key [String] The object key
  def delete(key)
    CertifiedPayroll::RetentionHold.refuse_delete!(key)
    validate_staging_storage!
    return unless StagingStoragePolicy.delete_allowed?(key)
    return delete_locally(key) unless configured?

    client.delete_object(bucket: bucket_name, key: key)
  rescue Aws::S3::Errors::ServiceError => e
    Rails.logger.error("R2 delete failed: #{e.message}")
    raise UploadError, "File removal failed. Please try again."
  end

  # Generate a pre-signed URL for temporary access
  #
  # @param key [String] The object key
  # @param expires_in [Integer] Seconds until expiration (default: 1 hour)
  # @return [String] Pre-signed URL
  def signed_url(key, expires_in: 3600)
    validate_staging_storage!
    StagingStoragePolicy.block_urls!
    return "local-r2://#{key}" unless configured?

    signer = Aws::S3::Presigner.new(client: client)
    signer.presigned_url(
      :get_object,
      bucket: bucket_name,
      key: key,
      expires_in: expires_in
    )
  end

  # List objects with a prefix
  #
  # @param prefix [String] Key prefix to filter by
  # @return [Array<String>] List of keys
  def list(prefix: nil)
    validate_staging_storage!
    unless configured?
      pattern = prefix.present? ? File.join(local_storage_root.to_s, prefix, "**", "*") : File.join(local_storage_root.to_s, "**", "*")
      return Dir.glob(pattern).select { |path| File.file?(path) }.map { |path| Pathname(path).relative_path_from(local_storage_root).to_s }
    end

    response = client.list_objects_v2(
      bucket: bucket_name,
      prefix: prefix
    )

    response.contents.map(&:key)
  end

  private

  def validate_staging_storage!
    return unless StagingOutboundPolicy.staging?

    StagingStoragePolicy.validate!
    return unless @client

    config = @client.config
    StagingStoragePolicy.validate!(bucket: bucket_name, access_key: config.credentials.credentials.access_key_id, secret_access_key: config.credentials.credentials.secret_access_key, endpoint: config.endpoint.to_s.delete_suffix("/"), region: config.region)
  end

  def client
    validate_staging_storage!
    @client ||= Aws::S3::Client.new(
      access_key_id: access_key_id,
      secret_access_key: secret_access_key,
      endpoint: endpoint,
      region: "auto",
      force_path_style: true
    )
  end

  def account_id
    ENV.fetch("R2_ACCOUNT_ID")
  end

  def access_key_id
    ENV.fetch("R2_ACCESS_KEY_ID")
  end

  def secret_access_key
    ENV.fetch("R2_SECRET_ACCESS_KEY")
  end

  def bucket_name
    ENV.fetch("R2_BUCKET_NAME", ENV.fetch("R2_BUCKET", "cornerstone-payroll"))
  end

  def endpoint
    ENV.fetch("R2_ENDPOINT", "https://#{account_id}.r2.cloudflarestorage.com")
  end

  def public_url
    ENV["R2_PUBLIC_URL"]
  end

  def object_url(key)
    return "r2://#{bucket_name}/#{key}" if StagingOutboundPolicy.staging?

    if public_url.present?
      "#{public_url}/#{key}"
    else
      # Return a placeholder - actual access will be via signed URL
      "r2://#{bucket_name}/#{key}"
    end
  end

  def validate_configuration!
    return if local_disk_storage?
    # An isolated rehearsal never falls back to R2, even with credentials set.
    raise ConfigurationError, "DEPLOYMENT_ENV=rehearsal requires a valid isolated rehearsal with local storage" if RehearsalDeployment.rehearsal?

    missing = []
    missing << "R2_ACCOUNT_ID" unless ENV["R2_ACCOUNT_ID"].present?
    missing << "R2_ACCESS_KEY_ID" unless ENV["R2_ACCESS_KEY_ID"].present?
    missing << "R2_SECRET_ACCESS_KEY" unless ENV["R2_SECRET_ACCESS_KEY"].present?

    if missing.any?
      Rails.logger.warn("R2 Storage not configured. Missing: #{missing.join(', ')}")
      # Don't raise in development - allows testing without R2
      raise ConfigurationError, "R2 not configured: #{missing.join(', ')}" if Rails.env.production?
    end
  end

  def configured?
    return false if local_disk_storage? || RehearsalDeployment.rehearsal?
    return false if Rails.env.test? && ENV["R2_USE_REMOTE_IN_TEST"] != "true"

    ENV["R2_ACCOUNT_ID"].present? &&
      ENV["R2_ACCESS_KEY_ID"].present? &&
      ENV["R2_SECRET_ACCESS_KEY"].present?
  end

  def local_storage_root
    return Pathname(ENV["LOCAL_STORAGE_ROOT"]).join("local_r2_storage") if local_deployment_storage_root?

    local_disk_storage? ? STAGING_STORAGE_ROOT : LOCAL_STORAGE_ROOT
  end

  def local_disk_storage?
    staging_local_storage? || rehearsal_local_storage?
  end

  # A validated isolated rehearsal (RehearsalDeployment) keeps objects on
  # disk too: it refuses every R2 setting, so nothing remote can be reached.
  # An invalid one gets no storage at all.
  def rehearsal_local_storage?
    return @rehearsal_local_storage if defined?(@rehearsal_local_storage)

    @rehearsal_local_storage = RehearsalDeployment.rehearsal? && ENV["R2_STORAGE_BACKEND"] == "local" &&
      ENV["ACTIVE_STORAGE_SERVICE"] == "local" && RehearsalDeployment.validate!(env: ENV) == true
  rescue RehearsalDeployment::ConfigurationError
    @rehearsal_local_storage = false
  end

  # A local production copy keeps objects in its own data directory.
  def local_deployment_storage_root?
    staging_local_storage? && LocalDeployment.local? && ENV["LOCAL_STORAGE_ROOT"].present?
  end

  # Staging and a local production copy keep objects on disk.
  def staging_local_storage?
    %w[staging local].include?(ENV["DEPLOYMENT_ENV"]) &&
      ENV["R2_STORAGE_BACKEND"] == "local" &&
      ENV["ACTIVE_STORAGE_SERVICE"] == "local"
  end

  # Only canonical keys (StagingStoragePolicy.canonical_key?): File.expand_path
  # would resolve "a/./b", "a//b" or "/a" to another key's file.
  def local_path_for(key)
    raise InvalidKeyError, "Invalid storage key" unless StagingStoragePolicy.canonical_key?(key)

    root = File.expand_path(local_storage_root.to_s)
    candidate = File.expand_path(key.to_s, root)
    return Pathname(candidate) if candidate == root || candidate.start_with?("#{root}#{File::SEPARATOR}")

    raise InvalidKeyError, "Invalid storage key"
  end

  def upload_locally(key, data)
    path = local_path_for(key)
    FileUtils.mkdir_p(path.dirname)
    if data.respond_to?(:read)
      rewindable_upload_body(data)
      File.open(path, "wb") { |file| IO.copy_stream(data, file) }
    else
      File.binwrite(path, data)
    end
    "local-r2://#{key}"
  rescue InvalidKeyError => e
    raise UploadError, e.message
  rescue StandardError => e
    Rails.logger.error("Local R2 upload failed: #{e.message}")
    raise UploadError, "File upload failed. Please try again."
  end

  def upload_locally_immutable(key, data)
    path = local_path_for(key)
    FileUtils.mkdir_p(path.dirname)
    flags = File::WRONLY | File::CREAT | File::EXCL
    File.open(path, flags) do |file|
      file.binmode
      if data.respond_to?(:read)
        rewindable_upload_body(data)
        IO.copy_stream(data, file)
      else
        file.write(data)
      end
    end
    key
  rescue Errno::EEXIST
    raise ObjectAlreadyExistsError, "Storage object already exists"
  rescue InvalidKeyError => e
    raise UploadError, e.message
  rescue StandardError => e
    Rails.logger.error("Local R2 immutable upload failed: #{e.message}")
    raise UploadError, "File upload failed. Please try again."
  end

  def download_locally(key)
    path = local_path_for(key)
    return nil unless File.exist?(path)

    File.binread(path)
  rescue InvalidKeyError => e
    raise DownloadError, e.message
  rescue StandardError => e
    Rails.logger.error("Local R2 download failed: #{e.message}")
    raise DownloadError, "File download failed. Please try again."
  end

  def download_locally_with_limit(key, max_bytes:)
    path = local_path_for(key)
    return nil unless File.exist?(path)
    raise DownloadError, "Object exceeds #{max_bytes} byte download limit" if File.size(path) > max_bytes

    File.binread(path)
  rescue InvalidKeyError => e
    raise DownloadError, e.message
  rescue DownloadError
    raise
  rescue StandardError => e
    Rails.logger.error("Local R2 limited download failed: #{e.message}")
    raise DownloadError, "File download failed. Please try again."
  end

  def delete_locally(key)
    path = local_path_for(key)
    File.delete(path) if File.exist?(path)
  rescue InvalidKeyError => e
    raise UploadError, e.message
  rescue StandardError => e
    Rails.logger.error("Local R2 delete failed: #{e.message}")
    raise UploadError, "File removal failed. Please try again."
  end

  def rewindable_upload_body(data)
    data.rewind if data.respond_to?(:rewind)
    data
  end
end
