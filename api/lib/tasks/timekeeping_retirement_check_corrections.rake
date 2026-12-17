# frozen_string_literal: true

# Check corrections on legacy AIRE paychecks with the prior timekeeping
# service detached (p5.04, #901). See
# docs/runbooks/AIRE_RETIREMENT_CHECK_CORRECTIONS.md. The starting inventory
# reads in a read-only transaction. The rehearsal writes inside a savepoint
# that is always rolled back, only in an isolated rehearsal or staging
# environment with RETIREMENT_DETACHED_CHECK_CORRECTIONS_ENABLED=true. The
# output carries IDs, codes, counts, dates and digests, never a name, a
# reference's text or an amount.
module TimekeepingRetirementCheckCorrectionsTask
  module_function

  # The payroll admin the rehearsal acts as: whole-payroll void authority in
  # the company's organization.
  def actor!(company)
    abort "Set ACTOR_ID" if ENV["ACTOR_ID"].blank?
    abort "ACTOR_ID must be a positive whole number" unless TimekeepingRetirementStatementsTask::POSITIVE_ID.match?(ENV["ACTOR_ID"].to_s)

    actor = User.find_by(id: ENV["ACTOR_ID"].to_i, organization_id: company.organization_id)
    abort "Actor not found in the company's organization" unless actor
    actor
  end
end

namespace :timekeeping_retirement do
  desc "Verify check corrections with the prior timekeeping service detached: COMPANY_ID ACTOR_ID [EXPECTED_COMPANY_NAME]"
  task verify_check_corrections: :environment do
    TimekeepingRetirementStatementsTask.print_target
    company = TimekeepingRetirementStatementsTask.company!
    actor = TimekeepingRetirementCheckCorrectionsTask.actor!(company)

    report = Timekeeping::Retirement::CheckCorrectionDetachmentVerifier.new(company: company, actor: actor).verify
    puts JSON.pretty_generate(report)
    digest = report.fetch("digest_sha256")
    abort "FAILED: a check correction check failed (digest #{digest})" if report.fetch("summary").fetch("fail").positive?
    if report.fetch("incomplete")
      abort "INCOMPLETE: mandatory checks did not run or had nothing to check (#{report.fetch('incomplete_checks').join(', ')}). " \
            "This is not a pass. Digest #{digest}"
    end

    warn "OK: every mandatory check passed with evidence. Digest #{digest}"
  end
end
