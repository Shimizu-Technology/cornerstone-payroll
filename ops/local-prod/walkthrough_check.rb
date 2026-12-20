# frozen_string_literal: true

# Pre-recording check for a walkthrough video, run by walkthrough_check.sh as
# payroll_app with staff.env: fails when the pay run the video uses is on a
# payment release hold. Read-only (LocalProd::WalkthroughCheck).
#
#   rails runner walkthrough_check.rb [COMPANY_FIXTURE_KEY] [PAY_DATE]
#
# COMPANY_FIXTURE_KEY defaults to fixtures.json's timekeeping company
# (harbor-finch-kitchen); PAY_DATE (YYYY-MM-DD) defaults to its latest
# reportable committed regular pay run.
fixtures = JSON.parse(Rails.root.parent.join("ops/local-prod/fixtures.json").read).fetch("timekeeping")
key = ARGV[0].presence || fixtures.fetch("company")
pay_date = ARGV[1].presence && Date.iso8601(ARGV[1])
exit(LocalProd::WalkthroughCheck.new(company_key: key, pay_date: pay_date).call)
