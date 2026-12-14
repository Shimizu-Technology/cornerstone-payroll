# frozen_string_literal: true

# Statement and late legacy work continuity across the AIRE cutover (p4.02,
# #893). See docs/runbooks/AIRE_CUTOVER_CONTINUITY.md. The reads never write.
# The rehearsals write inside a savepoint that is always rolled back, and run
# only in an isolated rehearsal or staging environment. The output carries
# IDs, codes, counts and a digest, never a name, address or amount, and no
# error message repeats what the operator typed.
module TimekeepingCutoverContinuityTask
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

    company = TenantScope.as_system(reason: "Resolve company for cutover continuity task") { Company.find_by(id: ENV["COMPANY_ID"].to_i) }
    abort "Company not found" unless company
    if ENV["EXPECTED_COMPANY_NAME"].present? && ENV["EXPECTED_COMPANY_NAME"] != company.name
      abort "EXPECTED_COMPANY_NAME does not match the company"
    end
    company
  end

  def native_effective_on!
    abort "Set NATIVE_EFFECTIVE_ON=YYYY-MM-DD" if ENV["NATIVE_EFFECTIVE_ON"].blank?

    Date.iso8601(ENV.fetch("NATIVE_EFFECTIVE_ON"))
  rescue Date::Error
    abort "NATIVE_EFFECTIVE_ON must be a date like 2026-12-21"
  end

  # The verifier and the guard open their own company scope where they need
  # one, so the public link path can resolve outside it as a real request does.
  def report(company, native_effective_on)
    verifier = Timekeeping::Cutover::StatementContinuityVerifier
    statements = verifier.new(company: company, native_effective_on: native_effective_on).verify
    late_work = Timekeeping::Cutover::LegacyContinuityGuard.new(company: company, native_effective_on: native_effective_on).rehearse
    failed = statements.fetch("summary").fetch("fail").positive? || late_work.fetch("checks").any? { |check| !check.fetch("passed") }
    combined = {
      "contract" => "timekeeping_cutover_continuity.v1",
      "company_id" => company.id,
      "native_effective_on" => native_effective_on.iso8601,
      "statement_continuity" => statements,
      "late_legacy_work" => late_work,
      "failed" => failed,
      "incomplete" => statements.fetch("incomplete") || late_work.fetch("incomplete"),
      "passed" => statements.fetch("passed") && late_work.fetch("passed")
    }
    combined.merge("digest_sha256" => verifier.digest(combined))
  end
end

namespace :timekeeping_cutover do
  desc "Verify statement and late legacy work continuity: COMPANY_ID NATIVE_EFFECTIVE_ON=YYYY-MM-DD [EXPECTED_COMPANY_NAME]"
  task verify_continuity: :environment do
    TimekeepingCutoverContinuityTask.print_target
    native_effective_on = TimekeepingCutoverContinuityTask.native_effective_on!
    company = TimekeepingCutoverContinuityTask.company!

    combined = TimekeepingCutoverContinuityTask.report(company, native_effective_on)
    puts JSON.pretty_generate(combined)
    abort "FAILED: a continuity check failed (digest #{combined.fetch('digest_sha256')})" if combined.fetch("failed")
    if combined.fetch("incomplete")
      skipped = combined.dig("statement_continuity", "incomplete_checks")
      abort "INCOMPLETE: mandatory checks did not run or had nothing to check (#{skipped.join(', ')}); " \
            "the late legacy work rehearsal ran: #{!combined.dig('late_legacy_work', 'not_run')}. This is not a pass."
    end

    warn "OK: every mandatory check passed with evidence. Digest #{combined.fetch('digest_sha256')}"
  end
end
