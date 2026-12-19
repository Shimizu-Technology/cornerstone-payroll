# frozen_string_literal: true

# The demo-shape guards' self-test (LocalProd::DemoGuards.self_test) as this
# process's database role: the owner under maint.env, payroll_app under
# staff.env (acceptance.sh guards). Every case runs in one transaction that
# is rolled back. Prints role= and one PASS or FAIL line per case.
abort "guards_self_test.rb runs only in a local production copy" unless LocalProd::DemoGuards.local_production?

results = TenantScope.as_system(reason: "Self-test the local mirror's demo-shape triggers (rolled back)") do
  organization = Organization.find_by!(slug: "cornerstone-local")
  company = organization.companies.find_by!("test_workspace_manifest ->> 'demo_fixture_key' = ?", "harbor-finch-kitchen")
  connection = ActiveRecord::Base.connection
  bypass = connection.select_value("SELECT rolbypassrls FROM pg_roles WHERE rolname = current_user")
  puts "role=#{connection.select_value('SELECT current_user')} bypassrls=#{bypass} organization=#{organization.id} company=#{company.id}"
  LocalProd::DemoGuards.self_test(organization_id: organization.id, company_id: company.id)
end
results.each { |row| puts "#{row[:ok] ? 'PASS' : 'FAIL'}  #{row[:case]}: expected #{row[:expected]}, got #{row[:outcome]}" }
exit(results.all? { |row| row[:ok] } ? 0 : 1)
