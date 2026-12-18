# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Saved "Payable to" names for standalone payments (Checks & payments
      # Phase D). Listing, picking and adding a new one from the create form
      # need payroll operations; renaming, changing the default type,
      # deactivating and reactivating need client check settings access
      # (StaffRolePolicy). A payment copies the name, so none of these ever
      # change a past payment's payable_to.
      class CheckPayeesController < BaseController
        before_action :set_payee, only: %i[update deactivate reactivate]
        # Real changes are audited explicitly under the client's organization.
        # A no-op (an existing payee named again, a repeated deactivate or
        # reactivate) changes nothing, and the generic request audit would file
        # the client's names under the actor's organization, so skip it.
        before_action :skip_default_audit_log!, only: %i[create update deactivate reactivate]

        # The client moved to another organization between reading it and
        # locking it. Nothing was saved; the next try locks the new one.
        rescue_from CheckWriteLock::Error do
          render json: { errors: [ "This client moved to another organization while you were saving. Nothing was saved. Try again." ] },
            status: :conflict
        end

        # GET /api/v1/admin/check_payees
        def index
          payees = CheckPayee.where(company_id: current_company_id).ordered
          payees = payees.active unless params[:include_inactive] == "true"
          if (query = params[:q].to_s.squish.presence)
            payees = payees.where("name ILIKE ?", "%#{CheckPayee.sanitize_sql_like(query)}%")
          end
          template_counts = CheckPaymentTemplate.active.where(company_id: current_company_id, check_payee_id: payees.select(:id))
            .group(:check_payee_id).count

          render json: {
            check_payees: payees.map { |payee| payee_payload(payee, active_templates: template_counts[payee.id] || 0) },
            can_manage: can_manage?
          }
        end

        # POST /api/v1/admin/check_payees
        # "Add new" from the create form. Naming an active saved payee again
        # returns that payee instead of a second one.
        def create
          created = nil
          payee = CheckPayee.transaction do
            lock_company_and_revalidate_write_access!
            existing = CheckPayee.where(company_id: current_company_id).named(payee_params[:name]).lock.first
            if existing&.active?
              existing
            else
              created = CheckPayee.create!(payee_params.merge(company_id: current_company_id, created_by_user: current_user,
                updated_by_user: current_user))
              audit!(created, "check_payees.created", name: created.name, default_check_type: created.default_check_type)
              created
            end
          end

          render json: { check_payee: payee_payload(payee), existing: created.nil? }, status: created ? :created : :ok
        rescue ActiveRecord::RecordInvalid => e
          render_invalid(e.record)
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Name is already a saved payee" ] }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/check_payees/:id
        def update
          CheckPayee.transaction do
            lock_company_and_revalidate_write_access!
            @payee.lock!
            @payee.assign_attributes(payee_params)
            changes = @payee.changes_to_save.except("updated_by_user_id", "updated_at")
            # An unchanged save writes nothing: no new editor, no timestamp.
            if changes.any?
              @payee.updated_by_user = current_user
              @payee.save!
              audit!(@payee, "check_payees.updated", changes: changes)
            end
          end

          render json: { check_payee: payee_payload(@payee) }
        rescue ActiveRecord::RecordInvalid => e
          render_invalid(e.record)
        rescue ActiveRecord::RecordNotUnique
          render json: { errors: [ "Name is already a saved payee" ] }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/check_payees/:id/deactivate
        def deactivate
          CheckPayee.transaction do
            lock_company_and_revalidate_write_access!
            @payee.lock!
            names = @payee.templates.active.ordered.pluck(:name)
            if names.any?
              raise ArgumentError, "Deactivate the templates that use this payee first: #{names.join(', ')}"
            end

            if @payee.active?
              @payee.update!(active: false, deactivated_at: Time.current, updated_by_user: current_user)
              audit!(@payee, "check_payees.deactivated")
            end
          end

          render json: { check_payee: payee_payload(@payee) }
        rescue ArgumentError => e
          render json: { errors: [ e.message ] }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/check_payees/:id/reactivate
        def reactivate
          CheckPayee.transaction do
            lock_company_and_revalidate_write_access!
            @payee.lock!
            unless @payee.active?
              @payee.update!(active: true, deactivated_at: nil, updated_by_user: current_user)
              audit!(@payee, "check_payees.reactivated")
            end
          end

          render json: { check_payee: payee_payload(@payee) }
        end

        private

        def set_payee
          @payee = CheckPayee.where(company_id: current_company_id).find_by(id: params[:id])
          render json: { error: "Saved payee not found" }, status: :not_found unless @payee
        end

        def payee_params
          params.require(:check_payee).permit(:name, :default_check_type)
        end

        # The check write lock first (organization FOR KEY SHARE, then the
        # company), the order every check writer and an organization transfer
        # use, so an audited write here can't deadlock with a transfer that
        # holds the organization. Then reload the company and revalidate, so
        # a workspace sealed, archived or otherwise changed after the
        # request's first authorization is seen here. Company before payee or
        # template, the same order the seeder uses.
        def lock_company_and_revalidate_write_access!
          raise CompanyWriteAccessChanged unless current_company

          CheckWriteLock.lock!(company_id: current_company.id)
          current_company.reload
          revalidate_current_company_write_access!
        end

        # True only when a write would be allowed: the capability and, on a
        # practice copy, the workspace's write rules (a read-only copy says no).
        def can_manage?
          !Current.view_as_grant &&
            StaffRolePolicy.allowed?(current_user, :manage_client_check_settings, company: current_company) &&
            TestWorkspaceAccessPolicy.allowed?(user: current_user, company: current_company, request_method: "PATCH",
              capability: :manage_client_check_settings)
        end

        def payee_payload(payee, active_templates: nil)
          payload = {
            id: payee.id,
            name: payee.name,
            default_check_type: payee.default_check_type,
            active: payee.active,
            deactivated_at: payee.deactivated_at&.iso8601,
            created_at: payee.created_at.iso8601,
            updated_at: payee.updated_at.iso8601
          }
          active_templates.nil? ? payload : payload.merge(active_template_count: active_templates)
        end

        def render_invalid(record)
          render json: { errors: record.errors.full_messages }, status: :unprocessable_entity
        end

        def audit!(payee, action, **metadata)
          AuditLog.record!(organization_id: current_company.organization_id, company_id: current_company_id,
            action: action, record_type: "CheckPayee",
            record_id: payee.id, subject_name: payee.name, metadata: metadata)
        end
      end
    end
  end
end
