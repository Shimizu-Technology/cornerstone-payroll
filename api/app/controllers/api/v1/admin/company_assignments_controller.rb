# frozen_string_literal: true

module Api
  module V1
    module Admin
      class CompanyAssignmentsController < BaseController
        include Auditable
        audit_actions :bulk_update
        before_action :require_admin!
        ASSIGNABLE_USER_ROLES = %w[manager accountant client].freeze

        # GET /api/v1/admin/company_assignments
        # List all assignments, optionally filtered by user_id
        def index
          assignments = scoped_assignments

          if params[:user_id].present?
            user = scoped_users.find_by(id: params[:user_id])
            return render json: { error: "User not found" }, status: :not_found unless user

            assignments = assignments.where(user_id: user.id)
          end

          render json: {
            data: assignments.map { |a| serialize_assignment(a) }
          }
        end

        # POST /api/v1/admin/company_assignments
        def create
          user = scoped_users.find_by(id: assignment_params[:user_id])
          return render json: { error: "User not found" }, status: :not_found unless user

          company_id = normalize_company_ids([ assignment_params[:company_id] ]).first
          unless assignable_company_ids.include?(company_id)
            return render json: { error: "Company not accessible" }, status: :forbidden
          end

          assignment = nil
          saved = false
          with_assignment_locks(user: user, company_ids: [ company_id ]) do |locked_user, locked_companies|
            company = locked_companies[company_id] || raise(ActiveRecord::RecordNotFound)
            assignment = CompanyAssignment.new(
              user: locked_user,
              company: company,
              workspace_access_level: company.practice_copy? ? assignment_params[:workspace_access_level].presence || "operator" : nil,
              expires_at: company.practice_copy? ? assignment_params[:expires_at] : nil,
              granted_by: current_user
            )
            saved = assignment.save
          end

          if saved
            render json: { data: serialize_assignment(assignment) }, status: :created
          else
            render json: {
              error: "Validation failed",
              details: assignment.errors.messages
            }, status: :unprocessable_entity
          end
        end

        # PATCH /api/v1/admin/company_assignments/:id
        # The only API path that can grant or revoke client management.
        def update
          assignment = scoped_assignments.find_by(id: params[:id])
          return render json: { error: "Assignment not found" }, status: :not_found unless assignment
          return render json: { error: "Cannot change your own grant" }, status: :forbidden if assignment.user_id == current_user.id

          grant_params = params.require(:company_assignment)
          # Membership expiry is independent of this on/off privilege. Changing
          # it here could remove ordinary payroll access or renew expired access.
          if grant_params.key?(:expires_at)
            return render json: { error: "Client management updates cannot change assignment expiry" }, status: :unprocessable_entity
          end
          attributes = grant_params.permit(:client_management)
          unless [ true, false ].include?(attributes[:client_management])
            return render json: { error: "client_management must be a boolean" }, status: :unprocessable_entity
          end
          with_assignment_locks(user: current_user, company_ids: [ assignment.company_id ], include_user_companies: false) do |actor, locked_companies|
            locked_company = locked_companies[assignment.company_id] || raise(ActiveRecord::RecordNotFound)
            raise CompanyWriteAccessChanged unless actor.organization_admin? && actor.payroll_access_allowed? &&
              (actor.super_admin? || actor.organization_id == locked_company.organization_id)
            assignment.lock!
            before_values = assignment.attributes.slice("client_management", "expires_at", "granted_by_id")
            assignment.assign_attributes(attributes)
            assignment.granted_by = actor
            assignment.save!(context: :client_management_update)
            AuditLog.record!(
              user: actor, company_id: assignment.company_id, organization_id: locked_company.organization_id,
              action: "company_assignments#client_management_updated", record_type: "CompanyAssignment", record_id: assignment.id,
              metadata: { user_id: assignment.user_id, company_id: assignment.company_id, actor_id: actor.id,
                before_values: before_values, after_values: assignment.attributes.slice("client_management", "expires_at", "granted_by_id") },
              ip_address: request.remote_ip, request_id: request.request_id, event_category: "security"
            )
          end
          skip_default_audit_log!
          render json: { data: serialize_assignment(assignment) }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Validation failed", details: e.record.errors.messages }, status: :unprocessable_entity
        end

        # DELETE /api/v1/admin/company_assignments/:id
        def destroy
          assignment = scoped_assignments.find_by(id: params[:id])
          return render json: { error: "Assignment not found" }, status: :not_found unless assignment

          refused = false
          with_assignment_locks(user: assignment.user, company_ids: [ assignment.company_id ]) do |locked_user, _locked_companies|
            current_assignment = locked_user.company_assignments.find_by(id: assignment.id)
            next unless current_assignment

            if !current_assignment.company.practice_copy? && !locked_user.explicit_company_assignments?
              locked_user.update_column(:explicit_company_assignments, true)
            end
            had_effective_grant = locked_user.client? && locked_user.active? && locked_user.has_effective_client_grant?
            current_assignment.destroy!
            if had_effective_grant && !locked_user.has_effective_client_grant?
              refused = true
              raise ActiveRecord::Rollback
            end
          end

          if refused
            return render json: {
              error: "Cannot remove the last active client assignment from an active client portal user. Deactivate the login first.",
              code: "client_required"
            }, status: :unprocessable_entity
          end

          head :no_content
        end

        # PUT /api/v1/admin/company_assignments/bulk_update
        # Replaces all assignments for a given user
        def bulk_update
          user = scoped_users.find_by(id: params[:user_id])
          return render json: { error: "User not found" }, status: :not_found unless user

          company_ids = normalize_company_ids(params[:company_ids])
          unauthorized_ids = company_ids - assignable_company_ids
          if unauthorized_ids.any?
            return render json: { error: "One or more companies are not accessible" }, status: :forbidden
          end

          refused = false
          with_assignment_locks(user: user, company_ids: company_ids) do |locked_user, locked_companies|
            had_effective_grant = locked_user.client? && locked_user.active? && locked_user.has_effective_client_grant?
            existing_assignments = locked_user.company_assignments.includes(:company).to_a
            retained_assignments = existing_assignments.select { |assignment| company_ids.include?(assignment.company_id) }
            new_company_ids = company_ids - existing_assignments.map(&:company_id)

            retained_assignments.each do |assignment|
              assignment.user = locked_user
              raise ActiveRecord::RecordInvalid, assignment unless assignment.valid?
            end
            # This endpoint replaces the full membership list, including
            # expired grants. Retained grants keep their original metadata.
            removing_operating = (existing_assignments - retained_assignments).any? { |assignment| !assignment.company.practice_copy? }
            adding_operating = new_company_ids.any? { |cid| locked_companies[cid]&.operating? }
            if (removing_operating || adding_operating) && !locked_user.explicit_company_assignments?
              locked_user.update_column(:explicit_company_assignments, true)
            end
            (existing_assignments - retained_assignments).each(&:destroy!)
            new_company_ids.each do |cid|
              company = locked_companies[cid] || raise(ActiveRecord::RecordNotFound)
              locked_user.company_assignments.create!(
                company: company,
                workspace_access_level: company.practice_copy? ? "operator" : nil,
                granted_by: current_user
              )
            end

            if had_effective_grant && !locked_user.has_effective_client_grant?
              refused = true
              raise ActiveRecord::Rollback
            end
          end

          if refused
            return render json: {
              error: "Choose at least one client for an active client portal user, or deactivate the login first.",
              code: "client_required"
            }, status: :unprocessable_entity
          end

          user.association(:company_assignments).reset

          render json: {
            data: user.company_assignments.includes(:company, :granted_by).map { |a| serialize_assignment(a) }
          }
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
        end

        private

        # Canonical lock order matching OrganizationCompanyTransfer and ModuleSwitch:
        #   Organization (FOR KEY SHARE, sorted by id)
        #   -> Company (FOR KEY SHARE, sorted by id)
        #   -> User (FOR UPDATE)
        #   -> CompanyAssignment / AuditLog
        def with_assignment_locks(user:, company_ids:, include_user_companies: true)
          locked_company_ids = Array(company_ids)
          if include_user_companies
            locked_company_ids += [ user.company_id ] + user.company_assignments.pluck(:company_id)
          end
          locked_company_ids = locked_company_ids.compact.uniq.sort

          expected_org_ids = if current_user&.super_admin?
            ([ user.organization_id, current_user.organization_id ] +
              Company.where(id: locked_company_ids).pluck(:organization_id)).compact.uniq.sort
          else
            [ user.organization_id, current_user&.organization_id ].compact.uniq.sort
          end

          CompanyAssignment.transaction do
            Organization.where(id: expected_org_ids).order(:id).lock("FOR KEY SHARE").load if expected_org_ids.any?
            locked_companies = if locked_company_ids.any?
              Company.where(id: locked_company_ids).order(:id).lock("FOR KEY SHARE").to_a
            else
              []
            end

            if locked_companies.any? { |company| !expected_org_ids.include?(company.organization_id) }
              raise ModuleSwitch::OrganizationChanged,
                "Company organization changed while acquiring assignment locks"
            end

            locked_user = User.lock.find(user.id)
            if locked_user.organization_id.present? && !expected_org_ids.include?(locked_user.organization_id)
              raise ModuleSwitch::OrganizationChanged,
                "User ##{locked_user.id} organization changed while acquiring assignment locks"
            end

            yield locked_user, locked_companies.index_by(&:id)
          end
        end

        def rls_system_reason
          "Manage authorized company assignments and organization audit"
        end

        def scoped_users
          scope = User.where(role: ASSIGNABLE_USER_ROLES)
          return scope if current_user&.super_admin?

          scope.where(organization_id: current_user&.organization_id)
        end

        def scoped_assignments
          scope = CompanyAssignment.includes(:user, :company, :granted_by)
                                   .joins(:user)
                                   .where(users: { role: ASSIGNABLE_USER_ROLES })
                                   .where(company_id: assignable_company_ids)
          return scope if current_user&.super_admin?

          scope.where(users: { organization_id: current_user&.organization_id })
        end

        def assignable_company_ids
          @assignable_company_ids ||= current_user.accessible_company_ids
        end

        def normalize_company_ids(raw_ids)
          Array(raw_ids).filter_map do |value|
            next if value.blank?

            value.to_i
          end.uniq
        end

        def assignment_params
          params.require(:company_assignment).permit(:user_id, :company_id, :workspace_access_level, :expires_at)
        end

        def serialize_assignment(assignment)
          {
            id: assignment.id,
            user_id: assignment.user_id,
            user_name: assignment.user.name,
            user_email: assignment.user.email,
            company_id: assignment.company_id,
            company_name: assignment.company.name,
            test_workspace: assignment.company.practice_copy?,
            workspace_access_level: assignment.workspace_access_level,
            client_management: assignment.client_management,
            expires_at: assignment.expires_at,
            granted_by_id: assignment.granted_by_id,
            granted_by_name: assignment.granted_by&.name,
            created_at: assignment.created_at
          }
        end
      end
    end
  end
end
