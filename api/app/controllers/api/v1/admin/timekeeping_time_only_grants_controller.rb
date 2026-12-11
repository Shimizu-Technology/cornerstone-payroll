# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The firm's explicit authorization for time-only contributors (p2.01).
      # Listing and revoking stay available while the phone clock is off.
      class TimekeepingTimeOnlyGrantsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::TimeOnly::Error, with: :render_time_only_error

        before_action :set_no_store_headers!

        def index
          render json: Timekeeping::TimeOnly.workspace_payload(company: current_company).merge(candidates: candidates)
        end

        def create
          skip_default_audit_log!
          input = request.request_parameters
          grant = Timekeeping::TimeOnly.grant!(
            company: current_company, actor: current_user, user_id: input["user_id"], reason: input["reason"],
            authorize: write_authorizer
          )
          render json: { grant: grant }, status: :created
        end

        def revoke
          skip_default_audit_log!
          grant = Timekeeping::TimeOnly.revoke!(
            company: current_company, grant_id: params[:id], reason: request.request_parameters["reason"],
            authorize: write_authorizer
          )
          render json: { grant: grant }
        end

        private

        CANDIDATE_LIMIT = 200
        CANDIDATE_BATCH_SIZE = 200

        # Logins in this organization that could be authorized: not already
        # authorized, eligible (Timekeeping::TimeOnly.grantable?) and not on
        # this company's payroll. Scans ordered batches until collecting up to
        # CANDIDATE_LIMIT eligible logins so ineligible users cannot clip the
        # list. Grant creation rechecks all of it under locks.
        def candidates
          return [] unless EmployeeAccountLink.portal_enabled_for?(current_company)

          granted = TimekeepingTimeOnlyGrant.active.where(company_id: current_company.id).pluck(:user_id)
          scope = User.active.where(organization_id: current_company.organization_id)
            .where.not(role: Timekeeping::TimeOnly::REFUSED_ROLES).where.not(id: granted)
            .includes(:company, :organization).order(:name, :id)

          eligible = []
          offset = 0
          while eligible.size < CANDIDATE_LIMIT
            batch = scope.limit(CANDIDATE_BATCH_SIZE).offset(offset).to_a
            break if batch.empty?

            grantable = batch.select { |user| Timekeeping::TimeOnly.grantable?(user, current_company) }
            payable = Timekeeping::TimeOnly.payable_worker_ids(current_company, grantable)
            grantable.each do |user|
              next if payable.include?(user.id)

              eligible << { id: user.id.to_s, name: user.name, email: user.email }
              break if eligible.size >= CANDIDATE_LIMIT
            end

            break if batch.size < CANDIDATE_BATCH_SIZE

            offset += batch.size
          end
          eligible
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def set_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_time_only_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
