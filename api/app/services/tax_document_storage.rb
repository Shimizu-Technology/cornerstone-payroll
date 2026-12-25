# frozen_string_literal: true

require "aws-sdk-s3"
require "digest"
require "fileutils"
require "tempfile"
require "timeout"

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
  class ObjectTooLarge < StorageError; end
  # A bucket download that ran past with_tempfile's read_timeout. Not a
  # StorageError: the object may be fine, the caller ran out of time.
  class ReadTimedOut < StandardError; end

  QUARANTINE_PREFIX = "tax_quarantine/"
  VAULT_PREFIX = "tax_vault/"
  PREFIXES = [ QUARANTINE_PREFIX, VAULT_PREFIX ].freeze
  # Signed download and preview links: short-lived, and never longer than this.
  URL_TTL = 5.minutes
  MAX_URL_TTL = 15.minutes
  DISPOSITIONS = %w[inline attachment].freeze
  REQUIRED_ENV = %w[TAX_DOCUMENTS_BUCKET TAX_STORAGE_REGION TAX_STORAGE_ACCESS_KEY_ID TAX_STORAGE_SECRET_ACCESS_KEY].freeze
  CONFIG_ENV = (REQUIRED_ENV + %w[TAX_QUARANTINE_BUCKET TAX_STORAGE_ENDPOINT]).freeze
  LOCAL_ROOT = if Rails.env.test? && ENV["TEST_STORAGE_ROOT"].present?
    Pathname(ENV.fetch("TEST_STORAGE_ROOT")).join("local_tax_storage")
  else
    Rails.root.join("tmp", "local_tax_storage", Rails.env)
  end
  CHUNK_BYTES = 64.kilobytes

  # Hands a scanner one document's quarantined bytes, through the same
  # download(key) call R2StorageService offers ClientDocumentScanner adapters.
  # The bytes are read once, capped at the size recorded at upload, and
  # handed over only if their size and SHA-256 still match that upload, so a
  # replaced, grown or other object is never what gets scanned.
  class QuarantineReader
    def initialize(storage, document)
      @storage = storage
      @document = document
    end

    def download(key)
      raise InvalidKeyError, "Not this document's quarantined file" unless key == @document.quarantine_key

      expected = Integer(@document.byte_size)
      @storage.with_tempfile(key, prefix: QUARANTINE_PREFIX, max_bytes: expected) do |file|
        unless file.size == expected && TaxDocumentStorage.sha256_io(file) == @document.checksum_sha256
          raise ChecksumMismatch, "Quarantined file changed after upload"
        end

        file.read
      end
    end
  end

  def self.local?(env = ENV, environment: Rails.env)
    backend = env["TAX_STORAGE_BACKEND"].to_s
    return environment.local? if backend.empty?

    backend == "local" && (environment.local? || %w[staging local].include?(env["DEPLOYMENT_ENV"].to_s))
  end

  def self.configured_any?(env: ENV)
    CONFIG_ENV.any? { |name| env[name].to_s.strip.present? }
  end

  # nil when Tax documents can be stored, otherwise why not (names settings,
  # never values).
  def self.configuration_failure(env: ENV, environment: Rails.env)
    return nil if local?(env, environment: environment)
    return "Staging keeps Tax documents on local disk (TAX_STORAGE_BACKEND=local)" if StagingOutboundPolicy.staging?(env)
    if RehearsalDeployment.rehearsal?(env) && (failure = RehearsalDeployment.storage_failure(env))
      return "Rehearsal Tax document storage refused: #{failure}"
    end

    missing = REQUIRED_ENV.reject { |name| env[name].to_s.strip.present? }
    return "Tax document storage isn't configured: #{missing.join(', ')}" if missing.any?

    payroll = [ env["R2_BUCKET_NAME"], env["R2_BUCKET"], env["BACKUP_S3_BUCKET"] ].map { |name| name.to_s.strip }.compact_blank
    tax = [ env["TAX_DOCUMENTS_BUCKET"], env["TAX_QUARANTINE_BUCKET"] ].map { |name| name.to_s.strip }.compact_blank
    return "Tax document storage must not share Payroll's storage or backup bucket" if payroll.intersect?(tax)

    other_tax = [ env["TAX_BACKUP_S3_BUCKET"], env["UPLOAD_SCAN_BUCKET"] ].map { |name| name.to_s.strip }.compact_blank
    return "Tax document storage must not share the Tax backup or malware scan bucket" if other_tax.intersect?(tax)

    nil
  end

  # org/:organization_id/tax_returns/:tax_return_id/:uuid/:file under prefix,
  # or org/:organization_id/tax_intake/:submission_id/:uuid/:file for a staged
  # public intake upload (#987).
  def self.key_for(prefix, organization_id:, filename:, tax_return_id: nil, tax_intake_submission_id: nil,
                   token: SecureRandom.uuid)
    raise ArgumentError, "Unknown Tax storage prefix" unless PREFIXES.include?(prefix)
    unless tax_return_id.nil? ^ tax_intake_submission_id.nil?
      raise ArgumentError, "A Tax storage key belongs to a return or an intake submission"
    end

    namespace = if tax_return_id
      "tax_returns/#{Integer(tax_return_id)}"
    else
      submission = tax_intake_submission_id.to_s.downcase
      raise ArgumentError, "Invalid intake submission ID" unless submission.match?(TenantScope::UUID)

      "tax_intake/#{submission}"
    end
    "#{prefix}org/#{Integer(organization_id)}/#{namespace}/#{token}/#{storage_filename(filename)}"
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

  def quarantine_reader(document)
    QuarantineReader.new(self, document)
  end

  # Writes an upload into quarantine, refusing to overwrite an existing key.
  def put_quarantine(key, io, content_type:, checksum:)
    write(key, io, prefix: QUARANTINE_PREFIX, content_type: content_type, checksum: checksum)
  end

  # Copies a clean quarantine object into the vault after confirming it still
  # has the size and SHA-256 recorded at upload, so a swapped object is never
  # promoted.
  def promote!(quarantine_key, vault_key, content_type:, checksum:, byte_size:)
    check_key!(vault_key, VAULT_PREFIX)
    with_tempfile(quarantine_key, prefix: QUARANTINE_PREFIX, max_bytes: byte_size) do |file|
      unless file.size == byte_size && sha256(file) == checksum
        raise ChecksumMismatch, "Quarantined file changed after upload"
      end

      file.rewind
      write(vault_key, file, prefix: VAULT_PREFIX, content_type: content_type, checksum: checksum)
    end
    vault_key
  end

  def delete(key)
    # Tax buckets never hold certified payroll files; the shared check keeps it that way.
    CertifiedPayroll::RetentionHold.refuse_delete!(key)
    prefix = PREFIXES.find { |candidate| key.to_s.start_with?(candidate) }
    check_key!(key, prefix)
    return delete_locally(key, prefix) if @local

    client.delete_object(bucket: bucket_for(prefix), key: key)
    true
  rescue Aws::S3::Errors::ServiceError => error
    raise StorageError, "Tax storage delete failed: #{error.class.name}"
  end

  # The object's bytes, at most max_bytes of them, or nil when it's gone.
  def read(key, prefix:, max_bytes: TaxReturnDocument::MAX_BYTES)
    with_tempfile(key, prefix: prefix, max_bytes: max_bytes, &:read)
  rescue StorageError => error
    raise unless error.cause.is_a?(Aws::S3::Errors::NoSuchKey) || error.cause.is_a?(Errno::ENOENT)

    nil
  end

  # Streams the object into a binary Tempfile for the block, stopping as
  # soon as it passes max_bytes (ObjectTooLarge) rather than after it lands.
  # read_timeout (seconds, default none) caps the whole bucket download, not
  # each read as the SDK's http_read_timeout does; past it, ReadTimedOut.
  # The half-written tempfile is discarded and never yielded, and the SDK
  # drops an interrupted connection from its pool rather than reusing it.
  # Only the download is timed, never the caller's block.
  def with_tempfile(key, prefix:, max_bytes: TaxReturnDocument::MAX_BYTES, read_timeout: nil)
    check_key!(key, prefix)
    limit = Integer(max_bytes)
    Tempfile.create([ "tax-document-", ".bin" ], binmode: true) do |file|
      written = 0
      write = lambda do |chunk|
        written += chunk.bytesize
        raise ObjectTooLarge, "Tax storage object exceeds #{limit} bytes" if written > limit

        file.write(chunk)
      end
      if @local
        File.open(local_path(key, prefix), "rb") do |source|
          while (chunk = source.read(CHUNK_BYTES))
            write.call(chunk)
          end
        end
      else
        download = -> { client.get_object(bucket: bucket_for(prefix), key: key) { |chunk| write.call(chunk) } }
        if read_timeout.nil?
          download.call
        else
          raise ReadTimedOut, "Tax storage read ran out of time" unless read_timeout.positive?

          # No custom class: Timeout::ExitException (an Exception) gets past
          # the SDK's own rescues, and comes out here as Timeout::Error.
          begin
            Timeout.timeout(read_timeout) { download.call }
          rescue Timeout::Error
            raise ReadTimedOut, "Tax storage read ran out of time"
          end
        end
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

  # A copy that fails after the exclusive create is removed, so a partial
  # file never stands in for the object.
  def write_locally(key, io, prefix)
    path = local_path(key, prefix)
    FileUtils.mkdir_p(File.dirname(path))
    created = false
    File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::BINARY) do |file|
      created = true
      IO.copy_stream(io, file)
    end
    key
  rescue Errno::EEXIST
    raise StorageError, "Tax storage object already exists"
  rescue StandardError
    FileUtils.rm_f(path) if created
    raise
  end

  def delete_locally(key, prefix)
    path = local_path(key, prefix)
    FileUtils.rm_f(path)
    true
  end
end
