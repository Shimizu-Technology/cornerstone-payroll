# frozen_string_literal: true

# Refuses writes to Firm Operations surfaces (403 module_not_entitled) when
# the target organization is enforced without org.firm_ops. Reads stay open.
# Run it inside the action's RLS scope, after the organization is resolved;
# including controllers define firm_ops_organization.
module FirmOperationsWriteGuard
  extend ActiveSupport::Concern

  private

  def enforce_firm_ops_entitlement!
    return if PlatformEntitlements::FirmOperations.read_request?(
      controller_path: controller_path, action_name: action_name, request_method: request.request_method
    )
    return if PlatformEntitlements::FirmOperations.permits?(firm_ops_organization)

    render json: PlatformEntitlements::FirmOperations.refusal, status: :forbidden
  end
end
