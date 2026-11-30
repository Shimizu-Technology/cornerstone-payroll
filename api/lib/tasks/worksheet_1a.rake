# frozen_string_literal: true

namespace :tax do
  desc "Review or import final IRS Worksheet 1A rules (dry run by default)"
  task import_worksheet_1a: :environment do
    manifest = File.binread(ENV.fetch("MANIFEST"))
    pdf = File.binread(ENV["SOURCE_PDF"]) if ENV["SOURCE_PDF"].present?
    importer = Worksheet1aImport.new(manifest, source_pdf: pdf,
      allow_unchanged_standard_schedules: ENV["ALLOW_UNCHANGED_STANDARD_SCHEDULES"] == "1")
    if ENV["APPLY"] == "1"
      config = importer.apply!(approved_manifest_sha256: ENV.fetch("MANIFEST_SHA256"),
        imported_by: ENV.fetch("IMPORTED_BY"), replace_review_digest: ENV["REPLACE_REVIEW_DIGEST"],
        replacement_approval: ENV["REPLACEMENT_APPROVAL"], replacement_approved_by: ENV["REPLACEMENT_APPROVED_BY"])
      puts JSON.pretty_generate(tax_year: config.tax_year, status: config.verification_status, review_digest: config.review_digest)
    else
      puts JSON.pretty_generate(importer.dry_run)
    end
  end
end
