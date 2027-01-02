# frozen_string_literal: true

require "aws-sdk-s3"

# Is there a database copy from the last night in the backup bucket? Lists the
# bucket only: it can't read a copy (they are encrypted to an offline key) and
# never writes or deletes.
class DatabaseBackupFreshness
  PREFIX = "db-nightly/"
  # One missed night, with room for a slow one.
  MAX_AGE = 30.hours
  # Far under a real copy, far over an empty or cut-off one.
  MIN_BYTES = 5_000_000
  REQUIRED_ENV = %w[BACKUP_S3_BUCKET BACKUP_S3_REGION BACKUP_S3_ACCESS_KEY_ID BACKUP_S3_SECRET_ACCESS_KEY].freeze

  class StaleBackupError < StandardError; end

  Result = Data.define(:status, :reason, :latest_at, :latest_bytes)

  def initialize(env: ENV, client: nil, now: Time.current)
    @env = env
    @client = client
    @now = now
  end

  def call
    return skipped("contained_environment") if contained_environment?
    return skipped("unconfigured") if REQUIRED_ENV.any? { |name| @env[name].to_s.strip.empty? }

    latest = latest_copy
    reason = if latest.nil? then "none_found"
    elsif latest.last_modified < @now - MAX_AGE then "too_old"
    elsif latest.size.to_i < MIN_BYTES then "too_small"
    end
    result = Result.new(status: reason ? "stale" : "fresh", reason: reason,
      latest_at: latest&.last_modified, latest_bytes: latest&.size)
    PayrollTelemetry.log(reason ? :error : :info, "database_backup.checked",
      status: result.status, reason: reason, latest_at: result.latest_at&.utc&.iso8601, latest_bytes: result.latest_bytes)
    report(StaleBackupError.new("No good database backup from the last #{MAX_AGE.in_hours.to_i} hours (#{reason})")) if reason
    result
  rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError => e
    report(e)
    Result.new(status: "unknown", reason: "could_not_look", latest_at: nil, latest_bytes: nil)
  end

  private

  def contained_environment?
    StagingOutboundPolicy.staging?(@env) || LocalDeployment.local?(@env) ||
      %w[staging local].include?(@env["DEPLOYMENT_ENV"].to_s)
  end

  # Copies are named by month and time, so the newest month that has any is
  # enough; last month's covers the first day of a new one.
  def latest_copy
    [ @now.utc, @now.utc.prev_month ].each do |month|
      found = month_copies(month).max_by(&:last_modified)
      return found if found
    end
    nil
  end

  def month_copies(month)
    client.list_objects_v2(bucket: @env["BACKUP_S3_BUCKET"], prefix: "#{PREFIX}#{month.strftime("%Y/%m")}/").flat_map(&:contents)
  end

  def client
    @client ||= Aws::S3::Client.new(
      region: @env["BACKUP_S3_REGION"], access_key_id: @env["BACKUP_S3_ACCESS_KEY_ID"],
      secret_access_key: @env["BACKUP_S3_SECRET_ACCESS_KEY"], http_open_timeout: 10, http_read_timeout: 30
    )
  end

  def skipped(reason)
    Result.new(status: "skipped", reason: reason, latest_at: nil, latest_bytes: nil)
  end

  def report(error)
    Rails.error.report(error, handled: true, severity: :error, context: { job_class: "DatabaseBackupFreshnessJob" })
  end
end
