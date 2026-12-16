# frozen_string_literal: true

namespace :timekeeping_retirement do
  desc "Rehearse detached AIRE connections on an isolated copy (COMPANY_ID)"
  task verify_legacy_connections: :environment do
    verifier = Timekeeping::Retirement::LegacyConnectionsVerifier
    abort "Isolated rehearsal required" if verifier.containment_problem
    id = ENV["COMPANY_ID"].to_s
    abort "Set a positive COMPANY_ID" unless TenantScope::POSITIVE_ID.match?(id) && id.to_i <= 2**63 - 1

    config = ActiveRecord::Base.connection_db_config.configuration_hash
    $stderr.puts "DB target (#{Rails.env}) #{[ config[:database], config[:host] || 'local socket', config[:port] ].compact.join(' ')}"
    report = Rails.logger.silence(Logger::FATAL) do
      company = TenantScope.with_company(id) { Company.find_by(id: id) }
      abort "Company not found" unless company

      verifier.new(company: company).verify
    end
    puts JSON.generate(report)
    abort "Legacy connection evidence failed or is incomplete" unless report.fetch("passed")
  end
end
