# frozen_string_literal: true

require "aws-sdk-s3"
require "digest"
require "fileutils"
require "tempfile"

# Storage for the private Tax Documents Vault (#973), in two targets that
# never share a key namespace:
#
# - Quarantine (tax_quarantine/...): every upload lands here first, pending its
#   malware scan. Nothing here is ever served (signed_url refuses any key
#   outside the vault) or backed up (StorageBackupService skips the Tax
#   prefixes and TaxDocumentBackupService reads only clean vault files).
# - Vault (tax_vault/...): a file moves here only once it scans clean
#   (promote!, which re-checks its SHA-256 on the way).
#
# Both live in a dedicated Tax bucket (TAX_DOCUMENTS_BUCKET, with an optional
# separate TAX_QUARANTINE_BUCKET) in a configurable region
# (TAX_STORAGE_REGION, optional S3-compatible TAX_STORAGE_ENDPOINT) with their
# own credentials, independent of Payroll's R2 bucket and its backup target.
# Development and test keep objects on local disk; staging and a local
# deployment may opt into disk with TAX_STORAGE_BACKEND=local. Anywhere else,
# configuration_failure names what's missing and nothing is stored.
class TaxDocumentStorage
  class ConfigurationError < StandardError; end
  class StorageError < StandardError; end
  class InvalidKeyError < StandardError; end
  class ChecksumMismatch < StorageError; end

  QUARANTINE_PREFIX = "tax_quarantine/"
  VAULT_PREFIX = "tax_vault/"
  PREFIXES = [ QUARANTINE_PREFIX, VAULT_PREFIX ].freeze
  # Signed download and preview links: short-lived, and never longer than this.
  URL_TTL = 5.minutes
  MAX_URL_TTL = 15.minutes
  DISPOSITIONS = %w[inline attachment].freeze
  REQUIRED_ENV = %w[TAX_DOCUMENTS_BUCKET TAX_STORAGE_REGION TAX_STORAGE_ACCESS_KEY_ID TAX_STORAGE_SECRET_ACCESS_KEY].freeze
  LOCAL_ROOT = if Rails.env.test? && ENV["TEST_STORAGE_ROOT"].present?
    Pathname(ENV.fetch("TEST_STORAGE_ROOT")).join("local_tax_storage")
  else
    Rails.root.join("tmp", "local_tax_storage", Rails.env)
  end
  CHUNK_BYTES = 64.kilobytes

  # Hands a scanner only quarantine bytes, through the same download(key)
  # call R2StorageService offers ClientDocumentScanner adapters.
  class QuarantineReader
    def initialize(storage)
      @storage = storage
    end

    def download(key)
      @storage.read(key, prefix: QUARANTINE_PREFIX)
    end
  end

  def self.local?(env = ENV)
    backend = env["TAX_STORAGE_BACKEND"].to_s
    return Rails.env.local? if backend.empty?

    backend == "local" && (Rails.env.local? || %w[staging local].include?(env["DEPLOYMENT_ENV"].to_s))
  end

  # nil when Tax documents can be stored, otherwise why not (names settings,
  # never values).
  def self.configuration_failure(env: ENV)
    return nil if local?(env)
    return "Staging keeps Tax documents on local disk (TAX_STORAGE_BACKEND=local)" if StagingOutboundPolicy.staging?(env)

    missing = REQUIRED_ENV.reject { |name| env[name].to_s.strip.present? }
    return "Tax document storage isn't configured: #{missing.join(', ')}" if missing.any?

    payroll = [ env["R2_BUCKET_NAME"], env["R2_BUCKET"], env["BACKUP_S3_BUCKET"] ].map { |name| name.to_s.strip }.compact_blank
    tax = [ env["TAX_DOCUMENTS_BUCKET"], env["TAX_QUARANTINE_BUCKET"] ].map { |name| name.to_s.strip }.compact_blank
    return "Tax document storage must not share Payroll's storage or backup bucket" if payroll.intersect?(tax)

    nil
  end

  # org/:organization_id/tax_returns/:tax_return_id/:uuid/:file under prefix.
  def self.key_for(prefix, organization_id:, tax_return_id:, filename:, token: SecureRandom.uuid)
    raise ArgumentError, "Unknown Tax storage prefix" unless PREFIXES.include?(prefix)

    "#{prefix}org/#{Integer(organization_id)}/tax_returns/#{Integer(tax_return_id)}/#{token}/#{storage_filename(filename)}"
  end

  def self.storage_filename(filename)
    name = File.basename(filename.to_s).gsub(/[^A-Za-z0-9.\-_]/, "_").sub(/\A\.+/, "_")
    name.presence&.last(120) || "file"
  end

  def self.prefixed?(key)
    PREFIXES.any? { |prefix| key.to_s.start_with?(prefix) }
  end

  def initialize(env: ENV, client: nil)
    failure = self.class.configuration_failure(env: env)
    raise ConfigurationError, failure if failure

    @env = env
    @local = self.class.local?(env)
    @client = client
  end

  def quarantine_reader
    QuarantineReader.new(self)
  end

  # Writes an upload into quarantine, refusing to overwrite an existing key.
  def put_quarantine(key, io, content_type:, checksum:)
    write(key, io, prefix: QUARANTINE_PREFIX, content_type: content_type, checksum: checksum)
  end

  # Copies a clean quarantine object into the vault after confirming it still
  # has the SHA-256 recorded at upload, so a swapped object is never promoted.
  def promote!(quarantine_key, vault_key, content_type:, checksum:)
    check_key!(vault_key, VAULT_PREFIX)
    with_tempfile(quarantine_key, prefix: QUARANTINE_PREFIX) do |file|
      raise ChecksumMismatch, "Quarantined file changed after upload" unless sha256(file) == checksum

      file.rewind
      write(vault_key, file, prefix: VAULT_PREFIX, content_type: content_type, checksum: checksum)
    end
    vault_key
  end

  def delete(key)
    prefix = PREFIXES.find { |candidate| key.to_s.start_with?(candidate) }
    check_key!(key, prefix)
    return delete_locally(key, prefix) if @local

    client.delete_object(bucket: bucket_for(prefix), key: key)
    true
  rescue Aws::S3::Errors::ServiceError => error
    raise StorageError, "Tax storage delete failed: #{error.class.name}"
  end

  # The object's bytes (quarantine reads for a scanner, vault reads for
  # backup), or nil when it's gone.
  def read(key, prefix:)
    with_tempfile(key, prefix: prefix, &:read)
  rescue StorageError => error
    raise unless error.cause.is_a?(Aws::S3::Errors::NoSuchKey) || error.cause.is_a?(Errno::ENOENT)

    nil
  end

  # Streams the object into a binary Tempfile for the block.
  def with_tempfile(key, prefix:)
    check_key!(key, prefix)
    Tempfile.create([ "tax-document-", ".bin" ], binmode: true) do |file|
      if @local
        File.open(local_path(key, prefix), "rb") { |source| IO.copy_stream(source, file) }
      else
        client.get_object(bucket: bucket_for(prefix), key: key) { |chunk| file.write(chunk) }
      end
      file.flush
      file.rewind
      yield file
    end
  rescue Aws::S3::Errors::ServiceError, Errno::ENOENT
    raise StorageError, "Tax storage read failed"
  end

  # A short-lived signed GET for a clean vault object in this organization.
  # Quarantine keys, other organizations' keys and long lifetimes are refused.
  def signed_url(key, organization_id:, filename:, content_type:, disposition: "attachment", expires_in: URL_TTL)
    check_key!(key, VAULT_PREFIX)
    raise InvalidKeyError, "Key outside the organization's vault" unless key.start_with?("#{VAULT_PREFIX}org/#{Integer(organization_id)}/")
    raise ArgumentError, "Unknown disposition" unless DISPOSITIONS.include?(disposition)

    ttl = expires_in.to_i
    raise ArgumentError, "Signed Tax document links last at most #{MAX_URL_TTL.to_i} seconds" unless ttl.between?(1, MAX_URL_TTL.to_i)

    safe_name = self.class.storage_filename(filename)
    return "local-tax-vault://#{key}?expires_in=#{ttl}&disposition=#{disposition}" if @local

    Aws::S3::Presigner.new(client: client).presigned_url(:get_object, bucket: bucket_for(VAULT_PREFIX), key: key,
      expires_in: ttl, response_content_disposition: %(#{disposition}; filename="#{safe_name}"),
      response_content_type: content_type)
  end

  def exists?(key, prefix:)
    check_key!(key, prefix)
    return File.exist?(local_path(key, prefix)) if @local

    client.head_object(bucket: bucket_for(prefix), key: key)
    true
  rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
    false
  end

  def self.sha256_io(io)
    digest = Digest::SHA256.new
    io.rewind
    while (chunk = io.read(CHUNK_BYTES))
      digest.update(chunk)
    end
    io.rewind
    digest.hexdigest
  end

  private

  def sha256(io)
    self.class.sha256_io(io)
  end

  def write(key, io, prefix:, content_type:, checksum:)
    check_key!(key, prefix)
    io.rewind if io.respond_to?(:rewind)
    return write_locally(key, io, prefix) if @local

    client.put_object(bucket: bucket_for(prefix), key: key, body: io, content_type: content_type, if_none_match: "*",
      metadata: { "sha256" => checksum })
    key
  rescue Aws::S3::Errors::PreconditionFailed
    raise StorageError, "Tax storage object already exists"
  rescue Aws::S3::Errors::ServiceError => error
    raise StorageError, "Tax storage write failed: #{error.class.name}"
  end

  def check_key!(key, prefix)
    key = key.to_s
    valid = prefix && key.start_with?(prefix) && key.length <= 1024 && !key.split("/").include?("..") &&
      !key.match?(/[[:cntrl:]\\]/)
    raise InvalidKeyError, "Invalid Tax storage key" unless valid
  end

  def bucket_for(prefix)
    vault = @env.fetch("TAX_DOCUMENTS_BUCKET").to_s.strip
    prefix == QUARANTINE_PREFIX ? @env["TAX_QUARANTINE_BUCKET"].to_s.strip.presence || vault : vault
  end

  def client
    @client ||= begin
      options = {
        access_key_id: @env.fetch("TAX_STORAGE_ACCESS_KEY_ID"), secret_access_key: @env.fetch("TAX_STORAGE_SECRET_ACCESS_KEY"),
        region: @env.fetch("TAX_STORAGE_REGION")
      }
      endpoint = @env["TAX_STORAGE_ENDPOINT"].to_s.strip
      options.merge!(endpoint: endpoint, force_path_style: true) if endpoint.present?
      Aws::S3::Client.new(**options)
    end
  end

  # Each target is its own directory, like its own bucket.
  def local_path(key, prefix)
    root = File.expand_path(LOCAL_ROOT.join(prefix == QUARANTINE_PREFIX ? "quarantine" : "vault").to_s)
    path = File.expand_path(key, root)
    raise InvalidKeyError, "Invalid Tax storage key" unless path.start_with?("#{root}#{File::SEPARATOR}")

    path
  end

  def write_locally(key, io, prefix)
    path = local_path(key, prefix)
    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::BINARY) { |file| IO.copy_stream(io, file) }
    key
  rescue Errno::EEXIST
    raise StorageError, "Tax storage object already exists"
  end

  def delete_locally(key, prefix)
    path = local_path(key, prefix)
    FileUtils.rm_f(path)
    true
  end
end
