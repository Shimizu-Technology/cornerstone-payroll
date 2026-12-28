# frozen_string_literal: true

require "aws-sdk-s3"
require "base64"
require "digest"

class ClientDocumentScanner
  # Standalone AWS GuardDuty Malware Protection for S3 adapter (p2.06b).
  #
  # Flow (async, fail-closed):
  # 1. PutObject into a dedicated transient scan bucket (UPLOAD_SCAN_BUCKET)
  #    with ChecksumSHA256. GuardDuty scans the object asynchronously in our
  #    own AWS account and tags it with GuardDutyMalwareScanStatus.
  # 2. Subsequent poll attempts read GetObjectTagging:
  #      - NO_THREATS_FOUND -> "clean"
  #      - THREATS_FOUND    -> "infected"
  #      - UNSUPPORTED / ACCESS_DENIED / FAILED / unknown -> "error" (never clean)
  #      - no tag yet       -> "pending"
  # 3. Once a terminal verdict lands, the transient scan object is deleted
  #    immediately (best-effort; the bucket's 1-day lifecycle rule is the backstop).
  # 4. Transient AWS/network errors raise ClientDocumentScanner::TransientError
  #    so the scan job keeps the row pending and retries with bounded backoff.
  class GuardDutyAdapter
    REQUIRED_ENV = %w[
      UPLOAD_SCAN_BUCKET
      UPLOAD_SCAN_REGION
      UPLOAD_SCAN_ACCESS_KEY_ID
      UPLOAD_SCAN_SECRET_ACCESS_KEY
    ].freeze
    CONFIG_ENV = (REQUIRED_ENV + %w[UPLOAD_SCAN_ENDPOINT]).freeze
    TAG_KEY = "GuardDutyMalwareScanStatus"
    SCAN_PREFIX = "scan/"
    TAG_STATUS_MAP = {
      "NO_THREATS_FOUND" => "clean",
      "THREATS_FOUND" => "infected",
      "UNSUPPORTED" => "error",
      "ACCESS_DENIED" => "error",
      "FAILED" => "error"
    }.freeze
    OTHER_BUCKET_ENV = %w[
      TAX_DOCUMENTS_BUCKET
      TAX_QUARANTINE_BUCKET
      TAX_BACKUP_S3_BUCKET
      R2_BUCKET_NAME
      R2_BUCKET
      BACKUP_S3_BUCKET
    ].freeze
    TRANSIENT_ERRORS = [
      Aws::S3::Errors::ServiceError,
      Seahorse::Client::NetworkingError,
      Timeout::Error,
      SocketError,
      IOError
    ].freeze

    def self.configured_any?(env: ENV)
      CONFIG_ENV.any? { |name| env[name].to_s.strip.present? }
    end

    # nil when GuardDuty S3 scanning can run, otherwise why not (setting names
    # only, never values).
    def self.configuration_failure(env: ENV)
      return "Remote malware scanning is disabled in staging" if StagingOutboundPolicy.staging?(env)
      return "Remote malware scanning is disabled for DEPLOYMENT_ENV=local" if LocalDeployment.local?(env)

      missing = REQUIRED_ENV.reject { |name| env[name].to_s.strip.present? }
      return "GuardDuty malware scanner isn't configured: #{missing.join(', ')}" if missing.any?

      scan_bucket = env["UPLOAD_SCAN_BUCKET"].to_s.strip
      others = OTHER_BUCKET_ENV.map { |name| env[name].to_s.strip }.compact_blank
      return "UPLOAD_SCAN_BUCKET must be dedicated and never share a storage or backup bucket" if others.include?(scan_bucket)

      nil
    end

    def initialize(env: ENV, client: nil)
      @env = env
      @client = client
    end

    def engine_name
      "guardduty"
    end

    def initial_status
      "pending"
    end

    def allowed?(document:, purpose:)
      document.upload_scan_status == "clean"
    end

    def configuration_failure
      self.class.configuration_failure(env: @env)
    end

    def scan(document:, storage:, force_upload: false)
      failure = configuration_failure
      raise TaxDocumentScanner::Unavailable, failure if failure

      key = scan_key_for(document)
      unless force_upload
        polled = poll_verdict(key, document)
        return polled unless polled == :not_uploaded
      end

      upload_for_scan!(key, document, storage)
      "pending"
    rescue *TRANSIENT_ERRORS => error
      raise ClientDocumentScanner::TransientError, "GuardDuty scan transport error (#{error.class.name})"
    end

    # Best-effort cleanup of the transient scan object (e.g. after timeout exhaustion).
    def cleanup(document)
      return false if configuration_failure.present?

      delete_scan_object(scan_key_for(document), document)
    end

    def scan_key_for(document)
      digest = document_checksum(document)
      table = document.class.table_name
      if document.respond_to?(:organization_id) && document.organization_id.present?
        "#{SCAN_PREFIX}#{table}/org/#{Integer(document.organization_id)}/#{Integer(document.id)}/#{digest}"
      else
        "#{SCAN_PREFIX}#{table}/#{Integer(document.id)}/#{digest}"
      end
    end

    private

    def poll_verdict(key, document)
      response = client.get_object_tagging(bucket: scan_bucket, key: key)
      tag = Array(response.tag_set).find { |entry| entry.key == TAG_KEY }
      raw_value = tag&.value.to_s.strip
      return "pending" if raw_value.empty?

      verdict = TAG_STATUS_MAP.fetch(raw_value, "error")
      PayrollTelemetry.log(:info, "guardduty_scan.verdict",
        table: document.class.table_name,
        document_id: document.id,
        verdict: verdict,
        known_tag: TAG_STATUS_MAP.key?(raw_value))
      delete_scan_object(key, document)
      verdict
    rescue Aws::S3::Errors::NoSuchKey, Aws::S3::Errors::NotFound
      :not_uploaded
    end

    def upload_for_scan!(key, document, storage)
      source_key = Array(document.scan_storage_keys).first
      raise ArgumentError, "Document has no scan storage key" if source_key.blank?

      bytes = storage.download(source_key)
      raise TaxDocumentStorage::StorageError, "Quarantined file is missing" if bytes.nil?

      raw_digest = Digest::SHA256.digest(bytes)
      if document.respond_to?(:checksum_sha256) && document.checksum_sha256.present? &&
          raw_digest.unpack1("H*") != document.checksum_sha256.to_s
        raise TaxDocumentStorage::ChecksumMismatch, "Quarantined file changed after upload"
      end

      client.put_object(
        bucket: scan_bucket,
        key: key,
        body: bytes,
        content_type: document.try(:content_type).presence || "application/octet-stream",
        checksum_sha256: Base64.strict_encode64(raw_digest)
      )
    end

    def delete_scan_object(key, document)
      CertifiedPayroll::RetentionHold.refuse_delete!(key)
      client.delete_object(bucket: scan_bucket, key: key)
      true
    rescue Aws::S3::Errors::NoSuchKey, Aws::S3::Errors::NotFound
      true
    rescue *TRANSIENT_ERRORS => error
      PayrollTelemetry.log(:warn, "guardduty_scan.cleanup_failed",
        table: document.class.table_name,
        document_id: document.id,
        error_class: error.class.name)
      false
    end

    def document_checksum(document)
      checksum = document.try(:checksum_sha256).to_s.strip
      return checksum if checksum.match?(/\A[0-9a-f]{64}\z/)

      Digest::SHA256.hexdigest("#{document.class.table_name}:#{document.id}:#{Array(document.scan_storage_keys).first}")
    end

    def scan_bucket
      @env.fetch("UPLOAD_SCAN_BUCKET").to_s.strip
    end

    def client
      @client ||= begin
        options = {
          access_key_id: @env.fetch("UPLOAD_SCAN_ACCESS_KEY_ID"),
          secret_access_key: @env.fetch("UPLOAD_SCAN_SECRET_ACCESS_KEY"),
          region: @env.fetch("UPLOAD_SCAN_REGION")
        }
        endpoint = @env["UPLOAD_SCAN_ENDPOINT"].to_s.strip
        options.merge!(endpoint: endpoint, force_path_style: true) if endpoint.present?
        Aws::S3::Client.new(**options)
      end
    end
  end
end
