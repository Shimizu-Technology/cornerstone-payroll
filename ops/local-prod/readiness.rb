# frozen_string_literal: true

# The employee app switch's readiness checks for each employee-app employer
# that ops/local-prod/fixtures.lock lists (kind employer: Harbor Finch Kitchen
# and Catering), computed in the staff web process's own environment (smoke.sh
# runs this with staff.env): the real ping to the employee API over HTTPS, its
# signed attestation, and the database's RLS state. Other demo companies, such
# as the office, are not employee-app employers and are not checked. Prints one
# READINESS line per company.

keys = LocalProd::FixtureManifest.load.employer_keys
abort "ops/local-prod/fixtures.lock lists no employee-app employers" if keys.empty?
companies = TenantScope.as_system(reason: "List demo companies for the local smoke check") do
  Company.active.demo.where("test_workspace_manifest ->> 'demo_fixture_key' IN (?)", keys).order(:id).to_a
end
missing = keys - companies.map { |company| company.test_workspace_manifest["demo_fixture_key"] }
abort "no active demo company for employee-app employer(s) #{missing.join(', ')}" if missing.any?
all_demo = TenantScope.as_system(reason: "List demo companies for the local smoke check") do
  Company.active.demo.order(:id).map { |company| company.test_workspace_manifest["demo_fixture_key"] }
end
puts "DEMO_COMPANIES #{all_demo.join(',')}"

failed = false
companies.each do |company|
  readiness = TenantScope.with_company(company.id) { EmployeeAppSwitch::Readiness.new(company: company) }
  checks = TenantScope.with_company(company.id) { readiness.platform_checks + readiness.counsel_checks.values }
  # Only the MFA check may be waived (REQUIRE_MFA off); anything else must pass.
  failed ||= checks.any? { |check| check.status != "passed" && !(check.key == "mfa" && check.status == "waived") }
  puts "READINESS " + JSON.generate(company: company.subdomain_slug, checks: checks.map { |check| check.as_json.slice(:key, :status, :detail) })
end
exit(failed ? 1 : 0)
