# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Companies
        # A company's current plan, add-ons, payer, enforcement mode and
        # effective modules. Access is decided against the company in the URL,
        # never a stale X-Company-Id workspace header. Writes require
        # :manage_platform and unconditional fresh second-factor verification.
        class EntitlementsController < BaseController
          include PlatformEntitlementStepUp

          COMPANY_UPDATE_KEYS = %w[
            plan_key addon_module_keys payer_type enforcement_mode limits effective_on reason
          ].freeze

          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          skip_before_action :enforce_test_workspace_access!, :enforce_contained_company_safety!,
            :enforce_high_impact_role_policy!
          before_action :enforce_high_impact_role_policy!, only: :update
          before_action :forbid_entitlement_impersonation!, only: :update
          before_action :load_entitlement_company!
          before_action :enforce_high_impact_role_policy!, only: :show

          def show
            view = PlatformEntitlements.for_company(@entitlement_company)
            render json: PlatformEntitlements::Presenter.company(view)
          end

          def update
            skip_default_audit_log!
            dry_run = ActiveModel::Type::Boolean.new.cast(params[:dry_run]) == true
            return unless dry_run || require_unconditional_second_factor!

            result = PlatformEntitlements::Updater.new(
              actor: current_user,
              session_claims: @clerk_token_payload,
              impersonated: impersonated_session?
            ).update_company!(
              company: @entitlement_company,
              params: entitlement_update_params,
              dry_run: dry_run
            )

            if result.dry_run
              render json: {
                dry_run: true,
                can_apply: result.can_apply,
                requires_confirmation: result.requires_confirmation,
                confirmation_flags_required: result.confirmation_flags_required,
                current: PlatformEntitlements::Presenter.company(result.current_view),
                proposed: PlatformEntitlements::Presenter.company(result.proposed_view),
                conflicts: result.conflicts
              }
            else
              render json: PlatformEntitlements::Presenter.company(result.proposed_view).merge(
                conflicts: result.conflicts
              )
            end
          rescue PlatformEntitlements::Updater::StepUpRequired
            render_entitlement_second_factor_required
          rescue PlatformEntitlements::Updater::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue PlatformEntitlements::Updater::Conflict => error
            render_entitlement_conflict(error)
          rescue PlatformEntitlements::InitialAssigner::PracticeCopyRefused => error
            render json: { error: error.message, code: "practice_copy_refused" }, status: :unprocessable_entity
          rescue PlatformEntitlements::Updater::Invalid => error
            render json: { error: error.message, code: error.code }, status: :unprocessable_entity
          rescue ActiveRecord::RecordInvalid => error
            render json: { error: error.record.errors.full_messages.join(", "), code: "invalid_entitlement" },
              status: :unprocessable_entity
          end

          private

          def entitlement_update_params
            COMPANY_UPDATE_KEYS.each_with_object({}) do |key, extracted|
              extracted[key] = params[key] if params.key?(key)
            end
          end

          # Treat a header outside the user's tenant as a missing resource.
          def require_explicit_company_access
            return if Current.view_as_grant || current_user.nil?

            requested = request.headers["X-Company-Id"]
            return if requested.nil?

            @current_company_id = authorized_explicit_company_id(requested)
            render json: { error: "Company not found" }, status: :not_found unless @current_company_id
          end

          def rls_company_id
            requested = params[:company_id].to_s
            return unless requested.match?(/\A[1-9]\d{0,18}\z/) && requested.to_i <= 2**63 - 1
            return unless current_user&.can_access_company?(requested.to_i)
            return if request.headers["X-Company-Id"].present? && current_company_id != requested.to_i

            requested
          end

          def load_entitlement_company!
            company_id = rls_company_id
            company_id = nil if Current.view_as_grant && company_id.to_i != Current.view_as_grant.company_id
            @entitlement_company = Company.find_by(id: company_id) if company_id
            return render json: { error: "Company not found" }, status: :not_found unless @entitlement_company

            enforce_entitlement_company_access!
          end

          def enforce_entitlement_company_access!
            if @entitlement_company.test_workspace?
              unless TestWorkspaceAccessPolicy.allowed?(
                user: current_user,
                company: @entitlement_company,
                request_method: request.request_method,
                capability: StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name),
                controller_path: controller_path,
                action_name: action_name
              )
                return render json: {
                  error: @entitlement_company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action"
                }, status: :forbidden
              end

              if @entitlement_company.migration_rehearsal_status != "ready"
                return render json: {
                  error: "This test workspace is still being prepared. Try again after its verified copy is ready."
                }, status: :conflict
              end
            end

            return unless @entitlement_company.contained?
            return unless TestWorkspaceSafetyPolicy.blocked?(
              controller_path: controller_path,
              action_name: action_name,
              request_method: request.request_method,
              demo: @entitlement_company.demo?,
              legacy_demo: @entitlement_company.legacy_demo?
            )

            message = if @entitlement_company.demo?
              Company::DEMO_UNAVAILABLE_MESSAGE
            else
              "A practice company (test workspace) is selected, so this option is turned off. Test workspaces cannot issue checks, move money, commit payroll, or produce filing-ready records."
            end
            render json: { error: message, code: Company::CONTAINED_COMPANY_RESTRICTED_CODE }, status: :forbidden
          end
        end
      end
    end
  end
end
