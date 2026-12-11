# frozen_string_literal: true

# Emails a site's office that a public Website form arrived (#988), without
# any of the visitor's details. Enters its own Website and Payroll scopes.
class WebsiteFormSubmissionAlertJob < ApplicationJob
  queue_as :default

  def perform(organization_id, company_id, tenant_site_id, reference_uuid)
    WebsiteNotifications::SubmissionAlert.deliver(
      organization_id: organization_id,
      company_id: company_id,
      tenant_site_id: tenant_site_id,
      reference_uuid: reference_uuid
    )
  end
end
