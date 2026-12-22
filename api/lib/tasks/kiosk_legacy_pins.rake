# frozen_string_literal: true

# AIRE kiosk PIN carry-over (docs/runbooks/AIRE_KIOSK_PIN_CARRYOVER.md).
# Every task prints counts and line numbers only: never a digest, a lookup
# hash, a PIN or a name.
namespace :kiosk_legacy_pins do
  parse_company_id = lambda do
    company_id = Integer(ENV.fetch("COMPANY_ID", ""), 10, exception: false)
    abort "COMPANY_ID is required." unless company_id&.positive?

    company_id
  end

  parse_actor = lambda do |company_id|
    actor_id = Integer(ENV.fetch("ACTOR_USER_ID", ""), 10, exception: false)
    abort "ACTOR_USER_ID is required (the admin the import and the moved credentials are recorded under)." unless actor_id&.positive?

    actor = User.find_by(id: actor_id) || abort("No user with ACTOR_USER_ID #{actor_id}.")
    abort "ACTOR_USER_ID #{actor_id} is not an active user." unless actor.active?
    abort "ACTOR_USER_ID #{actor_id} can't access COMPANY_ID #{company_id}." unless actor.can_access_company?(company_id)

    actor
  end

  desc "Load AIRE kiosk PINs from FILE (the read-only AIRE export) for COMPANY_ID. Dry run unless APPLY=true. " \
       "Needs ACTOR_USER_ID and EXPIRES_AT (ISO 8601, at most 120 days ahead); SOURCE_ID if the company has two AIRE sources."
  task import: :environment do
    company_id = parse_company_id.call
    path = ENV.fetch("FILE", "")
    abort "FILE is required." if path.empty?
    abort "FILE does not exist." unless File.file?(path)

    expires_at = begin
      Time.zone.iso8601(ENV.fetch("EXPIRES_AT", ""))
    rescue ArgumentError
      abort "EXPIRES_AT must be an ISO 8601 time, for example 2027-02-15T00:00:00+10:00."
    end
    actor = parse_actor.call(company_id)
    apply = ENV["APPLY"] == "true"

    result = TenantScope.with_company(company_id) do
      company = Company.find(company_id)
      source = ENV["SOURCE_ID"].present? ? TimeTrackingSource.find_by(company_id: company.id, id: ENV["SOURCE_ID"]) : nil
      abort "SOURCE_ID is not one of this company's sources." if ENV["SOURCE_ID"].present? && source.nil?

      Timekeeping::KioskLegacyPins.import!(company: company, csv: File.read(path), actor: actor, expires_at: expires_at,
        source: source, dry_run: !apply)
    end

    puts result.merge(key_configured: Timekeeping::KioskLegacyPins.key_configured?).to_json
    puts apply ? "Saved." : "Dry run: nothing was saved. Run again with APPLY=true to save."
    unless Timekeeping::KioskLegacyPins.key_configured?
      puts "AIRE_LEGACY_PIN_LOOKUP_KEY is not set here, so these PINs stay inert until it is."
    end
    if result[:payroll_pin_count].positive?
      puts "#{result[:payroll_pin_count]} workers already have a Payroll PIN. If an AIRE PIN matches one of them, " \
           "the time clock refuses that PIN for both workers and emails the kiosk admins, until staff give the AIRE " \
           "worker a Payroll PIN (Give PINs or a staff PIN). Runbook, Collisions."
    end
  rescue Timekeeping::KioskLegacyPins::ImportError => e
    abort "Import refused: #{e.message}. Nothing was saved."
  end

  desc "Count COMPANY_ID's AIRE kiosk PINs not yet moved (no digests are printed)"
  task status: :environment do
    company_id = parse_company_id.call
    summary = TenantScope.with_company(company_id) { Timekeeping::KioskLegacyPins.summary(company_id) }
    puts summary.to_json
  end

  desc "Delete every AIRE kiosk PIN copy for COMPANY_ID (ACTOR_USER_ID is recorded in the audit log)"
  task expire: :environment do
    company_id = parse_company_id.call
    actor = parse_actor.call(company_id)
    deleted = TenantScope.with_company(company_id) do
      ActiveRecord::Base.transaction do
        company = Company.find(company_id)
        Timekeeping::KioskLockout.acquire!(company.id)
        Timekeeping::KioskLegacyPins.expire_all!(company: company, actor: actor)
      end
    end
    puts({ deleted_count: deleted }.to_json)
  end
end
