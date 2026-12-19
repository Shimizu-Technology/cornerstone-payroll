# frozen_string_literal: true

# Owner maintenance (acceptance.sh): makes qa-client-viewer Catering's own
# client manager for the isolation probe's positive control, then puts every
# change back. A demo client needs an unexpired grant and its address on the
# company's list, and client timekeeping needs manager access.
#
#   grant_viewer.rb grant            prints GRANT {...}: what it changed
#   grant_viewer.rb revoke '{...}'   undoes exactly that: deletes the grant and
#                                    the approval it created, or restores the
#                                    grant's earlier expiry; restores the level
#
# The grant also expires on its own after 30 minutes.
fixtures = JSON.parse(Rails.root.parent.join("ops/local-prod/fixtures.json").read)
email_of = ->(key) { fixtures.fetch("identities").find { |identity| identity.fetch("key") == key }.fetch("email") }
TenantScope.as_system(reason: "Grant or undo the isolation probe's Catering access for qa-client-viewer") do
  catering = Company.find_by!("test_workspace_manifest ->> 'demo_fixture_key' = ?", "harbor-finch-catering")
  viewer = User.find_by!(email: email_of.call("qa-client-viewer"))
  admin = User.find_by!(email: email_of.call("payroll-admin"))
  grant = CompanyAssignment.find_or_initialize_by(user: viewer, company: catering)
  approvals = DemoEmailApproval.where(company: catering, email: viewer.email)
  if ARGV.first == "grant"
    before = { grant_created: grant.new_record?, prior_expires_at: grant.expires_at&.iso8601(6), approval_created: approvals.none?,
               prior_access_level: viewer.client_access_level }
    grant.update!(granted_by: grant.granted_by || admin, expires_at: 30.minutes.from_now)
    approvals.first_or_create! do |approval|
      approval.source = "admin_added"
      approval.created_by = admin
    end
    viewer.update!(client_access_level: "manager")
    puts "GRANT #{JSON.generate(before)}"
  else
    before = JSON.parse(ARGV.fetch(1))
    if before.fetch("grant_created")
      grant.destroy! if grant.persisted?
    elsif grant.persisted?
      grant.update!(expires_at: before.fetch("prior_expires_at"))
    end
    approvals.destroy_all if before.fetch("approval_created")
    viewer.update!(client_access_level: before.fetch("prior_access_level"))
    puts "GRANT #{JSON.generate(restored: true, grant_present: CompanyAssignment.exists?(user: viewer, company: catering),
      access_level: viewer.reload.client_access_level)}"
  end
end
