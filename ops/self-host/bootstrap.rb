# frozen_string_literal: true

# Idempotent first-run bootstrap for the containerized self-host practice
# install. Runs on the owner connection (RLS guard off) inside the API image:
#   rails runner /self-host/bootstrap.rb
#
# Creates only made-up practice data (tax tables, a fictional demo organization
# and Harbor Finch demo companies, plus practice logins bound to the stub
# Clerk IDs generated on the server, or an operator-supplied admin Clerk ID).

require "digest"
require "json"

abort "bootstrap.rb runs only under DEPLOYMENT_ENV=local" unless LocalDeployment.local? && Rails.env.production?

# 1. Reference tax tables and consent wording (same order as api/db/seeds.rb).
REFERENCE_SEEDS = %w[
  db/seeds/tax_configs.rb
  db/seeds/information_return_thresholds.rb
  db/seeds/delivery_disclosures.rb
  db/seeds/certified_payroll_rule_sets.rb
  db/seeds/guam_ccpwr_schedules.rb
  db/seeds/prevailing_wage_cash_fringe_tax_rule.rb
  db/seeds/annual_retirement_limits.rb
  db/seeds/legacy_tax_tables.rb
].freeze

REFERENCE_SEEDS.each do |rel|
  path = Rails.root.join(rel)
  next unless path.exist?

  load(path)
end

clerk_ids_json = ENV["SH_CLERK_IDS_JSON"].to_s
clerk_json_path = ENV["SH_CLERK_JSON"].to_s
clerk_ids = if clerk_ids_json.present?
  JSON.parse(clerk_ids_json).fetch("identities", {})
elsif clerk_json_path.present? && File.exist?(clerk_json_path)
  JSON.parse(File.read(clerk_json_path)).fetch("identities", {})
else
  {}
end

admin_email = ENV.fetch("SH_ADMIN_EMAIL", "payroll.admin+clerk_test@example.com")
admin_clerk_id = clerk_ids["payroll-admin"] || ENV["SH_ADMIN_CLERK_ID"].presence || "user_practice_admin_unbound"
qa_admin_clerk_id = clerk_ids["qa-admin"]
employee_kitchen_clerk_id = clerk_ids["qa-employee-kitchen"]
employee_catering_clerk_id = clerk_ids["qa-employee-catering"]
root_domain = ENV.fetch("TENANT_ROOT_DOMAIN", "cornerstone.localhost")
https_port = ENV.fetch("LOCAL_HTTPS_PORT", "58400")
origin_suffix = ".#{root_domain}:#{https_port}"
office_key = "cornerstone-office"

organization, actor = TenantScope.as_system(reason: "Bootstrap self-host practice install") do
  organization = Organization.find_or_create_by!(slug: "cornerstone-practice") do |org|
    org.name = "Cornerstone Payroll Practice"
    org.status = "active"
    org.demo = true
  end
  abort "Existing cornerstone-practice organization is not a demo organization" unless organization.demo?

  office = organization.companies.where("test_workspace_manifest ->> 'demo_fixture_key' = ?", office_key).first
  office ||= organization.companies.create!(
    name: "Cornerstone Practice Office",
    address_line1: "1 Finchwater Lane",
    city: "Hagatna",
    state: "GU",
    zip: "96910",
    phone: "(671) 555-0100",
    email: "office@#{root_domain}",
    pay_frequency: "biweekly",
    ein: "00-0000101",
    active: true,
    demo: true,
    payroll_environment: "live",
    test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => office_key },
    auto_create_fit_check: false,
    check_stock_type: "top_check",
    next_check_number: 1001
  )
  organization.update!(primary_company: office) unless organization.primary_company_id

  actor = User.find_or_initialize_by(email: admin_email)
  actor.assign_attributes(
    organization: organization,
    company: office,
    name: "Practice Admin",
    role: "super_admin",
    active: true,
    clerk_id: admin_clerk_id
  )
  actor.save!
  DemoCompany::Entitlements.ensure!(office, actor: actor)

  if qa_admin_clerk_id.present?
    qa_admin = User.find_or_initialize_by(email: "qa-admin+clerk_test@example.com")
    qa_admin.assign_attributes(
      organization: organization,
      company: office,
      name: "Practice Org Admin",
      role: "org_admin",
      active: true,
      clerk_id: qa_admin_clerk_id
    )
    qa_admin.save!
  end

  [ organization, actor ]
end

# 2. Made-up companies (Harbor Finch Kitchen and Harbor Finch Catering).
result = Current.set(user: actor) { DemoCompany::Seed.new(organization: organization, actor: actor).call }
demo_ids = result.companies.map(&:id)
if demo_ids.any?
  Current.set(user: actor) do
    DemoCompany::ConvertToFlag.new(
      organization: organization,
      actor: actor,
      company_ids: demo_ids.join(","),
      dry_run: false
    ).call
  end
  TenantScope.as_system(reason: "Post liabilities for practice demo payroll") do
    Company.where(id: demo_ids).find_each do |company|
      posted = PayrollLiabilityBackfillService.new(company: company, actor: actor).call(confirm: true)
      abort "Liability backfill failed for company #{company.id}: #{posted[:errors].inspect}" if posted[:errors].any?
    end
  end
end

# 3. Record draft Employee App Terms if not yet present.
TenantScope.as_system(reason: "Record practice Employee App Terms") do
  version = "2026-12-11"
  unless EmployeeTermsVersion.exists?(version: version)
    terms_body = "Practice install employee terms #{version}"
    EmployeeTermsVersion.create!(
      version: version,
      status: "draft",
      terms_url: "https://harborfinch#{origin_suffix}/legal/employee-terms-2026-12-11.html",
      privacy_url: "https://harborfinch#{origin_suffix}/legal/employee-privacy-2026-12-15.html",
      text_digest: Digest::SHA256.hexdigest(terms_body),
      published_at: Time.current
    )
  end
end

# 4. Link practice employee logins (when stub identities are present).
companies = TenantScope.as_system(reason: "Lookup practice demo companies") do
  organization.companies.where.not(test_workspace_manifest: nil)
    .index_by { |c| c.test_workspace_manifest["demo_fixture_key"] }
end

[
  [ "harbor-finch-kitchen", "employee-01", "qa-employee-kitchen+clerk_test@example.com", "Employee 01", employee_kitchen_clerk_id ],
  [ "harbor-finch-catering", "employee-11", "qa-employee-catering+clerk_test@example.com", "Employee 11", employee_catering_clerk_id ]
].each do |company_key, emp_key, email, name, clerk_id|
  next if clerk_id.blank?

  company = companies[company_key]
  next unless company

  TenantScope.with_company(company.id) do
    DemoEmailApproval.find_or_create_by!(company: company, email: email) do |approval|
      approval.source = "admin_added"
      approval.created_by = actor
    end
  end

  user = TenantScope.as_system(reason: "Bind practice employee login") do
    u = User.find_or_initialize_by(email: email)
    u.assign_attributes(organization: organization, company: company, name: name, role: "portal_employee", active: true, clerk_id: clerk_id)
    u.save!
    u
  end

  person = DemoCompany::Roster.find_person(company_key, key: emp_key)
  next unless person

  TenantScope.with_company(company.id) do
    employee = Employee.find_by(company: company, ssn_encrypted: DemoCompany::Roster.ssn_variants(person))
    next unless employee

    employee.update!(email: email) unless employee.email == email
    link = EmployeeAccountLink.find_or_initialize_by(company: company, employee: employee)
    link.assign_attributes(user: user, status: "active", activated_at: link.activated_at || Time.current)
    link.save!
  end
end

TenantScope.as_system(reason: "Approve practice staff addresses on demo organization") do
  [ admin_email, "qa-admin+clerk_test@example.com" ].uniq.each do |email|
    DemoOrganizationEmailApproval.find_or_create_by!(organization: organization, email: email) do |approval|
      approval.source = "admin_added"
      approval.created_by = actor
    end
  end
end

puts "[self-host:bootstrap] organization=#{organization.slug} companies=#{companies.keys.sort.join(',')} admin=#{actor.id}"
