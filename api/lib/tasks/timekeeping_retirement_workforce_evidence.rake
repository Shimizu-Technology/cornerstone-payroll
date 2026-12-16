# frozen_string_literal: true

# Retained workforce evidence with the prior timekeeping service detached
# (p5.01, #897). See docs/runbooks/AIRE_RETIREMENT_WORKFORCE_EVIDENCE.md. The
# starting inventory reads in a read-only transaction. The rehearsal writes
# inside a savepoint that is always rolled back, and runs only in a
# non-production environment or a validated rehearsal build. The output
# carries IDs, codes, counts and digests, never a payload, a name or an
# amount.
module TimekeepingRetirementWorkforceEvidenceTask
  POSITIVE_ID = /\A[1-9]\d{0,18}\z/

  module_function

  # Names the database this run reads, without a password, before any read.
  def print_target
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    host = config[:host].presence || ENV["PGHOST"].presence || "local socket"
    port = config[:port] || ENV["PGPORT"]
    warn "DB target (#{Rails.env}): #{[ config[:database], host, port ].compact.join(' ')}"
  end

  def company!
    abort "Set COMPANY_ID" if ENV["COMPANY_ID"].blank?
    abort "COMPANY_ID must be a positive whole number" unless POSITIVE_ID.match?(ENV["COMPANY_ID"].to_s)

    company = TenantScope.as_system(reason: "Resolve company for retirement workforce evidence task") { Company.find_by(id: ENV["COMPANY_ID"].to_i) }
    abort "Company not found" unless company
    if ENV["EXPECTED_COMPANY_NAME"].present? && ENV["EXPECTED_COMPANY_NAME"] != company.name
      abort "EXPECTED_COMPANY_NAME does not match the company"
    end
    company
  end
end

namespace :timekeeping_retirement do
  desc "Verify retained workforce evidence restores, is found and stays held with the prior timekeeping service detached: " \
       "COMPANY_ID [EXPECTED_COMPANY_NAME]"
  task verify_workforce_evidence: :environment do
    TimekeepingRetirementWorkforceEvidenceTask.print_target
    company = TimekeepingRetirementWorkforceEvidenceTask.company!

    report = Timekeeping::Retirement::WorkforceEvidenceVerifier.new(company: company).verify
    puts JSON.pretty_generate(report)
    digest = report.fetch("digest_sha256")
    abort "FAILED: a workforce evidence check failed (digest #{digest})" if report.fetch("summary").fetch("fail").positive?
    if report.fetch("incomplete")
      abort "INCOMPLETE: mandatory checks did not run or had nothing to check (#{report.fetch('incomplete_checks').join(', ')}). " \
            "This is not a pass. Digest #{digest}"
    end

    warn "OK: every mandatory check passed with evidence. Digest #{digest}"
  end
end
