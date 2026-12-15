# frozen_string_literal: true

# p4.01 (#892): the dated AIRE -> native handoff inventory and the two-way
# recovery rehearsal. Both tasks are dark and read-only: the services run in a
# read-only transaction that is always rolled back, nothing is sent outward,
# and the JSON on stdout carries ids, dates, codes, counts and totals only.
# The database target and any progress notes go to stderr so stdout stays pure
# JSON. See docs/runbooks/AIRE_CUTOVER_HANDOFF_INVENTORY.md.
module TimekeepingCutoverRake
  module_function

  def arguments!
    missing = %w[COMPANY_ID NATIVE_EFFECTIVE_ON].select { |key| ENV[key].blank? }
    abort "Missing required values: #{missing.join(', ')}" if missing.any?

    [ Integer(ENV.fetch("COMPANY_ID"), 10), Date.iso8601(ENV.fetch("NATIVE_EFFECTIVE_ON")) ]
  rescue ArgumentError, Date::Error
    abort "COMPANY_ID must be a number and NATIVE_EFFECTIVE_ON a date (YYYY-MM-DD)."
  end

  # Names the database this task will read, with no credentials.
  def announce_database_target!
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    target = [ config[:database], config[:host].presence || ENV["PGHOST"].presence || "local socket",
               config[:port] || ENV["PGPORT"] ].compact.join(" ")
    # Not Kernel#warn: RUBYOPT=-W0 silences it, and this line must always print.
    $stderr.puts "Database target: #{target} (env=#{Rails.env}); read-only, rolled back."
    $stderr.flush
  end

  def external_snapshot
    path = ENV["EXTERNAL_SNAPSHOT_FILE"].presence
    return unless path

    JSON.parse(File.read(path))
  rescue Errno::ENOENT, JSON::ParserError, SystemCallError
    abort "EXTERNAL_SNAPSHOT_FILE could not be read as JSON."
  end

  def with_company(task, company_id)
    company = nil
    TenantScope.as_system(reason: task.name) { company = Company.find(company_id) }
    TenantScope.with_company(company.id) { yield company }
  rescue ActiveRecord::RecordNotFound
    abort "No company ##{company_id}."
  end
end

namespace :timekeeping_cutover do
  desc "Print the dated handoff inventory as zero-PII JSON (read-only). " \
       "COMPANY_ID, NATIVE_EFFECTIVE_ON=YYYY-MM-DD, optional EXTERNAL_SNAPSHOT_FILE, FAIL_ON_BLOCKERS=true"
  task inventory: :environment do |task|
    company_id, effective_on = TimekeepingCutoverRake.arguments!
    external = TimekeepingCutoverRake.external_snapshot
    TimekeepingCutoverRake.announce_database_target!

    packet = TimekeepingCutoverRake.with_company(task, company_id) do |company|
      Timekeeping::Cutover::HandoffInventory.new(
        company: company, native_effective_on: effective_on, external_ownership_snapshot: external
      ).call
    end
    puts JSON.pretty_generate(packet)
    if ENV["FAIL_ON_BLOCKERS"] == "true" && !packet.fetch("ready_for_cutover")
      abort "Handoff inventory has #{packet.fetch('blockers').size} blocker(s)."
    end
  end

  desc "Rehearse recovery in both directions in a rolled-back, read-only transaction; exits non-zero on any " \
       "failed check. COMPANY_ID, NATIVE_EFFECTIVE_ON=YYYY-MM-DD; production also needs CONFIRM_ROLLED_BACK_REHEARSAL=true"
  task rehearse_recovery: :environment do |task|
    company_id, effective_on = TimekeepingCutoverRake.arguments!
    if Rails.env.production? && ENV["CONFIRM_ROLLED_BACK_REHEARSAL"] != "true"
      abort "Refusing to run against production without CONFIRM_ROLLED_BACK_REHEARSAL=true. " \
            "The rehearsal cannot write (read-only, rolled back), but it is run deliberately."
    end
    TimekeepingCutoverRake.announce_database_target!

    report = TimekeepingCutoverRake.with_company(task, company_id) do |company|
      Timekeeping::Cutover::RecoveryVerifier.new(
        company: company, native_effective_on: effective_on, rehearsal_only: true
      ).call
    end
    puts JSON.pretty_generate(report)
    unless report.fetch("passed")
      failed = report.fetch("checks").reject { |check| check["passed"] }.pluck("code")
      abort "Recovery rehearsal failed: #{failed.join(', ')}"
    end
  end
end
