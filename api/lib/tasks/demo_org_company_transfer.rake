# frozen_string_literal: true

require "json"

namespace :operations do
  namespace :demo_org do
    desc "Preview (default) or move a demo company into an existing active demo organization " \
         "(COMPANY_ID, DESTINATION_ORGANIZATION_ID, ACTOR_ID; DRY_RUN=false and EXPECTED_SOURCE_ORGANIZATION_ID to apply). " \
         "See docs/runbooks/DEMO_ORG_COMPANY_TRANSFER.md"
    task transfer_company: :environment do
      dry_run = ENV.fetch("DRY_RUN", "true").strip.downcase != "false"
      TenantScope.as_system(reason: "Demo organization company transfer") do
        actor = User.find(ENV.fetch("ACTOR_ID"))
        abort "FAIL  operations:demo_org:transfer_company ACTOR_ID must be an active super admin" unless actor.super_admin? && actor.active?

        company = Company.find(ENV.fetch("COMPANY_ID"))
        destination = Organization.find(ENV.fetch("DESTINATION_ORGANIZATION_ID"))
        transfer = OrganizationCompanyTransfer.new(company: company, destination_organization: destination)
        preview = transfer.preview
        puts JSON.pretty_generate(preview)

        if dry_run
          puts "OK    operations:demo_org:transfer_company mode=dry_run company_id=#{company.id} " \
               "source_organization_id=#{company.organization_id} destination_organization_id=#{destination.id} " \
               "blockers=#{preview.fetch(:blockers).size}"
          next
        end

        Current.set(user: actor) do
          transfer.transfer!(expected_source_organization_id: ENV.fetch("EXPECTED_SOURCE_ORGANIZATION_ID"), actor: actor)
        end
        puts "OK    operations:demo_org:transfer_company mode=applied company_id=#{company.id} " \
             "destination_organization_id=#{destination.id}"
      end
    rescue OrganizationCompanyTransfer::Conflict, ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid, KeyError => e
      abort "FAIL  operations:demo_org:transfer_company #{e.message}"
    end
  end
end
