# frozen_string_literal: true

# Records an Employee App Terms of Use and Privacy Notice version on the
# server, so the employee app switch can check counsel's status (M4-9d).
# Rows are immutable: counsel's approval is a new row with STATUS=approved.
#
#   VERSION=2026-12-01 STATUS=draft TERMS_URL=https://... PRIVACY_URL=https://... TERMS_FILE=terms.html \
#     bin/rails employee_terms:publish
#
# The newest version in effect is the one employees are asked to accept, so a
# new row replaces the live one at once and every signed-in employee is asked
# again. A draft would also turn an approved, live version back into "awaiting
# counsel" for the switch, so STATUS=draft is refused while an approved
# version is in effect unless FORCE=1. Prefer Settings → Employee app legal
# text, which keeps the wording and its review notes with the version.
namespace :employee_terms do
  desc "Record an Employee App Terms version (VERSION, STATUS=draft|approved, TERMS_URL, PRIVACY_URL, TERMS_FILE)"
  task publish: :environment do
    status = ENV.fetch("STATUS").strip
    live = EmployeeTermsVersion.current
    if status == "draft" && live&.approved? && ENV["FORCE"] != "1"
      abort "Approved Employee App Terms #{live.version} are in effect. A draft would replace them for every " \
        "employee and mark the terms as awaiting counsel again. Set FORCE=1 to do it anyway."
    end

    version = EmployeeTermsVersion.create!(
      version: ENV.fetch("VERSION").strip,
      status: status,
      terms_url: ENV.fetch("TERMS_URL").strip,
      privacy_url: ENV.fetch("PRIVACY_URL").strip,
      text_digest: Digest::SHA256.file(ENV.fetch("TERMS_FILE")).hexdigest,
      published_at: Time.current
    )
    puts "Recorded Employee App Terms #{version.version} (#{version.status})."
  rescue KeyError => error
    abort "Missing #{error.key}. Set VERSION, STATUS, TERMS_URL, PRIVACY_URL and TERMS_FILE."
  end
end
