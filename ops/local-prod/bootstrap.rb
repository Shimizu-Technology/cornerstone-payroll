# frozen_string_literal: true

# First-run data for the local production copy, run once by up.sh through
# `rails local_prod:synthetic:bootstrap` on the owner connection (guard off),
# after that task has verified ops/local-prod/fixtures.lock. Fictional names only.
#
# - a demo organization with its own demo office company (the converted demo
#   shape: live payroll plus the demo flag, fixture key cornerstone-office) and
#   one super admin bound to the Clerk user up.sh set up (payroll.admin+clerk_test@...);
# - the Harbor Finch demo employers, through the repo's own demo seed;
# - the Employee App Terms and Privacy Notice files the manifest pins, recorded
#   as a draft the way employee_terms:publish does.
#
# The employee app switch, subdomains and invitations stay off: staff turn
# them on through the app, as in production.

abort "bootstrap.rb runs only in a local production copy" unless LocalProd::SyntheticSeed.local_production?

clerk_id = ENV.fetch("LP_CLERK_STAFF_USER_ID")
origin_suffix = ENV.fetch("LP_TENANT_ORIGIN_SUFFIX")
manifest = LocalProd::FixtureManifest.load
office_key = "cornerstone-office"

organization, actor = TenantScope.as_system(reason: "Bootstrap the local production copy") do
  organization = Organization.find_or_create_by!(slug: "cornerstone-local") do |org|
    org.name = "Cornerstone Payroll Local"
    org.status = "active"
    org.demo = true
  end
  abort "The cornerstone-local organization exists and is not a demo organization; purge this copy (down.sh --purge)" unless organization.demo?

  office = organization.companies.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", office_key).first
  office ||= organization.companies.create!(
    name: "Cornerstone Payroll Local Office", address_line1: "1 Finchwater Lane", city: "Hagåtña", state: "GU", zip: "96910",
    phone: "(671) 555-0100", email: "office@cornerstone.localhost", pay_frequency: "biweekly", ein: "00-0000101",
    active: true, demo: true, payroll_environment: "live",
    test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => office_key },
    auto_create_fit_check: false, check_stock_type: "top_check", next_check_number: 1001
  )
  organization.update!(primary_company: office) unless organization.primary_company_id

  actor = User.find_or_initialize_by(email: "payroll.admin+clerk_test@example.com")
  actor.assign_attributes(organization: organization, company: office, name: "Payroll Admin", role: "super_admin",
    active: true, clerk_id: clerk_id)
  actor.save!
  DemoCompany::Entitlements.ensure!(office, actor: actor)
  [ organization, actor ]
end

result = Current.set(user: actor) { DemoCompany::Seed.new(organization: organization, actor: actor).call }
puts "demo companies=#{result.companies.map(&:id).join(',')} employees_created=#{result.employees_created} " \
     "periods_committed=#{result.periods_committed}"

# The seed builds the old test-workspace demo shape, which never posts payroll
# liabilities. Convert to Track B's shape (live + demo flag) the way
# docs/rollout/TRACK_B_DEMO_SHAPE_MIGRATION_RUNBOOK.md does, then post the
# liabilities the seeded periods skipped, so checks, the liability center and
# year-end match production after Track B.
demo_ids = result.companies.map(&:id)
converted = Current.set(user: actor) do
  DemoCompany::ConvertToFlag.new(organization: organization, actor: actor, company_ids: demo_ids.join(","), dry_run: false).call
end
puts "demo shape converted=#{converted.converted_company_ids.join(',')} already=#{converted.already_converted_company_ids.join(',')}"
TenantScope.as_system(reason: "Post liabilities for the seeded demo payroll") do
  Company.where(id: demo_ids).find_each do |company|
    posted = PayrollLiabilityBackfillService.new(company: company, actor: actor).call(confirm: true)
    abort "liability backfill failed for company #{company.id}: #{posted[:errors].inspect}" if posted[:errors].any?
    puts "liabilities company=#{company.id} posted=#{posted[:posted_count]}"
  end
end

TenantScope.as_system(reason: "Record the draft Employee App Terms") do
  legal = manifest.terms.map { |entry| manifest.file!(entry.path) }
  terms = legal.find { |path| path.basename.to_s.start_with?("employee-terms-") }
  privacy = legal.find { |path| path.basename.to_s.start_with?("employee-privacy-") }
  abort "ops/local-prod/fixtures.lock must list one employee-terms-*.html and one employee-privacy-*.html (kind terms)" unless terms && privacy && legal.size == 2
  version = terms.basename.to_s[/\d{4}-\d{2}-\d{2}/]
  unless EmployeeTermsVersion.exists?(version: version)
    EmployeeTermsVersion.create!(version: version, status: "draft",
      terms_url: "https://harborfinch#{origin_suffix}/legal/#{terms.basename}",
      privacy_url: "https://harborfinch#{origin_suffix}/legal/#{privacy.basename}",
      text_digest: Digest::SHA256.file(terms).hexdigest, published_at: Time.current)
  end
  puts "terms=#{version} staff_user=#{actor.id} organization=#{organization.id} office=#{office_key}"
end
