# frozen_string_literal: true

require "aws-sdk-s3"

# Copies clean Tax vault files to a dedicated Tax backup target (#973),
# separate from Payroll's StorageBackupService and its bucket, in its own
# configurable region (TAX_BACKUP_S3_BUCKET, TAX_BACKUP_S3_REGION,
# TAX_BACKUP_S3_ACCESS_KEY_ID, TAX_BACKUP_S3_SECRET_ACCESS_KEY, optional
# TAX_BACKUP_S3_ENDPOINT).
#
# - Only clean, undeleted documents with a vault key are enumerated, so
#   nothing in quarantine is ever backed up.
# - Enumeration is keyset-batched (id > last_id ORDER BY id LIMIT n), never
#   OFFSET or a full-table load, so it scales to any volume; a run stops at
#   max_objects copies and returns last_id for the next run to resume from.
# - Each batch is read in its own audited TenantScope.as_tax_system entry and
#   no database connection is held during object I/O.
# - Write-only on the backup target (never deletes); an object whose sha256
#   metadata already matches is skipped.
class TaxDocumentBackupService
  DEFAULT_BATCH_SIZE = 200
  MAX_BATCH_SIZE = 1_000
  DEFAULT_MAX_OBJECTS = 2_000
  REQUIRED_ENV = %w[TAX_BACKUP_S3_BUCKET TAX_BACKUP_S3_REGION TAX_BACKUP_S3_ACCESS_KEY_ID TAX_BACKUP_S3_SECRET_ACCESS_KEY].freeze
  CONFIG_ENV = (REQUIRED_ENV + %w[TAX_BACKUP_S3_ENDPOINT]).freeze
  BATCH_COLUMNS = %i[id organization_id storage_key checksum_sha256 content_type].freeze

  Item = Data.define(*BATCH_COLUMNS)
  Result = Data.define(:status, :reason, :copied_count, :skipped_count, :failed_count, :last_id, :truncated)

  # The next batch of clean vault documents after after_id, in id order.
  def self.clean_batch(after_id:, limit:)
    limit = Integer(limit).clamp(1, MAX_BATCH_SIZE)
    TenantScope.as_tax_system(reason: "Enumerate clean Tax vault documents for backup", actor: name,
      action: "tax_document_backup_batch", metadata: { after_id: Integer(after_id), limit: limit }) do
      TaxReturnDocument.live.where(scan_status: TaxReturnDocument::DOWNLOADABLE_STATUS).where.not(storage_key: nil)
        .where(TaxReturnDocument.arel_table[:id].gt(Integer(after_id))).order(:id).limit(limit)
        .pluck(*BATCH_COLUMNS).map { |row| Item.new(*row) }
    end
  end

  def self.configured_any?(env: ENV)
    CONFIG_ENV.any? { |name| env[name].to_s.strip.present? }
  end

  def self.configuration_failure(env: ENV)
    missing = REQUIRED_ENV.reject { |name| env[name].to_s.strip.present? }
    return "Tax document backup isn't configured: #{missing.join(', ')}" if missing.any?

    backup = env["TAX_BACKUP_S3_BUCKET"].to_s.strip
    others = [ env["TAX_DOCUMENTS_BUCKET"], env["TAX_QUARANTINE_BUCKET"], env["UPLOAD_SCAN_BUCKET"],
      env["BACKUP_S3_BUCKET"], env["R2_BUCKET_NAME"], env["R2_BUCKET"] ].map { |name| name.to_s.strip }.compact_blank
    return "Tax document backup must use its own bucket" if others.include?(backup)

    nil
  end

  def initialize(env: ENV, storage: nil, backup_client: nil, batch_size: DEFAULT_BATCH_SIZE, max_objects: DEFAULT_MAX_OBJECTS)
    @env = env
    @storage = storage
    @backup_client = backup_client
    @batch_size = Integer(batch_size).clamp(1, MAX_BATCH_SIZE)
    @max_objects = [ Integer(max_objects), 1 ].max
  end

  def call(after_id: 0)
    cursor = Integer(after_id)
    if contained_environment?
      return result("skipped", "contained_environment", cursor)
    elsif (failure = self.class.configuration_failure(env: @env) || TaxDocumentStorage.configuration_failure(env: @env))
      PayrollTelemetry.log(:info, "tax_document_backup.skipped", reason: "unconfigured", detail: failure)
      return result("skipped", "unconfigured", cursor)
    end

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    counts = { copied: 0, skipped: 0, failed: 0 }
    truncated = false
    loop do
      batch = self.class.clean_batch(after_id: cursor, limit: @batch_size)
      break if batch.empty?

      batch.each do |item|
        if counts[:copied] >= @max_objects
          truncated = true
          break
        end

        counts[copy(item)] += 1
        cursor = item.id
      end
      break if truncated || batch.size < @batch_size
    end

    status = counts[:failed].positive? ? "failed" : (truncated ? "partial" : "succeeded")
    PayrollTelemetry.log(status == "succeeded" ? :info : :warn, "tax_document_backup.completed", status: status,
      last_id: cursor, **counts)
    Result.new(status: status, reason: (truncated ? "max_objects_reached" : nil), copied_count: counts[:copied],
      skipped_count: counts[:skipped], failed_count: counts[:failed], last_id: cursor, truncated: truncated)
  end

  private

  def copy(item)
    return :skipped if backed_up?(item)

    storage.with_tempfile(item.storage_key, prefix: TaxDocumentStorage::VAULT_PREFIX) do |file|
      return :failed unless TaxDocumentStorage.sha256_io(file) == item.checksum_sha256

      backup_client.put_object(bucket: backup_bucket, key: item.storage_key, body: file, content_type: item.content_type,
        metadata: { "sha256" => item.checksum_sha256 })
    end
    :copied
  rescue StandardError => error
    PayrollTelemetry.log(:warn, "tax_document_backup.copy_failed", tax_return_document_id: item.id,
      organization_id: item.organization_id, error_class: error.class.name)
    :failed
  end

  def backed_up?(item)
    head = backup_client.head_object(bucket: backup_bucket, key: item.storage_key)
    head.metadata.to_h["sha256"] == item.checksum_sha256
  rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
    false
  end

  def contained_environment?
    (StagingOutboundPolicy.staging?(@env) || LocalDeployment.local?(@env) ||
      %w[staging local].include?(@env["DEPLOYMENT_ENV"].to_s)) && @env["TAX_BACKUP_ALLOW_NON_PRODUCTION"] != "true"
  end

  def result(status, reason, cursor)
    Result.new(status: status, reason: reason, copied_count: 0, skipped_count: 0, failed_count: 0, last_id: cursor,
      truncated: false)
  end

  def storage
    @storage ||= TaxDocumentStorage.new(env: @env)
  end

  def backup_bucket
    @env.fetch("TAX_BACKUP_S3_BUCKET").to_s.strip
  end

  def backup_client
    @backup_client ||= begin
      options = {
        access_key_id: @env.fetch("TAX_BACKUP_S3_ACCESS_KEY_ID"), secret_access_key: @env.fetch("TAX_BACKUP_S3_SECRET_ACCESS_KEY"),
        region: @env.fetch("TAX_BACKUP_S3_REGION")
      }
      endpoint = @env["TAX_BACKUP_S3_ENDPOINT"].to_s.strip
      options.merge!(endpoint: endpoint, force_path_style: true) if endpoint.present?
      Aws::S3::Client.new(**options)
    end
  end
end
