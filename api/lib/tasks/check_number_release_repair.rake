# frozen_string_literal: true

namespace :payroll do
  desc "Preview four historical check number releases from MANIFEST (APPLY=1 records the verified releases)"
  task repair_check_number_releases: :environment do
    abort "APPLY must be 0 or 1." unless ENV.fetch("APPLY", "0").in?(%w[0 1])

    manifest = JSON.parse(File.read(ENV.fetch("MANIFEST")))
    result = CheckNumberReleaseRepair.new(company_id: manifest.fetch("company_id"), actor_id: manifest.fetch("actor_id"),
      pairs: manifest.fetch("pairs"), apply: ENV["APPLY"] == "1").call
    puts({ dry_run: "Dry run. Nothing saved.", applied: "Repair saved.", already_applied: "This repair was already saved." }.fetch(result.fetch(:status)))
    result.fetch(:pairs).each do |pair|
      files = pair[:package_ids].any? ? pair[:package_ids].join(", ") : "none"
      puts "Check ##{pair[:number]}: voided paycheck #{pair[:source_id]} to paycheck #{pair[:recipient_id]} (check files: #{files})"
    end
  rescue CheckNumberReleaseRepair::Error, KeyError, JSON::ParserError, SystemCallError => error
    abort "The repair stopped and saved nothing. #{error.message}"
  end
end
