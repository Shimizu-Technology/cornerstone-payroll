# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # An organization's (firm's) effective-dated configuration defaults for
        # the settings in PlatformConfigCatalog. Runs under a system tenant
        # scope, so the target organization is checked explicitly: platform
        # admins may manage any organization, organization admins only their own.
        class ConfigDefaultsController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!
          before_action :forbid_write_maintenance!, only: %i[update]

          # GET /api/v1/admin/organizations/:organization_id/config_defaults
          def show
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            render json: payload(organization)
          end

          # PATCH /api/v1/admin/organizations/:organization_id/config_defaults
          def update
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            options = params[:options]
            options = options.to_unsafe_h if options.is_a?(ActionController::Parameters)
            saved = OrganizationConfigDefaults::UpdateService.new(
              organization: organization,
              actor: current_user,
              effective_on: params[:effective_on],
              options: options,
              reason: params[:reason],
              expected_version: expected_version_param
            ).call

            render json: payload(organization.reload).merge(saved: saved.serialize)
          rescue OrganizationConfigDefaults::UpdateService::Blocked => error
            render json: error.as_json, status: :unprocessable_content
          rescue OrganizationConfigDefaults::UpdateService::Conflict, ActiveRecord::StaleObjectError => error
            render json: { error: error.message, code: "config_defaults_conflict" }, status: :conflict
          rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
            render json: {
              error: "Payroll or another firm default change was in progress. Try again.", code: "config_defaults_lock_conflict"
            }, status: :conflict
          rescue OrganizationConfigDefaults::UpdateService::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue OrganizationConfigDefaults::UpdateService::Invalid, ActiveRecord::RecordInvalid => error
            render json: { error: error.message }, status: :unprocessable_content
          end

          private

          def rls_system_reason
            "Manage organization configuration defaults"
          end

          def payload(organization)
            today = PayrollBusinessClock.today
            rows = organization.organization_config_defaults.order(version: :desc).to_a
            timeline = rows.select(&:current?).sort_by(&:effective_on)
            {
              organization_id: organization.id,
              organization_name: organization.name,
              as_of: today.iso8601,
              current_version: rows.first&.version,
              effective: timeline.find { |row| row.effective_on <= today && (row.ends_on.nil? || row.ends_on >= today) }&.serialize,
              scheduled: timeline.select { |row| row.effective_on > today }.map(&:serialize),
              history: rows.first(20).map(&:serialize),
              catalog: PlatformConfigCatalog.as_json_catalog,
              inheriting_company_count: ClientOperatingProfile
                .where(company_id: organization.companies.select(:id), legacy_pinned: false)
                .where("ends_on IS NULL OR ends_on >= ?", today).distinct.count(:company_id)
            }
          end

          def expected_version_param
            raw = params[:expected_version]
            return nil if raw.nil? || raw == ""
            return raw if raw.is_a?(Integer)
            return raw.to_i if raw.is_a?(String) && raw.match?(/\A[1-9]\d{0,9}\z/)

            raise OrganizationConfigDefaults::UpdateService::Invalid, "Provide the current firm defaults version."
          end

          def forbid_view_as!
            return unless Current.view_as_grant

            render json: {
              error: "Firm defaults cannot be accessed while viewing as another user.",
              code: "view_as_forbidden"
            }, status: :forbidden
          end

          def forbid_write_maintenance!
            render_write_maintenance if WriteMaintenance.enabled?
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
