# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # An organization's entitlements, capacity against its limits, and the
        # plan of every company it manages. Runs under a system tenant scope,
        # so the organization is checked explicitly: a super admin may read
        # any organization, everyone else only their own.
        class EntitlementsController < BaseController
          include PlatformEntitlementStepUp

          ORGANIZATION_UPDATE_KEYS = %w[
            enforcement_mode enabled_module_keys limits seasonal_seats_active_until
            effective_on reason confirm_limit_below_current
          ].freeze

          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!
          before_action :forbid_entitlement_impersonation!, only: :update

          def show
            organization = target_organization
            return unless organization

            render json: organization_payload(organization, PlatformEntitlements.for_organization(organization))
          end

          def update
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            dry_run = ActiveModel::Type::Boolean.new.cast(params[:dry_run]) == true
            return unless dry_run || require_unconditional_second_factor!

            result = PlatformEntitlements::Updater.new(
              actor: current_user,
              session_claims: @clerk_token_payload,
              impersonated: impersonated_session?
            ).update_organization!(
              organization: organization,
              params: entitlement_update_params,
              dry_run: dry_run
            )

            if result.dry_run
              render json: {
                dry_run: true,
                can_apply: result.can_apply,
                requires_confirmation: result.requires_confirmation,
                confirmation_flags_required: result.confirmation_flags_required,
                current: PlatformEntitlements::Presenter.organization(result.current_view),
                proposed: PlatformEntitlements::Presenter.organization(result.proposed_view),
                conflicts: result.conflicts
              }
            else
              render json: organization_payload(organization.reload, result.proposed_view).merge(
                conflicts: result.conflicts
              )
            end
          rescue PlatformEntitlements::Updater::StepUpRequired
            render_entitlement_second_factor_required
          rescue PlatformEntitlements::Updater::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue PlatformEntitlements::Updater::Conflict => error
            render_entitlement_conflict(error)
          rescue PlatformEntitlements::Updater::Invalid => error
            render json: { error: error.message, code: error.code }, status: :unprocessable_entity
          rescue ActiveRecord::RecordInvalid => error
            render json: { error: error.record.errors.full_messages.join(", "), code: "invalid_entitlement" },
              status: :unprocessable_entity
          end

          private

          def rls_system_reason
            action_name == "update" ? "Update organization platform entitlements" : "Read organization platform entitlements"
          end

          def entitlement_update_params
            ORGANIZATION_UPDATE_KEYS.each_with_object({}) do |key, extracted|
              extracted[key] = params[key] if params.key?(key)
            end
          end

          def organization_payload(organization, organization_view)
            companies = organization.companies.order(:name, :id).to_a
            records = CompanyEntitlement.current.where(company_id: companies.map(&:id)).index_by(&:company_id)
            managed = companies.map do |company|
              view = PlatformEntitlements::CompanyView.new(company, (records[company.id] unless company.practice_copy?), organization_view)
              PlatformEntitlements::Presenter.managed_company(view)
            end

            PlatformEntitlements::Presenter.organization(organization_view).merge(
              organization_name: organization.name, companies: managed
            )
          end

          def forbid_view_as!
            return unless Current.view_as_grant

            render json: { error: "Organization entitlements aren't available while viewing as another user.", code: "view_as_forbidden" },
              status: :forbidden
          end

          def target_organization
            raw_id = params[:organization_id].to_s
            unless raw_id.match?(/\A[1-9]\d{0,18}\z/) && raw_id.to_i <= 2**63 - 1
              render json: { error: "Organization not found" }, status: :not_found
              return
            end

            header = request.headers["X-Organization-Id"].presence
            if header && header.to_s != raw_id
              render json: { error: "You do not have access to this organization" }, status: :forbidden
              return
            end

            unless current_user.super_admin? || raw_id.to_i == current_user.organization_id
              render json: { error: "You do not have access to this organization" }, status: :forbidden
              return
            end

            organization = Organization.find_by(id: raw_id.to_i)
            unless organization
              render json: { error: "Organization not found" }, status: :not_found
              return
            end

            organization
          end
        end
      end
    end
  end
end
