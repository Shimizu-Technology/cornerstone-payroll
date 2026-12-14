# frozen_string_literal: true

# Statement and late legacy work continuity across the AIRE cutover (p4.02,
# #893). See docs/runbooks/AIRE_CUTOVER_CONTINUITY.md. Read-only: the
# rehearsals run in a savepoint that is always rolled back, and the output
# carries IDs, codes, counts and a digest, never a name, address or amount.
module TimekeepingCutoverContinuityTask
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

    company = TenantScope.as_system(reason: "Resolve company for cutover continuity task") { Company.find_by(id: ENV["COMPANY_ID"]) }
    abort "Company #{ENV['COMPANY_ID']} not found" unless company
    if ENV["EXPECTED_COMPANY_NAME"].present? && ENV["EXPECTED_COMPANY_NAME"] != company.name
      abort "Company #{company.id} is not the expected company (EXPECTED_COMPANY_NAME does not match)"
    end
    company
  end

  def native_effective_on!
    abort "Set NATIVE_EFFECTIVE_ON=YYYY-MM-DD" if ENV["NATIVE_EFFECTIVE_ON"].blank?

    Date.iso8601(ENV.fetch("NATIVE_EFFECTIVE_ON"))
  rescue Date::Error
    abort "NATIVE_EFFECTIVE_ON must be a date like 2026-12-21"
  end

  def report(company, native_effective_on)
    verifier = Timekeeping::Cutover::StatementContinuityVerifier
    statements = TenantScope.with_company(company.id) do
      verifier.new(company: company, native_effective_on: native_effective_on).verify
    end
    late_work = TenantScope.with_company(company.id) do
      Timekeeping::Cutover::LegacyContinuityGuard.new(company: company, native_effective_on: native_effective_on).rehearse
    end
    combined = {
      "contract" => "timekeeping_cutover_continuity.v1",
      "company_id" => company.id,
      "native_effective_on" => native_effective_on.iso8601,
      "statement_continuity" => statements,
      "late_legacy_work" => late_work,
      "passed" => statements.fetch("passed") && late_work.fetch("passed")
    }
    combined.merge("digest_sha256" => verifier.digest(combined))
  end
end

namespace :timekeeping_cutover do
  desc "Verify statement and late legacy work continuity, read-only: COMPANY_ID NATIVE_EFFECTIVE_ON=YYYY-MM-DD [EXPECTED_COMPANY_NAME]"
  task verify_continuity: :environment do
    TimekeepingCutoverContinuityTask.print_target
    native_effective_on = TimekeepingCutoverContinuityTask.native_effective_on!
    company = TimekeepingCutoverContinuityTask.company!

    combined = TimekeepingCutoverContinuityTask.report(company, native_effective_on)
    puts JSON.pretty_generate(combined)
    abort "FAILED: cutover continuity checks did not all pass" unless combined.fetch("passed")

    skipped = combined.dig("statement_continuity", "summary", "not_applicable")
    warn "OK: no check failed (#{skipped} did not apply; read the reasons). Digest #{combined.fetch('digest_sha256')}"
  end
end
