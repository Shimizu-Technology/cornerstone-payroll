# frozen_string_literal: true

namespace :payroll do
  desc "Preview four historical check number releases from MANIFEST (APPLY=1 records the verified releases)"
  task repair_check_number_releases: :environment do
    abort "APPLY must be 0 or 1." unless ENV.fetch("APPLY", "0").in?(%w[0 1])

    manifest = JSON.parse(File.read(ENV.fetch("MANIFEST")))
    result = CheckNumberReleaseRepair.new(company_id: manifest.fetch("company_id"), actor_id: manifest.fetch("actor_id"),
      pairs: manifest.fetch("pairs"), apply: ENV["APPLY"] == "1").call
    puts result.fetch(:status).to_s.humanize
    result.fetch(:pairs).each { |source, recipient| puts "Paycheck #{source} to paycheck #{recipient}" }
  rescue CheckNumberReleaseRepair::Error, KeyError, JSON::ParserError, SystemCallError
    abort "The repair stopped. Verify the manifest and recorded evidence before trying again."
  end
end
