# frozen_string_literal: true

module Api
  module V1
    module Admin
      class OrganizationsController < BaseController
        include InvitationDeliveryOutcome
        include PlatformEntitlements::Locking
        skip_before_action :enforce_company_access!
        before_action :require_super_admin!
        before_action :set_organization, only: [ :show, :update, :create_admin_user ]

        # GET /api/v1/admin/organizations
        def index
          page = [ params.fetch(:page, 1).to_i, 1 ].max
          per_page = params.fetch(:per_page, 50).to_i.clamp(1, 100)
          total_count = Organization.count
          organizations = Organization
            .includes(:companies, :primary_company)
            .order(:name)
            .offset((page - 1) * per_page)
            .limit(per_page)

          render json: {
            data: serialize_organizations(organizations),
            meta: {
              current_page: page,
              page: page,
              per_page: per_page,
              total_count: total_count,
              total_pages: (total_count.to_f / per_page).ceil
            }
          }
        end

        # GET /api/v1/admin/organizations/:id
        def show
          render json: { data: serialize_organizations([ @organization ], detailed: true).first }
        end

        # POST /api/v1/admin/organizations
        def create
          permitted = create_params
          admin_attrs = permitted.delete(:admin)
          primary_company_name = permitted.delete(:primary_company_name).presence || permitted[:name]

          organization = nil
          primary_company = nil
          admin_user = nil
          ActiveRecord::Base.transaction do
            organization = Organization.create!(permitted)
            primary_company = build_primary_company!(organization, primary_company_name)
            organization.update!(primary_company: primary_company)
            admin_user = build_org_admin!(organization, primary_company, admin_attrs) if admin_attrs.present?
          end

          invitation_result = admin_user ? safe_invite_user(admin_user) : { success: false, error: nil }
          invitation_delivery = invitation_delivery_response(admin_user, invitation_result)

          render json: {
            data: serialize_organizations([ organization.reload ], detailed: true).first,
            admin_user: admin_user && user_json(admin_user),
            **invitation_delivery
          }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { error: [ "Organization slug is already taken" ] }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/organizations/:id
        def update
          org_params = params.require(:organization)
          permitted = update_params

          updated = false
          managed_by_entitlements = false
          ActiveRecord::Base.transaction do
            locked = lock_organization(@organization.id, mode: :for_no_key_update)
            if OrganizationEntitlement.exists?(organization_id: locked.id)
              if client_limit_change_requested?(org_params, current_limit: locked.client_limit)
                managed_by_entitlements = true
                next
              end

              permitted.delete(:client_limit)
            end

            updated = locked.update(permitted)
            @organization = locked
          end

          if managed_by_entitlements
            return render json: {
              error: "Client limits for this organization are managed through organization entitlements. " \
                "Update limits via organization entitlements instead.",
              code: "client_limit_managed_by_entitlements"
            }, status: :unprocessable_entity
          end

          if updated
            render json: { data: serialize_organizations([ @organization.reload ], detailed: true).first }
          else
            render json: { error: @organization.errors.full_messages }, status: :unprocessable_entity
          end
        end

        # POST /api/v1/admin/organizations/:id/admin_users
        def create_admin_user
          primary_company = @organization.primary_company
          unless primary_company
            return render json: { error: "Organization must have a primary company before admins can be invited" }, status: :unprocessable_entity
          end

          admin_user = build_org_admin!(@organization, primary_company, admin_user_params)
          invitation_result = safe_invite_user(admin_user)
          invitation_delivery = invitation_delivery_response(admin_user, invitation_result)

          render json: {
            data: user_json(admin_user),
            **invitation_delivery
          }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # A separate path preserves an existing company's payroll ids and history.
        # The ordinary create action always creates a new, empty company.
        def company_transfer_preview
          transfer = company_transfer_for(params[:company_id], params[:billing_profile_id])
          render json: { transfer: transfer.preview }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company or billing profile not found" }, status: :not_found
        end

        def transfer_company
          input = params.require(:transfer).permit(:company_id, :billing_profile_id, :name, :slug, :issuer_legal_name,
                                                   :source_organization_id)
          transfer = company_transfer_for(input[:company_id], input[:billing_profile_id])
          destination = transfer.transfer!(name: input[:name], slug: input[:slug],
                                           expected_source_organization_id: input[:source_organization_id],
                                           actor: current_user, issuer_legal_name: input[:issuer_legal_name])
          render json: { data: serialize_organizations([ destination.reload ], detailed: true).first }, status: :created
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Company or billing profile not found" }, status: :not_found
        rescue OrganizationCompanyTransfer::Conflict, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def rls_system_reason
          "Organization administration and audit"
        end

        def company_transfer_for(company_id, billing_profile_id)
          company = Company.find(company_id)
          profile = company.organization.invoice_billing_profiles.find(billing_profile_id) if billing_profile_id.present?
          OrganizationCompanyTransfer.new(company: company, billing_profile: profile)
        end

        def set_organization
          @organization = Organization.find_by(id: params[:id])
          return if @organization

          render json: { error: "Organization not found" }, status: :not_found
        end

        def create_params
          permitted = params.require(:organization).permit(
            :name,
            :slug,
            :status,
            :client_limit,
            :unlimited_clients,
            :primary_company_name,
            admin: [ :email, :name ]
          )
          if ActiveModel::Type::Boolean.new.cast(permitted.delete(:unlimited_clients))
            permitted[:client_limit] = nil
          elsif permitted.key?(:client_limit) && permitted[:client_limit].nil?
            permitted.delete(:client_limit)
          end
          permitted
        end

        def update_params
          permitted = params.require(:organization).permit(:name, :slug, :status, :client_limit, :unlimited_clients)
          if ActiveModel::Type::Boolean.new.cast(permitted.delete(:unlimited_clients))
            permitted[:client_limit] = nil
          elsif permitted.key?(:client_limit) && permitted[:client_limit].nil?
            permitted.delete(:client_limit)
          end
          permitted
        end

        def client_limit_change_requested?(org_params, current_limit:)
          has_unlimited = org_params.key?(:unlimited_clients)
          has_limit = org_params.key?(:client_limit)
          return false unless has_unlimited || has_limit

          unlimited = has_unlimited ? ActiveModel::Type::Boolean.new.cast(org_params[:unlimited_clients]) : nil
          return !current_limit.nil? if unlimited == true
          return true if unlimited == false && current_limit.nil?
          return false unless has_limit

          raw_limit = org_params[:client_limit]
          return false if raw_limit.nil?

          parsed = parse_strict_integer(raw_limit)
          parsed == :invalid || parsed != current_limit
        end

        def parse_strict_integer(value)
          return value if value.is_a?(Integer)
          return Integer(value.strip, 10) if value.is_a?(String) && value.strip.match?(/\A[+-]?\d+\z/)

          :invalid
        end

        def admin_user_params
          params.require(:user).permit(:email, :name)
        end

        def build_primary_company!(organization, name)
          Company.create!(
            organization: organization,
            name: name,
            pay_frequency: "biweekly",
            check_stock_type: "top_check",
            check_offset_x: 0.0,
            check_offset_y: 0.0,
            next_check_number: 1001
          )
        end

        def build_org_admin!(organization, company, attrs)
          email = attrs[:email].to_s.strip.downcase
          user = User.new(
            organization: organization,
            company: company,
            email: email,
            name: attrs[:name].presence || email.split("@").first.titleize,
            role: "org_admin",
            active: true,
            clerk_id: "pending_#{SecureRandom.uuid}",
            invitation_status: "pending",
            invited_by: current_user,
            invited_at: Time.current
          )
          user.save!
          user
        end

        def invite_user(user)
          PayrollInvitation.new.send_invite(user, redirect_url: invitation_redirect_url, actor: current_user)
        end

        def safe_invite_user(user)
          invite_user(user)
        rescue ActiveRecord::RecordInvalid => e
          { success: false, error: "Invitation could not be saved locally: #{e.record.errors.full_messages.join(', ')}" }
        end

        def organization_json(organization, detailed: false)
          snapshot = organization_serializer_snapshot
          companies = organization.companies.sort_by(&:name)
          # Client counts are firm totals, so a demo company is listed but not counted.
          counted = companies.reject(&:demo?)
          admins = snapshot[:admins_by_org_id].fetch(organization.id, [])

          payload = {
            id: organization.id,
            name: organization.name,
            slug: organization.slug,
            status: organization.status,
            active: organization.status == "active",
            client_limit: organization.client_limit,
            clients_limit: organization.client_limit,
            unlimited_clients: organization.unlimited_clients?,
            primary_company_id: organization.primary_company_id,
            companies_count: counted.size,
            active_companies_count: counted.count(&:active),
            users_count: snapshot[:users_count_by_org_id].fetch(organization.id, 0),
            org_admins: admins.map { |user| user_json(user) },
            created_at: organization.created_at,
            updated_at: organization.updated_at
          }

          if detailed
            payload[:companies] = companies.map do |company|
              {
                id: company.id,
                name: company.name,
                active: company.active,
                pay_frequency: company.pay_frequency
              }
            end
          end

          payload
        end

        def serialize_organizations(organizations, detailed: false)
          organization_ids = organizations.map(&:id)
          @organization_serializer_snapshot = {
            users_count_by_org_id: User.where(organization_id: organization_ids).group(:organization_id).count,
            admins_by_org_id: User
              .where(organization_id: organization_ids, role: User.roles.values_at("admin", "org_admin").compact)
              .order(:name)
              .group_by(&:organization_id)
          }
          organizations.map { |organization| organization_json(organization, detailed: detailed) }
        ensure
          @organization_serializer_snapshot = nil
        end

        def organization_serializer_snapshot
          @organization_serializer_snapshot ||= {
            users_count_by_org_id: User.where(organization_id: @organization&.id).group(:organization_id).count,
            admins_by_org_id: User
              .where(organization_id: @organization&.id, role: User.roles.values_at("admin", "org_admin").compact)
              .order(:name)
              .group_by(&:organization_id)
          }
        end

        def user_json(user)
          {
            id: user.id,
            email: user.email,
            name: user.name,
            role: user.role,
            organization_id: user.organization_id,
            company_id: user.company_id,
            active: user.active,
            invitation_status: user.invitation_status,
            invitation_pending: user.invitation_pending?,
            invited_at: user.invited_at,
            last_login_at: user.last_login_at,
            created_at: user.created_at,
            updated_at: user.updated_at
          }
        end
      end
    end
  end
end
