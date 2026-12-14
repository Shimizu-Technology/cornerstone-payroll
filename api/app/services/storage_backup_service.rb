# frozen_string_literal: true

require "aws-sdk-s3"
require "tempfile"

# Copies objects from the primary Cloudflare R2 bucket to a separate
# provider-neutral S3 backup bucket (e.g., AWS S3 with versioning, Object Lock,
# and bucket-default SSE-S3) using independent credentials.
#
# Safety guarantees:
# - No-op when backup or primary credentials are not configured (logs once).
# - Refuses staging and local deployments unless explicitly opted in, and
#   respects StagingOutboundPolicy.
# - Read-only on the primary bucket (list_objects_v2 and get_object only).
# - Append/new-version-only on the backup bucket (never calls delete_object).
# - Streams each object through a temporary file so large objects are never
#   loaded fully into Ruby memory.
# - Releases any active ActiveRecord connection before starting S3 I/O.
# - Never copies Tax Documents Vault keys (tax_quarantine/, tax_vault/), even
#   if a Tax bucket were misconfigured as the primary: quarantined files stay
#   out of immutable backups and Tax files back up only to their own target
#   (TaxDocumentBackupService).
class StorageBackupService
  DEFAULT_MAX_OBJECTS = 500
  DEFAULT_MAX_BYTES = 2 * 1024 * 1024 * 1024 # 2 GiB
  DEFAULT_MAX_DURATION_SECONDS = 25 * 60 # 25 minutes
  DEFAULT_MAX_OBJECT_BYTES = 500 * 1024 * 1024 # 500 MiB
  MAX_ERROR_SAMPLES = 5

  class ObjectTooLargeError < StandardError; end

  Result = Data.define(
    :status,
    :reason,
    :source_bucket,
    :backup_bucket,
    :scanned_count,
    :copied_count,
    :skipped_count,
    :failed_count,
    :bytes_copied,
    :duration_ms,
    :truncated,
    :error_summary,
    :run_id
  )

  def initialize(
    env: ENV,
    primary_client: nil,
    backup_client: nil,
    max_objects: nil,
    max_bytes: nil,
    max_duration_seconds: nil,
    max_object_bytes: nil,
    clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
    now: -> { Time.current }
  )
    @env = env
    @primary_client = primary_client
    @backup_client = backup_client
    @max_objects = positive_integer(max_objects || env["BACKUP_S3_MAX_OBJECTS"], DEFAULT_MAX_OBJECTS)
    @max_bytes = positive_integer(max_bytes || env["BACKUP_S3_MAX_BYTES"], DEFAULT_MAX_BYTES)
    @max_duration_seconds = positive_integer(max_duration_seconds || env["BACKUP_S3_MAX_DURATION_SECONDS"], DEFAULT_MAX_DURATION_SECONDS)
    @max_object_bytes = positive_integer(max_object_bytes || env["BACKUP_S3_MAX_OBJECT_BYTES"], DEFAULT_MAX_OBJECT_BYTES)
    @clock = clock
    @now = now
  end

  def call
    started_at = @now.call
    started_mono = @clock.call

    if contained_environment?
      PayrollTelemetry.log(:info, "storage_backup.skipped",
        reason: "contained_environment",
        deployment_env: @env["DEPLOYMENT_ENV"])
      return build_result(status: "skipped", reason: "contained_environment")
    end

    StagingOutboundPolicy.validate_storage!(env: @env) if StagingOutboundPolicy.staging?(@env)

    missing = missing_configuration
    if missing.any?
      PayrollTelemetry.log(:info, "storage_backup.skipped",
        reason: "unconfigured",
        missing: missing)
      return build_result(status: "skipped", reason: "unconfigured")
    end

    if same_destination_as_source?
      summary = "Backup bucket and endpoint match primary bucket; refusing to write"
      PayrollTelemetry.log(:error, "storage_backup.refused", reason: "same_bucket_refused")
      return finalize_run(
        started_at: started_at,
        started_mono: started_mono,
        status: "failed",
        reason: "same_bucket_refused",
        error_summary: summary
      )
    end

    release_db_connections!
    execute_sync(started_at: started_at, started_mono: started_mono)
  end

  private

  def contained_environment?
    deployment = @env["DEPLOYMENT_ENV"].to_s
    (StagingOutboundPolicy.staging?(@env) || LocalDeployment.local?(@env) || %w[staging local].include?(deployment)) &&
      @env["BACKUP_S3_ALLOW_NON_PRODUCTION"] != "true"
  end

  def missing_configuration
    missing = []
    missing << "BACKUP_S3_BUCKET" if backup_bucket.empty?
    missing << "BACKUP_S3_REGION" if backup_region.empty?
    missing << "BACKUP_S3_ACCESS_KEY_ID" if backup_access_key_id.empty?
    missing << "BACKUP_S3_SECRET_ACCESS_KEY" if backup_secret_access_key.empty?
    missing << "R2_BUCKET_NAME" if primary_bucket.empty?
    missing << "R2_ACCESS_KEY_ID" if primary_access_key_id.empty?
    missing << "R2_SECRET_ACCESS_KEY" if primary_secret_access_key.empty?
    missing << "R2_ENDPOINT" if primary_endpoint.empty?
    missing
  end

  def same_destination_as_source?
    return false if backup_endpoint.empty?

    primary_bucket == backup_bucket &&
      normalize_endpoint(primary_endpoint) == normalize_endpoint(backup_endpoint)
  end

  def execute_sync(started_at:, started_mono:)
    counts = { scanned: 0, copied: 0, skipped: 0, failed: 0, bytes_copied: 0 }
    truncated = false
    halt_reason = nil
    error_samples = []

    backup_index = build_backup_index(started_mono: started_mono)
    if backup_index.nil?
      truncated = true
      halt_reason = "max_duration_reached"
    else
      continuation_token = nil
      loop do
        if elapsed_seconds(started_mono) >= @max_duration_seconds
          truncated = true
          halt_reason = "max_duration_reached"
          break
        end

        page = list_primary_page(continuation_token)
        Array(page.contents).each do |object|
          next if TaxDocumentStorage.prefixed?(object.key)

          counts[:scanned] += 1

          unless needs_copy?(object, backup_index)
            counts[:skipped] += 1
            next
          end

          if counts[:copied] >= @max_objects
            truncated = true
            halt_reason = "max_objects_reached"
            break
          end

          if elapsed_seconds(started_mono) >= @max_duration_seconds
            truncated = true
            halt_reason = "max_duration_reached"
            break
          end

          object_size = object.size.to_i
          if object_size > @max_object_bytes
            counts[:failed] += 1
            record_error_sample(error_samples, ObjectTooLargeError.new("Object exceeds #{@max_object_bytes} byte limit"))
            next
          end

          if (counts[:bytes_copied] + object_size) > @max_bytes
            truncated = true
            halt_reason = "max_bytes_reached"
            break
          end

          copied_bytes = stream_copy_object(object, byte_limit: [ @max_object_bytes, @max_bytes - counts[:bytes_copied] ].min)
          counts[:copied] += 1
          counts[:bytes_copied] += copied_bytes
          backup_index[object.key] = { size: copied_bytes, etag: normalize_etag(object.etag) }
        rescue StandardError => e
          counts[:failed] += 1
          record_error_sample(error_samples, e)
        end

        break if truncated || !page.is_truncated

        continuation_token = page.next_continuation_token
        break if continuation_token.to_s.empty?
      end
    end

    status = if counts[:failed].positive?
      "failed"
    elsif truncated
      "partial"
    else
      "succeeded"
    end

    finalize_run(
      started_at: started_at,
      started_mono: started_mono,
      status: status,
      reason: halt_reason,
      counts: counts,
      truncated: truncated,
      error_summary: error_samples.empty? ? nil : error_samples.join("; ")
    )
  rescue StandardError => e
    summary = format_error(e)
    result = finalize_run(
      started_at: started_at,
      started_mono: started_mono,
      status: "failed",
      reason: "sync_error",
      counts: counts,
      truncated: truncated,
      error_summary: summary
    )
    Rails.error.report(e, handled: true, severity: :error, context: { job_class: "StorageBackupJob" })
    result
  end

  def build_backup_index(started_mono:)
    index = {}
    continuation_token = nil

    loop do
      return nil if elapsed_seconds(started_mono) >= @max_duration_seconds

      page = backup_client.list_objects_v2(
        bucket: backup_bucket,
        continuation_token: continuation_token
      )
      Array(page.contents).each do |object|
        index[object.key] = {
          size: object.size.to_i,
          etag: normalize_etag(object.etag)
        }
      end

      break unless page.is_truncated

      continuation_token = page.next_continuation_token
      break if continuation_token.to_s.empty?
    end

    index
  end

  def list_primary_page(continuation_token)
    primary_client.list_objects_v2(
      bucket: primary_bucket,
      continuation_token: continuation_token
    )
  end

  def needs_copy?(source_object, backup_index)
    existing = backup_index[source_object.key]
    return true if existing.nil?
    return true if existing[:size] != source_object.size.to_i

    source_etag = normalize_etag(source_object.etag)
    return false if !source_etag.empty? && existing[:etag] == source_etag

    if source_etag.include?("-") || existing[:etag].include?("-")
      return !multipart_source_etag_matches?(source_object.key, source_object.size.to_i, source_etag)
    end

    true
  end

  def multipart_source_etag_matches?(key, expected_size, source_etag)
    head = backup_client.head_object(bucket: backup_bucket, key: key)
    head.content_length.to_i == expected_size &&
      normalize_etag(head.metadata&.dig("source-etag")) == source_etag
  rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
    false
  end

  def stream_copy_object(source_object, byte_limit: @max_object_bytes)
    source_etag = normalize_etag(source_object.etag)
    get_params = { bucket: primary_bucket, key: source_object.key }
    # Bind the download to the listed version, so a replacement between LIST
    # and GET fails (and retries next run) instead of storing new bytes under
    # the old source-etag.
    get_params[:if_match] = source_object.etag if source_object.etag.present?

    Tempfile.create([ "storage-backup-", ".bin" ], binmode: true) do |tempfile|
      written = 0
      chunked = false

      response = primary_client.get_object(**get_params) do |chunk|
        chunked = true
        written += chunk.bytesize
        if written > byte_limit
          raise ObjectTooLargeError, "Streamed object exceeds #{byte_limit} byte limit"
        end
        tempfile.write(chunk)
      end

      if !chunked && response.respond_to?(:body) && response.body.respond_to?(:read)
        while (chunk = response.body.read(65_536))
          written += chunk.bytesize
          if written > byte_limit
            raise ObjectTooLargeError, "Streamed object exceeds #{byte_limit} byte limit"
          end
          tempfile.write(chunk)
        end
      end

      tempfile.flush
      tempfile.rewind

      content_type = response.respond_to?(:content_type) && response.content_type.present? ? response.content_type : "application/octet-stream"
      put_params = {
        bucket: backup_bucket,
        key: source_object.key,
        body: tempfile,
        content_type: content_type
      }
      put_params[:metadata] = { "source-etag" => source_etag } unless source_etag.empty?

      backup_client.put_object(**put_params)
      tempfile.size
    end
  end

  def finalize_run(started_at:, started_mono:, status:, reason:, counts: nil, truncated: false, error_summary: nil)
    counts ||= { scanned: 0, copied: 0, skipped: 0, failed: 0, bytes_copied: 0 }
    finished_at = @now.call
    duration_ms = [ (elapsed_seconds(started_mono) * 1000).round, 0 ].max

    run = persist_run(
      started_at: started_at,
      finished_at: finished_at,
      status: status,
      source_bucket: primary_bucket,
      backup_bucket: backup_bucket,
      scanned_count: counts[:scanned],
      copied_count: counts[:copied],
      skipped_count: counts[:skipped],
      failed_count: counts[:failed],
      bytes_copied: counts[:bytes_copied],
      duration_ms: duration_ms,
      truncated: truncated,
      reason: reason,
      error_summary: error_summary
    )

    log_level = status == "succeeded" ? :info : :warn
    PayrollTelemetry.log(
      log_level,
      "storage_backup.completed",
      run_id: run&.id,
      status: status,
      reason: reason,
      source_bucket: primary_bucket,
      backup_bucket: backup_bucket,
      scanned_count: counts[:scanned],
      copied_count: counts[:copied],
      skipped_count: counts[:skipped],
      failed_count: counts[:failed],
      bytes_copied: counts[:bytes_copied],
      duration_ms: duration_ms,
      truncated: truncated
    )

    build_result(
      status: status,
      reason: reason,
      source_bucket: primary_bucket,
      backup_bucket: backup_bucket,
      scanned_count: counts[:scanned],
      copied_count: counts[:copied],
      skipped_count: counts[:skipped],
      failed_count: counts[:failed],
      bytes_copied: counts[:bytes_copied],
      duration_ms: duration_ms,
      truncated: truncated,
      error_summary: error_summary,
      run_id: run&.id
    )
  end

  def persist_run(attributes)
    ActiveRecord::Base.connection_pool.with_connection do
      StorageBackupRun.create!(attributes)
    end
  rescue StandardError => e
    Rails.logger.error("[StorageBackup] Could not persist StorageBackupRun: #{e.class}")
    nil
  end

  def release_db_connections!
    pool = ActiveRecord::Base.connection_pool
    active = pool.active_connection
    pool.release_connection if active && active.open_transactions.zero?
  end

  def primary_client
    @primary_client ||= Aws::S3::Client.new(
      access_key_id: primary_access_key_id,
      secret_access_key: primary_secret_access_key,
      endpoint: primary_endpoint,
      region: "auto",
      force_path_style: true
    )
  end

  def backup_client
    @backup_client ||= begin
      options = {
        access_key_id: backup_access_key_id,
        secret_access_key: backup_secret_access_key,
        region: backup_region
      }
      unless backup_endpoint.empty?
        options[:endpoint] = backup_endpoint
        options[:force_path_style] = true
      end
      Aws::S3::Client.new(**options)
    end
  end

  def primary_bucket
    (@env["R2_BUCKET_NAME"].presence || @env["R2_BUCKET"].presence).to_s.strip
  end

  def primary_access_key_id
    @env["R2_ACCESS_KEY_ID"].to_s.strip
  end

  def primary_secret_access_key
    @env["R2_SECRET_ACCESS_KEY"].to_s.strip
  end

  def primary_endpoint
    explicit = @env["R2_ENDPOINT"].to_s.strip
    return explicit unless explicit.empty?

    account_id = @env["R2_ACCOUNT_ID"].to_s.strip
    account_id.empty? ? "" : "https://#{account_id}.r2.cloudflarestorage.com"
  end

  def backup_bucket
    @env["BACKUP_S3_BUCKET"].to_s.strip
  end

  def backup_region
    @env["BACKUP_S3_REGION"].to_s.strip
  end

  def backup_access_key_id
    @env["BACKUP_S3_ACCESS_KEY_ID"].to_s.strip
  end

  def backup_secret_access_key
    @env["BACKUP_S3_SECRET_ACCESS_KEY"].to_s.strip
  end

  def backup_endpoint
    @env["BACKUP_S3_ENDPOINT"].to_s.strip
  end

  def normalize_endpoint(url)
    url.to_s.strip.downcase.delete_suffix("/")
  end

  def normalize_etag(etag)
    etag.to_s.strip.delete_prefix('"').delete_suffix('"')
  end

  def elapsed_seconds(started_mono)
    @clock.call - started_mono
  end

  def positive_integer(value, fallback)
    parsed = Integer(value.to_s.strip, 10)
    parsed.positive? ? parsed : fallback
  rescue ArgumentError
    fallback
  end

  def record_error_sample(samples, error)
    return if samples.size >= MAX_ERROR_SAMPLES

    samples << format_error(error)
  end

  def format_error(error)
    "#{error.class}: #{ErrorAlertScrubber.scrub(error.message, max_length: 140)}"
  end

  def build_result(
    status:,
    reason: nil,
    source_bucket: nil,
    backup_bucket: nil,
    scanned_count: 0,
    copied_count: 0,
    skipped_count: 0,
    failed_count: 0,
    bytes_copied: 0,
    duration_ms: 0,
    truncated: false,
    error_summary: nil,
    run_id: nil
  )
    Result.new(
      status: status,
      reason: reason,
      source_bucket: source_bucket,
      backup_bucket: backup_bucket,
      scanned_count: scanned_count,
      copied_count: copied_count,
      skipped_count: skipped_count,
      failed_count: failed_count,
      bytes_copied: bytes_copied,
      duration_ms: duration_ms,
      truncated: truncated,
      error_summary: error_summary,
      run_id: run_id
    )
  end
end
