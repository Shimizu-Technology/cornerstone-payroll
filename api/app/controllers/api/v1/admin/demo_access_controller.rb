# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Settings → Demo access (DemoAccess). Admins who manage users see each
      # demo company they can open, its approved addresses and its "Only
      # allow listed addresses" switch. Every change is audited.
      class DemoAccessController < BaseController
        include SupportSessionRefusal

        before_action :require_admin!
        # Who may sign in to a demo is access: never changed under Sign in as.
        before_action :refuse_support_session!, only: %i[update create_email destroy_email]
        before_action :require_demo_company!, except: :index
        # DemoAccess records each change with the address and company.
        before_action :skip_default_audit_log!

        rescue_from DemoAccess::Error do |error|
          render json: { error: error.message }, status: :unprocessable_content
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          messages = error.record.errors.full_messages
          render json: { error: messages.first, errors: messages }, status: :unprocessable_content
        end

        # GET /api/v1/admin/demo_access
        def index
          companies = demo_companies.includes(:organization).order(:name).map do |company|
            { id: company.id, name: company.name, organization_name: company.organization&.name }
          end
          render json: { data: { companies: companies } }
        end

        # GET /api/v1/admin/demo_access/:company_id
        def show
          render json: { data: DemoAccess.summary(demo_company, viewer: current_user) }
        end

        # PATCH /api/v1/admin/demo_access/:company_id
        def update
          value = params[:only_listed_addresses]
          DemoAccess.set_only_listed!(company: demo_company, value: value.in?([ true, false ]) ? value : nil, actor: current_user)
          render json: { data: DemoAccess.summary(demo_company, viewer: current_user) }
        end

        # POST /api/v1/admin/demo_access/:company_id/emails
        def create_email
          email = params[:email]
          DemoAccess.add!(company: demo_company, email: email.is_a?(String) ? email : nil, actor: current_user)
          render json: { data: DemoAccess.summary(demo_company, viewer: current_user) }, status: :created
        end

        # DELETE /api/v1/admin/demo_access/:company_id/emails/:id
        def destroy_email
          id = params[:id].to_s
          raise ActiveRecord::RecordNotFound unless bigint_id?(id)

          DemoAccess.remove!(company: demo_company, approval_id: id.to_i, actor: current_user)
          render json: { data: DemoAccess.summary(demo_company, viewer: current_user) }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "That address is no longer on this demo's list. Refresh to see the current list." }, status: :not_found
        end

        private

        def demo_companies
          Company.demo.where(id: current_user.accessible_company_ids)
        end

        def demo_company
          return @demo_company if defined?(@demo_company)

          id = params[:company_id].to_s
          @demo_company = (demo_companies.find_by(id: id.to_i) if bigint_id?(id))
        end

        def bigint_id?(id)
          id.match?(/\A[1-9]\d{0,18}\z/) && id.to_i <= 2**63 - 1
        end

        def require_demo_company!
          render json: { error: "Demo company not found." }, status: :not_found unless demo_company
        end

        # Reads and writes run in the selected demo's own tenant scope.
        def rls_company_id
          action_name == "index" ? nil : demo_company&.id
        end
      end
    end
  end
end
