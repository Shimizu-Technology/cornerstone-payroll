# frozen_string_literal: true

# Reconciles an organization's primary company's timekeeping work categories
# with its Tax Practice service catalog (#971). It reads the catalog in an
# audited Tax system scope, leaves it, and only then enters the company's
# Payroll scope; the two scopes never nest. It does nothing unless
# TaxServiceCatalogSync.enabled_for? the organization (a demo organization
# until the native timekeeping switchover), and fails closed when the isolated
# Tax runtime isn't verified.
class TaxServiceCatalogSyncJob < ApplicationJob
  queue_as :default

  def perform(organization_id, actor_user_id)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)

    organization = Organization.find_by(id: organization_id)
    return unless TaxServiceCatalogSync.enabled_for?(organization)

    company_id = organization.primary_company_id
    actor = User.find_by(id: actor_user_id, organization_id: organization.id)
    return unless company_id && actor

    desired = TenantScope.as_tax_system(reason: "Sync the Tax service catalog to timekeeping work categories",
      actor: self.class.name, organization_id: organization.id, action: "tax_service_catalog_sync") do
      TaxServiceCatalogSync.desired_categories(organization)
    end
    result = TenantScope.with_company(company_id) do
      TaxServiceCatalogSync.reconcile!(organization: organization, company_id: company_id, desired: desired, actor_id: actor.id)
    end
    unless result
      return PayrollTelemetry.log(:warn, "tax_service_catalog_sync_skipped", organization_id: organization.id,
        reason: "primary_company_outside_organization")
    end

    PayrollTelemetry.log(:info, "tax_service_catalog_synced", organization_id: organization.id, **result.to_h)
  end
end
