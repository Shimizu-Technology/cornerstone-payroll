# frozen_string_literal: true

namespace :demo do
  desc "Add fictional Tax returns for review to a demo firm (ORGANIZATION_ID, PREPARER_ID, REVIEWER_ID). Safe to rerun."
  task tax_reviews: :environment do
    organization, preparer, reviewer = TenantScope.as_system(reason: "Find the Tax review demo firm and staff") do
      org = Organization.find(ENV.fetch("ORGANIZATION_ID"))
      [ org, User.find(ENV.fetch("PREPARER_ID")), User.find(ENV.fetch("REVIEWER_ID")) ]
    end
    abort "Choose a demo firm and two different Tax staff." unless organization.demo? && preparer.id != reviewer.id

    preparer_grant = TaxStaffAccessGrant.lookup_active(user_id: preparer.id, organization_id: organization.id)
    reviewer_grant = TaxStaffAccessGrant.lookup_active(user_id: reviewer.id, organization_id: organization.id)
    abort "Both demo users need Tax staff grants in that firm." unless preparer_grant && reviewer_grant

    outcomes = TenantScope.with_tax_staff(organization.id) do
      TaxReturn.transaction do
        OrganizationLock.acquire!(organization, mode: "FOR NO KEY UPDATE")
        TaxWorkflowStage.seed_defaults!(organization)
        stage = TaxWorkflowStage.for_organization(organization).find_by!(platform_default_key: TaxWorkflowStage::REVIEW_STAGE_KEY)
        %w[Waiting-First Waiting-Second Approved Sent-Back].index_with do |example|
          client = TaxClient.for_organization(organization).find_or_create_by!(first_name: "Demo Review", last_name: example)
          record = TaxReturn.for_organization(organization).find_or_initialize_by(tax_client: client, tax_year: 2026, form_type: "1040")
          next "existing" if record.persisted?

          record.update!(assigned_to: preparer, reviewed_by: reviewer, stage: stage)
          TaxReturnWorkflowEvent.record_return_changes!(record, actor: preparer)
          record.lock!
          review = TaxReturns::Review.new(record, actor: reviewer, admin: reviewer_grant.admin?)
          case example
          when "Approved"
            review.approve!(version: record.tax_review_version, reason: nil, move_to_next_stage: true)
            TaxReturnWorkflowEvent.record_return_changes!(record, actor: reviewer)
          when "Sent-Back"
            note = review.send_back!(version: record.tax_review_version, note: "Check the year on the form.")
            TaxReturnWorkflowEvent.record_return_changes!(record, actor: reviewer)
            TaxReturnWorkflowEvent.record!(record, reviewer, "sent_back", "Sent back: #{note}")
          end
          "created"
        end
      end
    end
    puts "Tax review demo #{outcomes.values.tally}"
  end
end
