# frozen_string_literal: true

module Api
  module V1
    module Admin
      class OrganizationsController < BaseController
        include InvitationDeliveryOutcome
        include PlatformEntitlements::Locking
        include RecentVerification
        include StaffSeatLimitHandling

        DEFAULT_INITIAL_ENTITLEMENT_REASON = "Initial organization provisioning"
        INITIAL_ENTITLEMENT_PARAM_KEYS = %w[
          entitlements enabled_module_keys enforcement_mode limits
          staff_seat_limit seasonal_seat_limit seasonal_seats_active_until
          custom_domain_limit entitlement_reason reason
        ].freeze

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
          raw_org = params.require(:organization)
          demo = demo_organization_requested?(raw_org)
          return if performed?

          # A demo organization is chosen only here and stays one (#970).
          if demo
            require_direct_second_factor_verification!(
              impersonation_error: "Exit Sign in as before creating a demo organization.",
              enrollment_message: "Set up two-step sign-in on your own account before creating a demo organization."
            )
            return if performed?
          end

          explicit_entitlements = explicit_initial_entitlements_requested?(raw_org)
          if explicit_entitlements
            require_direct_second_factor_verification!(
              impersonation_error: "Exit Sign in as before assigning initial organization entitlements.",
              enrollment_message: "Set up two-step sign-in on your own account before assigning initial organization entitlements."
            )
            return if performed?
          end

          entitlement_config = parse_initial_entitlement_config(raw_org, explicit: explicit_entitlements)
          return unless entitlement_config

          permitted = create_params
          admin_attrs = permitted.delete(:admin)
          primary_company_name = permitted.delete(:primary_company_name).presence || permitted[:name]

          organization = nil
          primary_company = nil
          admin_user = nil
          ActiveRecord::Base.transaction do
            organization = Organization.create!(permitted.merge(demo: demo))
            record_demo_organization_created!(organization) if demo
            primary_company = build_primary_company!(organization, primary_company_name)
            organization.update!(primary_company: primary_company)
            assigner = PlatformEntitlements::InitialAssigner.new(
              actor: current_user,
              reason: entitlement_config[:reason]
            )
            assigner.assign_organization!(
              organization: organization,
              enforcement_mode: entitlement_config[:enforcement_mode],
              enabled_module_keys: entitlement_config[:enabled_module_keys],
              limits: entitlement_config[:limits],
              seasonal_seats_active_until: entitlement_config[:seasonal_seats_active_until]
            )
            assigner.assign_company!(
              company: primary_company,
              plan_key: PlatformPlanCatalog::DEFAULT_PLAN_KEY,
              enforcement_mode: entitlement_config[:enforcement_mode]
            )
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
          if org_params.key?(:demo)
            return render json: {
              error: "Demo is set when an organization is created and can't be changed.",
              code: "organization_demo_immutable"
            }, status: :unprocessable_entity
          end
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
          admin_user = nil
          seat_result = nil
          missing_primary_company = false

          ActiveRecord::Base.transaction do
            locked_org = OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
            primary_company = locked_org.primary_company
            unless primary_company
              missing_primary_company = true
              next
            end

            seat_result = PlatformEntitlements::StaffSeatEnforcer.new(
              organization: locked_org,
              actor: current_user,
              override_seat_limit: seat_limit_override_requested?,
              override_reason: seat_limit_override_reason
            ).check!(
              was_active: false,
              was_role: nil,
              will_be_active: true,
              will_be_role: "org_admin"
            )
            admin_user = build_org_admin!(locked_org, primary_company, admin_user_params)
            seat_result.record_override_audit!(target_user: admin_user, action_source: "organizations#create_admin_user")
          end

          if missing_primary_company
            return render json: { error: "Organization must have a primary company before admins can be invited" }, status: :unprocessable_entity
          end

          invitation_result = safe_invite_user(admin_user)
          invitation_delivery = invitation_delivery_response(admin_user, invitation_result)

          payload = {
            data: user_json(admin_user),
            **invitation_delivery
          }
          payload[:warnings] = seat_result.warnings if seat_result&.warnings&.any?
          render json: payload, status: :created
        rescue PlatformEntitlements::StaffSeatEnforcer::LimitReached => e
          render_staff_seat_limit_reached(e)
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
                                                   :source_organization_id, :enforcement_mode)
          transfer = company_transfer_for(input[:company_id], input[:billing_profile_id])
          destination = transfer.transfer!(name: input[:name], slug: input[:slug],
                                           expected_source_organization_id: input[:source_organization_id],
                                           actor: current_user, issuer_legal_name: input[:issuer_legal_name],
                                           enforcement_mode: input[:enforcement_mode])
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

        # Only an explicit true or false (boolean or string) is accepted.
        def demo_organization_requested?(raw_org)
          return false unless raw_org.key?(:demo)

          case raw_org[:demo]
          when true, "true" then true
          when false, "false" then false
          else
            render json: { error: [ "Demo must be true or false" ] }, status: :unprocessable_entity
            false
          end
        end

        def record_demo_organization_created!(organization)
          AuditLog.record!(
            user: current_user,
            organization_id: organization.id,
            company_id: nil,
            action: "organizations#demo_created",
            record_type: "Organization",
            record_id: organization.id,
            subject_name: organization.name,
            event_category: "security",
            metadata: { "demo" => true, "slug" => organization.slug }
          )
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

        def explicit_initial_entitlements_requested?(raw_org)
          return true if params.key?(:entitlements)
          return false unless raw_org.is_a?(ActionController::Parameters)

          INITIAL_ENTITLEMENT_PARAM_KEYS.any? { |key| raw_org.key?(key) }
        end

        def parse_initial_entitlement_config(raw_org, explicit:)
          unless explicit
            return {
              enforcement_mode: PlatformEntitlements::ENFORCED,
              enabled_module_keys: [],
              limits: {},
              seasonal_seats_active_until: nil,
              reason: DEFAULT_INITIAL_ENTITLEMENT_REASON
            }
          end

          raw_nested = if raw_org.is_a?(ActionController::Parameters) && raw_org.key?(:entitlements)
            raw_org[:entitlements]
          elsif params.key?(:entitlements)
            params[:entitlements]
          end
          unless raw_nested.nil? || raw_nested.is_a?(ActionController::Parameters) || raw_nested.is_a?(Hash)
            render json: { error: [ "Entitlements must be an object" ] }, status: :unprocessable_entity
            return nil
          end

          nested = if raw_nested.is_a?(ActionController::Parameters)
            raw_nested
          elsif raw_nested.is_a?(Hash)
            ActionController::Parameters.new(raw_nested)
          else
            ActionController::Parameters.new
          end

          raw_reason = nested[:reason] ||
            (raw_org.is_a?(ActionController::Parameters) ? (raw_org[:entitlement_reason] || raw_org[:reason]) : nil) ||
            params[:entitlement_reason] ||
            params[:reason]
          reason = raw_reason.is_a?(String) ? raw_reason.strip : ""
          if reason.blank?
            render json: { error: [ "Reason can't be blank" ], code: "entitlement_reason_required" }, status: :unprocessable_entity
            return nil
          end
          if reason.length > EntitlementVersioning::REASON_MAX_LENGTH
            render json: {
              error: [ "Reason is too long (maximum is #{EntitlementVersioning::REASON_MAX_LENGTH} characters)" ],
              code: "entitlement_reason_invalid"
            }, status: :unprocessable_entity
            return nil
          end

          enforcement_mode = (nested[:enforcement_mode].presence ||
            (raw_org.is_a?(ActionController::Parameters) ? raw_org[:enforcement_mode].presence : nil) ||
            PlatformEntitlements::ENFORCED).to_s

          raw_modules = if nested.key?(:enabled_module_keys)
            nested[:enabled_module_keys]
          elsif raw_org.is_a?(ActionController::Parameters) && raw_org.key?(:enabled_module_keys)
            raw_org[:enabled_module_keys]
          else
            []
          end
          enabled_module_keys = raw_modules.nil? ? [] : raw_modules

          raw_limits = if nested.key?(:limits)
            nested[:limits]
          elsif raw_org.is_a?(ActionController::Parameters) && raw_org.key?(:limits)
            raw_org[:limits]
          end

          limits = if raw_limits.nil?
            {}
          elsif raw_limits.is_a?(ActionController::Parameters)
            raw_limits.to_unsafe_h.stringify_keys.transform_values { |value| coerce_integer_limit(value) }
          elsif raw_limits.is_a?(Hash)
            raw_limits.stringify_keys.transform_values { |value| coerce_integer_limit(value) }
          else
            render json: { error: [ "Limits must be an object" ] }, status: :unprocessable_entity
            return nil
          end

          %w[staff_seat_limit seasonal_seat_limit custom_domain_limit].each do |limit_key|
            if nested.key?(limit_key)
              limits[limit_key] = coerce_integer_limit(nested[limit_key])
            elsif raw_org.is_a?(ActionController::Parameters) && raw_org.key?(limit_key)
              limits[limit_key] = coerce_integer_limit(raw_org[limit_key])
            end
          end

          raw_until = if nested.key?(:seasonal_seats_active_until)
            nested[:seasonal_seats_active_until]
          elsif raw_org.is_a?(ActionController::Parameters) && raw_org.key?(:seasonal_seats_active_until)
            raw_org[:seasonal_seats_active_until]
          end
          seasonal_seats_active_until = parse_optional_iso_date(raw_until, field: "seasonal_seats_active_until")
          return nil if seasonal_seats_active_until == :invalid

          {
            enforcement_mode: enforcement_mode,
            enabled_module_keys: enabled_module_keys,
            limits: limits,
            seasonal_seats_active_until: seasonal_seats_active_until,
            reason: reason
          }
        end

        def coerce_integer_limit(value)
          return nil if value.nil? || value == ""
          return value if value.is_a?(Integer)
          return value.strip.to_i if value.is_a?(String) && value.strip.match?(/\A-?\d+\z/)

          value
        end

        def parse_optional_iso_date(raw_value, field:)
          return nil if raw_value.blank?
          return raw_value if raw_value.is_a?(Date)

          text = raw_value.to_s.strip
          unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)
            render json: { error: [ "#{field.humanize} must be a YYYY-MM-DD date" ] }, status: :unprocessable_entity
            return :invalid
          end

          Date.iso8601(text)
        rescue Date::Error
          render json: { error: [ "#{field.humanize} must be a valid YYYY-MM-DD date" ] }, status: :unprocessable_entity
          :invalid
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
          # Client counts are firm totals of live payroll clients only (excluding demos and practice copies).
          live_companies = companies.select(&:live_payroll?)
          active_live_companies_count = live_companies.count(&:active?)
          admins = snapshot[:admins_by_org_id].fetch(organization.id, [])

          payload = {
            id: organization.id,
            name: organization.name,
            slug: organization.slug,
            status: organization.status,
            active: organization.status == "active",
            demo: organization.demo?,
            client_limit: organization.client_limit,
            clients_limit: organization.client_limit,
            unlimited_clients: organization.unlimited_clients?,
            primary_company_id: organization.primary_company_id,
            companies_count: live_companies.size,
            active_companies_count: active_live_companies_count,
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
