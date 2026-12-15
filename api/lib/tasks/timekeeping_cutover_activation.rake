# frozen_string_literal: true

require "json"

namespace :timekeeping_cutover do
  # Phase 4 slice p4.03 (#894): strictly read-only clock-boundary activation
  # preflight and savepoint-isolated rehearsal.
  #
  # Required ENV:
  #   COMPANY_ID            positive integer company ID
  #   NATIVE_EFFECTIVE_ON   YYYY-MM-DD Guam business date
  #   PAYROLL_SHA           40-char lowercase hex git SHA for cornerstone-payroll
  #   EXTERNAL_SHA          40-char lowercase hex git SHA for aire-services
  #   SHADOW_SHA256         64-char lowercase hex SHA-256 of p3.18 shadow report
  #   SHADOW_REPORT_PATH    path to the p3.18 AireShadowComparator JSON report
  #
  # Optional ENV:
  #   PAYMENT_OWNERS_JSON   JSON object mapping standalone obligation IDs to
  #                         "legacy_last_payroll" or "native_payroll"
  #   REHEARSAL_CLOCK_AT    (`rehearse_boundary` ONLY; explicitly refused on
  #                         `preflight_activation`) ISO-8601 timestamp with UTC
  #                         (Z) or numeric offset on or after NATIVE_EFFECTIVE_ON
  #                         in Pacific/Guam (e.g. 2027-01-01T00:05:00+10:00)
  #
  # Rehearsal safety ENV (`rehearse_boundary`):
  #   CONNECTED_PAYROLL_MODE=paused, PORTAL_EMAIL_NOTIFICATIONS_ENABLED off,
  #   RESEND_API_KEY unset, and never live production (only non-production or a
  #   validated isolated RehearsalDeployment).
  #
  # Logs and database target go to stderr so stdout carries only zero-PII JSON.

  def timekeeping_cutover_print_db_target!
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    target = [
      config[:database],
      config[:host].presence || ENV["PGHOST"].presence || "local socket",
      config[:port] || ENV["PGPORT"]
    ].compact.join(" ")
    warn "[timekeeping_cutover] database_target=#{target}"
  end

  def timekeeping_cutover_build_preflight!(allow_rehearsal_clock: false)
    raw_rehearsal_clock = ENV["REHEARSAL_CLOCK_AT"].to_s.strip
    if !allow_rehearsal_clock && raw_rehearsal_clock.present?
      abort "REHEARSAL_CLOCK_AT is only permitted for timekeeping_cutover:rehearse_boundary and is refused on preflight_activation."
    end

    required = %w[COMPANY_ID NATIVE_EFFECTIVE_ON PAYROLL_SHA EXTERNAL_SHA SHADOW_SHA256 SHADOW_REPORT_PATH]
    missing = required.reject { |name| ENV[name].to_s.strip.present? }
    abort "timekeeping_cutover requires #{missing.join(', ')}" if missing.any?

    company_id = Integer(ENV.fetch("COMPANY_ID").strip, 10, exception: false)
    abort "timekeeping_cutover requires a positive integer COMPANY_ID" unless company_id&.positive?

    report_path = ENV.fetch("SHADOW_REPORT_PATH").strip
    abort "timekeeping_cutover could not read SHADOW_REPORT_PATH" unless File.file?(report_path) && File.readable?(report_path)

    shadow_report = JSON.parse(File.read(report_path))
    abort "SHADOW_REPORT_PATH must contain a JSON object" unless shadow_report.is_a?(Hash)

    company = TenantScope.as_system(reason: "Timekeeping cutover boundary activation preflight") do
      Company.find_by(id: company_id)
    end
    abort "timekeeping_cutover could not find COMPANY_ID=#{company_id}" unless company

    owner_assignments = if ENV["PAYMENT_OWNERS_JSON"].to_s.strip.present?
      parsed = JSON.parse(ENV.fetch("PAYMENT_OWNERS_JSON"))
      abort "PAYMENT_OWNERS_JSON must be a JSON object" unless parsed.is_a?(Hash)

      parsed
    else
      {}
    end

    Timekeeping::Cutover::BoundaryActivationPreflight.new(
      company: company,
      native_effective_on: ENV.fetch("NATIVE_EFFECTIVE_ON").strip,
      payroll_release_sha: ENV.fetch("PAYROLL_SHA").strip,
      external_release_sha: ENV.fetch("EXTERNAL_SHA").strip,
      shadow_report_sha256: ENV.fetch("SHADOW_SHA256").strip,
      shadow_report: shadow_report,
      payment_owner_assignments: owner_assignments,
      env: ENV,
      rehearsal_clock_at: allow_rehearsal_clock && raw_rehearsal_clock.present? ? raw_rehearsal_clock : nil
    )
  rescue JSON::ParserError
    abort "timekeeping_cutover could not parse JSON input"
  rescue SystemCallError
    abort "timekeeping_cutover could not read SHADOW_REPORT_PATH"
  end

  def timekeeping_cutover_with_stderr_logging
    previous_loggers = [ Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger ]
    stderr_logger = ActiveSupport::Logger.new($stderr, level: Rails.logger&.level || :info)
    Rails.logger = ActiveRecord::Base.logger = ActiveJob::Base.logger = stderr_logger
    yield
  ensure
    Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger = previous_loggers
  end

  desc "Run strictly read-only clock-boundary activation preflight (p4.03 / #894); outputs zero-PII JSON"
  task preflight_activation: :environment do
    timekeeping_cutover_with_stderr_logging do
      timekeeping_cutover_print_db_target!
      result = timekeeping_cutover_build_preflight!(allow_rehearsal_clock: false).evaluate
      puts JSON.pretty_generate(result.to_h)
      abort "Clock-boundary activation preflight is NOT ready." unless result.ready?
    rescue Timekeeping::Cutover::BoundaryActivationPreflight::Error,
           Timekeeping::Cutover::ActivationEvidencePacket::Error => error
      abort "Clock-boundary activation preflight refused (#{error.class.name}): #{error.code}"
    end
  end

  desc "Run savepoint-isolated clock-boundary rehearsal and emit sealed ActivationEvidencePacket JSON (p4.03 / #894)"
  task rehearse_boundary: :environment do
    timekeeping_cutover_with_stderr_logging do
      timekeeping_cutover_print_db_target!
      preflight = timekeeping_cutover_build_preflight!(allow_rehearsal_clock: true)
      if preflight.rehearsal_clock_at
        warn "[timekeeping_cutover] rehearsal_clock_mode=simulated_boundary_clock simulated_clock_at_utc=#{preflight.rehearsal_clock_at.utc.iso8601}"
      end
      result = preflight.rehearse_boundary!
      Timekeeping::Cutover::ActivationEvidencePacket.verify!(result.evidence_packet)
      puts JSON.pretty_generate(result.evidence_packet)
      unless result.accepted?
        abort "Clock-boundary rehearsal did not clear all activation gates (live_activation_ready=false)."
      end
    rescue Timekeeping::Cutover::BoundaryActivationPreflight::Error,
           Timekeeping::Cutover::ActivationEvidencePacket::Error => error
      abort "Clock-boundary rehearsal failed (#{error.class.name}): #{error.code}"
    end
  end
end
