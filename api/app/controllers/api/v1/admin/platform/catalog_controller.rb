# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Platform
        # Read-only platform module catalog and plan tiers. No prices.
        class CatalogController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

          def show
            render json: {
              modules: PlatformModuleCatalog.as_json_catalog,
              plans: PlatformPlanCatalog.as_json_catalog,
              layered_config: PlatformConfigCatalog.as_json_catalog,
              enforcement_modes: EntitlementVersioning::ENFORCEMENT_MODES,
              payer_types: CompanyEntitlement::PAYER_TYPES,
              organization_limit_keys: OrganizationEntitlement::LIMIT_KEYS,
              company_limit_keys: CompanyEntitlement::LIMIT_KEYS
            }
          end
        end
      end
    end
  end
end
