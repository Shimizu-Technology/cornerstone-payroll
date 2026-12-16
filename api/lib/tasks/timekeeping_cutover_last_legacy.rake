# frozen_string_literal: true

namespace :timekeeping_cutover do
  desc "Check a frozen AIRE payroll and actual delivery without writing or contacting AIRE"
  task verify_last_legacy_close: :environment do
    verifier = Timekeeping::Cutover::LastLegacyCloseVerifier
    begin
      config = ApplicationRecord.connection_db_config.configuration_hash
      $stderr.puts [ config[:database], config[:host].presence || ENV["PGHOST"].presence || "local socket",
        config[:port] || ENV["PGPORT"] ].compact.join(" ")
      company_id = ENV.fetch("COMPANY_ID")
      period_id = ENV.fetch("PAY_PERIOD_ID")
      boundary = ENV.fetch("NATIVE_EFFECTIVE_ON")
      raise ArgumentError unless [ company_id, period_id ].all? { |id| TenantScope::POSITIVE_ID.match?(id) }
      raise ArgumentError unless boundary.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      report = TenantScope.with_company(company_id) do
        verifier.call(company: Company.find(company_id), pay_period: PayPeriod.find_by!(company_id: company_id, id: period_id),
          native_effective_on: Date.iso8601(boundary),
          remaining_obligations: JSON.parse(ENV.fetch("REMAINING_OBLIGATIONS_JSON", "[]")))
      end
    rescue KeyError, ArgumentError, JSON::ParserError, ActiveRecord::RangeError
      report = verifier.report([ "invalid_input" ])
    rescue ActiveRecord::RecordNotFound
      report = verifier.report([ "period_not_found" ])
    rescue StandardError
      # Database errors and malformed payloads can include personal data.
      report = verifier.report([ "verification_failed" ])
    end
    puts JSON.generate(report)
    exit 1 unless report[:passed]
  end
end
