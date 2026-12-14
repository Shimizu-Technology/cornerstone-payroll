# frozen_string_literal: true

require "json"

namespace :timekeeping_cutover do
  desc "Strictly read-only Phase 4 verifier for first-native payroll close, spanning-workweek OT, " \
       "approval freshness, and on-time delivery evidence (#896). " \
       "Required: COMPANY_ID, PAY_PERIOD_ID, NATIVE_EFFECTIVE_ON=YYYY-MM-DD. " \
       "Optional: STAGE=close|pre_commit, AS_OF=YYYY-MM-DD, DELIVERY_DEADLINE=YYYY-MM-DD, " \
       "SPANNING_WORKWEEK_EVIDENCE_PATH, LEGACY_ADJUSTMENTS_PATH, DELIVERY_EVIDENCE_PATH"
  task verify_first_native_close: :environment do |task|
    # Print exact DB target unconditionally to stderr BEFORE any ENV read or DB access
    # (never use `warn`, which `ruby -W0` suppresses; zero credentials, zero PII).
    db_config = ActiveRecord::Base.connection_db_config.configuration_hash
    db_target = [
      db_config[:database],
      db_config[:host].presence || ENV["PGHOST"].presence || "local socket",
      db_config[:port] || ENV["PGPORT"]
    ].compact.join(" ")
    $stderr.puts "[#{task.name}] db_target=#{db_target} rails_env=#{Rails.env} read_only=true"
    $stderr.flush

    required = %w[COMPANY_ID PAY_PERIOD_ID NATIVE_EFFECTIVE_ON]
    missing = required.select { |key| ENV[key].to_s.strip.empty? }
    abort "FAIL #{task.name} error_code=missing_required_env missing=#{missing.join(',')}" if missing.any?

    company_id_raw = ENV.fetch("COMPANY_ID").to_s.strip
    pay_period_id_raw = ENV.fetch("PAY_PERIOD_ID").to_s.strip
    unless [ company_id_raw, pay_period_id_raw ].all? { |val| val.match?(/\A[1-9]\d*\z/) }
      abort "FAIL #{task.name} error_code=invalid_id_format"
    end

    company_id = Integer(company_id_raw, 10)
    pay_period_id = Integer(pay_period_id_raw, 10)
    native_effective_on = ENV.fetch("NATIVE_EFFECTIVE_ON").to_s.strip
    stage = ENV["STAGE"].to_s.strip.presence || "close"
    as_of = ENV["AS_OF"].to_s.strip.presence
    delivery_deadline = ENV["DELIVERY_DEADLINE"].to_s.strip.presence

    load_optional_json = lambda do |env_key|
      raw_path = ENV[env_key].to_s.strip
      next nil if raw_path.empty?

      expanded = File.expand_path(raw_path)
      abort "FAIL #{task.name} error_code=evidence_file_not_found env=#{env_key}" unless File.file?(expanded)

      JSON.parse(File.read(expanded))
    rescue JSON::ParserError
      abort "FAIL #{task.name} error_code=invalid_evidence_json env=#{env_key}"
    end

    spanning_evidence = load_optional_json.call("SPANNING_WORKWEEK_EVIDENCE_PATH")
    legacy_adjustments = load_optional_json.call("LEGACY_ADJUSTMENTS_PATH")
    delivery_evidence = load_optional_json.call("DELIVERY_EVIDENCE_PATH")

    # Route Rails loggers to stderr so stdout carries only canonical zero-PII JSON.
    previous_loggers = [ Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger ]
    stderr_logger = ActiveSupport::Logger.new($stderr, level: Rails.logger&.level || :info)
    Rails.logger = ActiveRecord::Base.logger = ActiveJob::Base.logger = stderr_logger

    report = nil
    begin
      company = nil
      TenantScope.as_system(reason: task.name) do
        ActiveRecord::Base.while_preventing_writes do
          company = Company.find_by(id: company_id)
        end
      end
      abort "FAIL #{task.name} error_code=company_not_found company_id=#{company_id}" unless company

      TenantScope.with_company(company.id) do
        pay_period = ActiveRecord::Base.while_preventing_writes do
          PayPeriod.where(company_id: company.id).find_by(id: pay_period_id)
        end
        unless pay_period
          abort "FAIL #{task.name} error_code=pay_period_not_found company_id=#{company.id} pay_period_id=#{pay_period_id}"
        end

        report = Timekeeping::Cutover::FirstNativeCloseVerifier.call(
          company: company,
          pay_period: pay_period,
          native_effective_on: native_effective_on,
          spanning_workweek_evidence: spanning_evidence,
          legacy_adjustments: legacy_adjustments,
          delivery_evidence: delivery_evidence,
          stage: stage,
          as_of: as_of,
          delivery_deadline: delivery_deadline
        )
      end
    ensure
      Rails.logger, ActiveRecord::Base.logger, ActiveJob::Base.logger = previous_loggers
    end

    puts JSON.pretty_generate(report)

    unless report.fetch("passed")
      abort "FAIL #{task.name} error_code=verification_failed " \
            "blockers=#{report.dig('summary', 'blocker_count')} " \
            "codes=#{Array(report.dig('summary', 'blocker_codes')).join(',')} " \
            "report_sha256=#{report.fetch('report_sha256')}"
    end
  rescue ArgumentError, KeyError, ActiveRecord::RangeError => e
    # Never echo raw exception messages that could contain input or PII.
    abort "FAIL #{task.name} error_code=invalid_arguments error_class=#{e.class.name}"
  rescue StandardError => e
    abort "FAIL #{task.name} error_code=verification_error error_class=#{e.class.name}"
  end
end
