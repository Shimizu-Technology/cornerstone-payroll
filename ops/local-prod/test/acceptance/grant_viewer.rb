# frozen_string_literal: true

# Owner maintenance (acceptance.sh): makes qa-client-viewer Catering's own
# client manager for the isolation probe's positive control (ARGV: grant), or
# ends that (ARGV: revoke). A demo client needs an unexpired grant and its
# address on the company's list, and client timekeeping needs manager access.
# The grant expires on its own after 30 minutes; revoke ends it, takes the
# address off again and puts the login back to viewer.
fixtures = JSON.parse(Rails.root.parent.join("ops/local-prod/fixtures.json").read)
email = fixtures.fetch("identities").find { |identity| identity.fetch("key") == "qa-client-viewer" }.fetch("email")
admin = fixtures.fetch("identities").find { |identity| identity.fetch("key") == "payroll-admin" }.fetch("email")
TenantScope.as_system(reason: "Grant or end the isolation probe's Catering access for qa-client-viewer") do
  catering = Company.find_by!("test_workspace_manifest ->> 'demo_fixture_key' = ?", "harbor-finch-catering")
  viewer = User.find_by!(email: email)
  grant = CompanyAssignment.find_or_initialize_by(user: viewer, company: catering)
  admin_user = User.find_by!(email: admin)
  if ARGV.first == "grant"
    grant.update!(granted_by: admin_user, expires_at: 30.minutes.from_now)
    viewer.update!(client_access_level: "manager")
    DemoEmailApproval.find_or_create_by!(company: catering, email: email) do |approval|
      approval.source = "admin_added"
      approval.created_by = admin_user
    end
  else
    grant.update!(expires_at: Time.current) if grant.persisted?
    DemoEmailApproval.where(company: catering, email: email).destroy_all
    viewer.update!(client_access_level: "viewer")
  end
  puts "GRANT #{ARGV.first} user=#{viewer.id} company=#{catering.id} access=#{viewer.client_access_level} expires_at=#{grant.expires_at&.iso8601}"
end
