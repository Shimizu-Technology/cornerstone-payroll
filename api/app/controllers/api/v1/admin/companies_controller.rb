# frozen_string_literal: true

module Api
  module V1
    module Admin
      class CompaniesController < BaseController
        include RecentVerification

        STAFF_EDITABLE_COMPANY_FIELDS = %i[
          address_line1 address_line2 ssa_address_line1 ssa_address_line2 city state zip phone email filing_contact_name
        ].freeze
        PAYROLL_FILE_FORMAT_FIELDS = %i[payroll_intake_source_types payroll_intake_primary_portal_source].freeze
        ADMIN_EDITABLE_COMPANY_FIELDS = (
          %i[
            filing_contact_name kind_of_employer employment_code establishment_number name ein pay_frequency active address_line1 address_line2
            ssa_address_line1 ssa_address_line2 city state zip
            phone email bank_name bank_address check_stock_type check_offset_x check_offset_y
            next_check_number simple_payroll_register_enabled historical_payroll_enabled
            client_payroll_approval_required
          ] + [ "check_layout_config" ]
        ).freeze

        skip_before_action :enforce_company_access!, only: [ :index ]
        skip_before_action :enforce_test_workspace_access!, only: %i[
          index create new_client payday_preview migration_rehearsal_preview create_migration_rehearsal retry_migration_rehearsal
          training_replay_preview create_training_replay retry_training_replay
          test_workspace_preview create_test_workspace retry_test_workspace archive_test_workspace restore_test_workspace
          migration_promotion_preview create_migration_promotion_backup apply_migration_promotion
        ]
        skip_before_action :enforce_contained_company_safety!, only: %i[
          index create new_client payday_preview migration_rehearsal_preview create_migration_rehearsal retry_migration_rehearsal
          training_replay_preview create_training_replay retry_training_replay
          test_workspace_preview create_test_workspace retry_test_workspace archive_test_workspace restore_test_workspace
          migration_promotion_preview create_migration_promotion_backup apply_migration_promotion
        ]

        # GET /api/v1/admin/companies
        # Organization admins see their firm's companies; non-admin staff see assigned clients.
        def index
          accessible_ids = current_user&.accessible_company_ids || []
          companies = Company.where(id: accessible_ids).includes(:organization, :migration_source_company, :created_by).order(:name)
          companies = companies.where(active: true) if params[:active] == "true"

          company_ids = companies.pluck(:id)
          total_employee_counts = employee_counts_by_company(company_ids)
          active_employee_counts = employee_counts_by_company(company_ids, active_only: true)
          @company_creators = RecordCreator.for_companies(companies.to_a)

          render json: {
            companies: companies.map do |company|
              company_payload(
                company,
                total_employee_counts: total_employee_counts,
                active_employee_counts: active_employee_counts
              )
            end,
            can_manage_clients: current_user&.organization_admin? || false,
            can_view_client_management: staff_client_access?,
            can_switch_company: current_user&.organization_admin? || company_ids.length > 1,
            current_company_id: current_company_id
          }
        end

        # GET /api/v1/admin/companies/:id
        def show
          company = Company.find(params[:id])
          unless current_user&.can_access_company?(company.id)
            return render json: { error: "Not authorized" }, status: :forbidden
          end

          render json: { company: company_payload(company, detailed: true) }
        end

        # GET /api/v1/admin/companies/:id/intake_profile?on=YYYY-MM-DD
        def intake_profile
          company = authorize_intake_profile_company!
          return unless company

          as_of = parse_as_of_date
          return unless as_of

          render json: PayrollIntake::ProfileBuilder.new(company: company, on: as_of).call
        end

        # GET /api/v1/admin/companies/new_client
        # What the New client form says before anything is typed: how many
        # clients the firm has against its plan's limit, and who raises it.
        def new_client
          unless current_user&.organization_admin?
            return render json: { error: "Only admins can create companies" }, status: :forbidden
          end
          return render json: { error: "Your login isn't part of a firm." }, status: :unprocessable_entity unless current_user.organization

          render json: { client_capacity: NewClientCapacity.call(current_user.organization, viewer: current_user) }
        end

        # POST /api/v1/admin/companies/payday_preview
        # The first paydays the New client form's choices make, with the
        # firm's weekend and holiday rule. Nothing is saved.
        def payday_preview
          unless current_user&.organization_admin?
            return render json: { error: "Only admins can create companies" }, status: :forbidden
          end
          return render json: { error: "Your login isn't part of a firm." }, status: :unprocessable_entity unless current_user.organization

          # Nothing is saved, so nothing goes in the history either.
          @skip_default_audit_log = true
          plan = NewClientPaydays.plan(params.fetch(:pay_schedule, {}))
          company = Company.new(organization: current_user.organization, name: "New client")
          render json: {
            payday_preview: {
              summary: NewClientPaydays.summary(plan),
              first_period_start: plan.effective_on.iso8601,
              paydays: NewClientPaydays.preview(plan, company: company, actor: current_user)
            }
          }
        rescue NewClientPaydays::Invalid => e
          render json: { error: e.message, code: "pay_schedule_invalid" }, status: :unprocessable_entity
        rescue BusinessCalendar::UnsupportedYearError => e
          render json: { error: e.message, code: "pay_schedule_invalid" }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/companies
        # With pay_schedule (frequency, first_pay_date, pay_date_offset_days),
        # the client and its confirmed pay schedule are saved together or not
        # at all.
        def create
          unless current_user&.organization_admin?
            return render json: { error: "Only admins can create companies" }, status: :forbidden
          end

          payday_plan = NewClientPaydays.plan(params[:pay_schedule]) if params[:pay_schedule].present?

          requested_entitlements = requested_company_entitlement_params
          elevated_entitlements = elevated_company_entitlement_requested?(requested_entitlements)
          if elevated_entitlements
            unless StaffRolePolicy.allowed?(current_user, :manage_platform)
              return render json: {
                error: "Only platform administrators can assign non-base plans, paid add-ons, or custom entitlements.",
                code: "platform_admin_required"
              }, status: :forbidden
            end

            require_direct_second_factor_verification!(
              impersonation_error: "Exit Sign in as before assigning custom company entitlements.",
              enrollment_message: "Set up two-step sign-in on your own account before assigning custom company entitlements."
            )
            return if performed?
          end

          if requested_entitlements[:entitlements_invalid]
            return render json: { error: "Entitlements must be an object" }, status: :unprocessable_entity
          end
          if requested_entitlements[:limits_invalid]
            return render json: { error: "Limits must be an object" }, status: :unprocessable_entity
          end

          company = Company.new(company_params)
          company.organization = current_user.organization unless current_user.super_admin? && company.organization.present?

          company.check_stock_type ||= "top_check"
          company.check_offset_x ||= 0.0
          company.check_offset_y ||= 0.0
          company.next_check_number ||= 1001

          unless company.organization
            company.valid?
            return render json: { errors: company.errors.full_messages }, status: :unprocessable_entity
          end

          company.pay_frequency = payday_plan.frequency if payday_plan
          request_key = new_client_request_key
          organization = company.organization
          repeated = nil
          repeated_as_sent = nil
          # The firm's lock serializes a repeated Create (a double click, a
          # retry) behind the first: it then finds the first client's history
          # row by its request key and answers with that client.
          OrganizationLock.with_lock(organization.id, mode: "FOR NO KEY UPDATE") do
            repeated, repeated_as_sent = repeated_new_client(organization, request_key)
            next if repeated

            organization.save_company_within_client_limit!(company) do |locked_org, saved_company|
              assign_initial_company_entitlements!(
                locked_org: locked_org,
                company: saved_company,
                requested: requested_entitlements,
                elevated: elevated_entitlements
              )
              record_client_created!(saved_company, request_key)
              create_initial_pay_schedule!(saved_company, payday_plan) if payday_plan
            end
          end
          @skip_default_audit_log = true
          # The first try was saved but its answer never arrived, and the form
          # was changed before the next try: those changes aren't saved, so say so.
          if repeated && !repeated_as_sent
            return render json: {
              error: "“#{repeated.name}” was already added on your first try, but what you changed after that wasn't saved. " \
                "Press Cancel, then open #{repeated.name} from the list to make those changes.",
              code: "client_already_added",
              company_id: repeated.id
            }, status: :conflict
          end

          created = repeated || company
          @created_company_for_audit = created
          render json: {
            company: company_payload(created, detailed: true),
            pay_schedule: saved_pay_schedule_payload(created),
            repeated: repeated.present?
          }, status: repeated ? :ok : :created
        rescue NewClientPaydays::Invalid, CompanyPayScheduleChangeService::ChangeError => e
          render json: { error: e.message, code: "pay_schedule_invalid" }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render_company_record_invalid(e)
        rescue ActiveRecord::RecordNotUnique => e
          render_company_uniqueness_error(e)
        end

        # GET /api/v1/admin/companies/:id/migration_rehearsal_preview
        def migration_rehearsal_preview
          source = accessible_company!
          batch = selected_locked_batch(source)
          render json: { migration_rehearsal: MigrationRehearsal::Preview.new(source_company: source, batch: batch).call }
        end

        # POST /api/v1/admin/companies/:id/migration_rehearsal
        def create_migration_rehearsal
          source = accessible_company!
          company = MigrationRehearsal::Create.new(
            source_company: source,
            actor: current_user,
            name: params[:name],
            acknowledgement: params[:acknowledgement],
            batch: selected_locked_batch(source)
          ).call
          render json: { company: company_payload(company, detailed: true) }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # POST /api/v1/admin/companies/:id/retry_migration_rehearsal
        def retry_migration_rehearsal
          company = accessible_company!
          company = MigrationRehearsal::Retry.new(company: company, actor: current_user).call
          render json: { company: company_payload(company, detailed: true) }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # GET /api/v1/admin/companies/:id/training_replay_preview
        def training_replay_preview
          source = accessible_company!
          render json: { training_replay: TrainingReplay::Preview.new(source_company: source).call }
        end

        # POST /api/v1/admin/companies/:id/training_replay
        def create_training_replay
          source = accessible_company!
          company = TrainingReplay::Create.new(
            source_company: source,
            actor: current_user,
            name: params[:name],
            acknowledgement: params[:acknowledgement],
            assignments: training_replay_assignments
          ).call
          render json: { company: company_payload(company, detailed: true) }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # POST /api/v1/admin/companies/:id/retry_training_replay
        def retry_training_replay
          company = accessible_company!
          company = TrainingReplay::Retry.new(company: company, actor: current_user).call
          render json: { company: company_payload(company, detailed: true) }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # GET /api/v1/admin/companies/:id/test_workspace_preview
        def test_workspace_preview
          source = accessible_company!
          render json: {
            test_workspace: TestWorkspace::Preview.new(
              source_company: source,
              copy_mode: params[:copy_mode].presence || "all_committed",
              excluded_payrolls: params[:excluded_payrolls].presence || 2,
              cutoff_pay_period_id: params[:cutoff_pay_period_id]
            ).call
          }
        end

        # POST /api/v1/admin/companies/:id/test_workspace
        def create_test_workspace
          source = accessible_company!
          company = TestWorkspace::Create.new(
            source_company: source,
            actor: current_user,
            name: params[:name],
            acknowledgement: params[:acknowledgement],
            assignments: test_workspace_assignments,
            copy_mode: params[:copy_mode].presence || "all_committed",
            excluded_payrolls: params[:excluded_payrolls].presence || 2,
            cutoff_pay_period_id: params[:cutoff_pay_period_id],
            expiration_days: params[:expiration_days].presence || 90
          ).call
          render json: { company: company_payload(company, detailed: true) }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # POST /api/v1/admin/companies/:id/retry_test_workspace
        def retry_test_workspace
          company = accessible_company!
          company = TestWorkspace::Retry.new(company: company, actor: current_user).call
          render json: { company: company_payload(company, detailed: true) }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # POST /api/v1/admin/companies/:id/archive_test_workspace
        def archive_test_workspace
          company = accessible_company!
          company = TestWorkspace::Lifecycle.new(company: company, actor: current_user).archive!
          render json: { company: company_payload(company, detailed: true) }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # POST /api/v1/admin/companies/:id/restore_test_workspace
        def restore_test_workspace
          company = accessible_company!
          company = TestWorkspace::Lifecycle.new(company: company, actor: current_user).restore!
          render json: { company: company_payload(company, detailed: true) }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # GET /api/v1/admin/companies/:id/migration_promotion_preview
        def migration_promotion_preview
          rehearsal = accessible_company!
          render json: { migration_promotion: MigrationPromotion::Preview.new(rehearsal: rehearsal).call }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # POST /api/v1/admin/companies/:id/migration_promotion_backup
        def create_migration_promotion_backup
          rehearsal = accessible_company!
          backup = MigrationPromotion::CreateBackup.new(
            rehearsal: rehearsal,
            actor: current_user,
            acknowledgement: params[:acknowledgement]
          ).call
          render json: { company: company_payload(backup, detailed: true) }, status: :accepted
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # POST /api/v1/admin/companies/:id/migration_promotion
        def apply_migration_promotion
          rehearsal = accessible_company!
          apply_args = {
            rehearsal: rehearsal,
            actor: current_user,
            acknowledgement: params[:acknowledgement],
            payment_dispositions: payment_disposition_params
          }
          if params[:replace_contact_employee_ids].present?
            apply_args[:replace_contact_employee_ids] = Array(params[:replace_contact_employee_ids])
          end
          periods = MigrationPromotion::Apply.new(**apply_args).call
          render json: {
            company: company_payload(rehearsal.migration_source_company.reload, detailed: true),
            promoted_pay_period_ids: periods.map(&:id)
          }
        rescue ActionController::ParameterMissing, ArgumentError, ActiveRecord::RecordInvalid => e
          render_service_errors(e)
        end

        # PATCH/PUT /api/v1/admin/companies/:id
        def update
          company = Company.find(params[:id])
          unless current_user&.can_access_company?(company.id)
            return render json: { error: "Not authorized" }, status: :forbidden
          end

          unless can_update_company?(company)
            return render json: { error: "Not authorized" }, status: :forbidden
          end

          full_management = full_company_management?(company)
          submitted_company = params.require(:company)
          changing_formats = PAYROLL_FILE_FORMAT_FIELDS.any? { |field| submitted_company.key?(field) }
          if changing_formats && !can_update_payroll_file_formats?(company)
            return render json: { error: "Client configuration access is required to change payroll file formats." }, status: :forbidden
          end
          if !changing_formats && (full_management ? company_params : staff_company_params).blank?
            return render json: { error: "No permitted client fields were provided" }, status: :unprocessable_entity
          end

          # Sign in as edits a client's details but never turns the client on
          # or off (config/support_session_access.yml); the unchanged value
          # a form sends back is dropped below, never written.
          if impersonated_session? && submitted_company.key?(:active) &&
              ActiveModel::Type::Boolean.new.cast(submitted_company[:active]) != company.active?
            return render json: { error: SupportSessionRefusal::ACCESS_MESSAGE, code: "impersonated" }, status: :forbidden
          end

          requesting_activation = submitted_company.key?(:active) &&
            ActiveModel::Type::Boolean.new.cast(submitted_company[:active]) == true

          ApplicationRecord.transaction(requires_new: true) do
            locked_organization = if requesting_activation
              OrganizationLock.acquire!(company.organization_id, mode: "FOR NO KEY UPDATE")
            end
            company = Company.lock("FOR UPDATE").find(company.id)
            if locked_organization && company.organization_id != locked_organization.id
              raise CompanyWriteAccessChanged
            end

            revalidate_current_company_write_access!(company: company,
              capability: full_management ? :manage_client_administration : nil)
            update_params = full_company_management?(company) ? company_params : staff_company_params
            update_params.delete(:active) if impersonated_session?
            if changing_formats
              revalidate_current_company_write_access!(company: company, capability: :manage_client_configuration)
              update_params.merge!(payroll_file_format_params(submitted_company))
            end
            before_updated_at = company.updated_at
            normalize_company_check_layout_config!(update_params, company)
            company.assign_attributes(update_params)
            if company.live_payroll? && !company.active_in_database && company.active?
              raise "OrganizationLock must be acquired before locking Company for activation" if locked_organization.nil?

              if locked_organization.client_limit.present? &&
                  PlatformEntitlements::Capacity.active_live_payroll_client_count(locked_organization) >= locked_organization.client_limit
                company.errors.add(:base, Organization::CLIENT_LIMIT_REACHED_MESSAGE)
                raise ActiveRecord::RecordInvalid, company
              end
            end
            disabling_approval = company.client_payroll_approval_required_in_database && !company.client_payroll_approval_required?
            if disabling_approval
              revalidate_current_company_write_access!(company: company, capability: :override_client_approval)
              require_direct_recent_verification!
              return if performed?
              reason = params.dig(:company, :client_approval_disable_reason)
              reason = reason.is_a?(String) ? reason.strip : ""
              unless PayrollReviewPackage::OVERRIDE_REASON_LENGTH.cover?(reason.length)
                return render json: { error: "Enter a reason of 10–500 characters to turn off client approval." }, status: :unprocessable_entity
              end

              reviews = PayrollReviewPackage.where(company_id: company.id)
              open_runs = company.pay_periods.where(status: %w[calculated approved])
                .or(company.pay_periods.where(status: "draft", id: reviews.select(:pay_period_id)))
              finalized_runs_with_review = company.pay_periods.where(status: "committed",
                id: reviews.where.not(published_at: nil).select(:pay_period_id))
              open_runs.or(finalized_runs_with_review).where(client_approval_retained: false)
                .update_all(client_approval_retained: true)
            end
            clear_active_printer_profile_if_calibration_changed(company)
            company.save!
            actual_fields = company.saved_changes.keys - [ "updated_at" ]
            name_only = actual_fields == [ "name" ]
            safe_changes = AuditRecordSnapshot.changes_for(company)
            AuditLog.record!(
              user: current_user, company_id: company.id, organization_id: company.organization_id,
              action: name_only ? "company#name_changed" : "companies#update",
              record_type: "Company", record_id: company.id, subject_name: company.name,
              metadata: safe_changes.merge(disabling_approval ? { client_approval_disable_reason: reason } : {}).merge(
                changed_fields: actual_fields, actual_changes: true, name_only: name_only,
                company_updated_at_before: before_updated_at&.utc&.iso8601(6),
                company_updated_at_after: company.updated_at.utc.iso8601(6)
              ), ip_address: request.remote_ip
            )
          end
          render json: { company: company_payload(company, detailed: true) }
        rescue ActiveRecord::RecordInvalid => e
          render_company_record_invalid(e)
        rescue InvalidPayrollFileFormats => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique => e
          render_company_uniqueness_error(e)
        end

        private

        class InvalidPayrollFileFormats < ArgumentError; end

        def payroll_file_format_params(submitted_company)
          sources, primary = submitted_company.values_at(*PAYROLL_FILE_FORMAT_FIELDS)
          unless sources.is_a?(Array) && sources.all? { |source| source.is_a?(String) && PayrollIntake::Registry.registered?(source) } &&
              submitted_company.key?(:payroll_intake_primary_portal_source) && (primary.nil? || primary.is_a?(String))
            raise InvalidPayrollFileFormats, "Send the enabled payroll formats and their primary portal format together."
          end

          portal_sources = sources.select { |key| PayrollIntake::Registry.fetch(key).portal_submittable? }
          unless portal_sources.include?(primary) || (portal_sources.empty? && primary.nil?)
            raise InvalidPayrollFileFormats, "Choose an enabled portal upload format as primary, or clear it when no portal formats are enabled."
          end

          submitted_company.slice(*PAYROLL_FILE_FORMAT_FIELDS)
            .permit(:payroll_intake_primary_portal_source, payroll_intake_source_types: [])
        end

        def rls_system_reason
          "Company administration spans authorized source and target companies"
        end

        # Inside the client's own transaction, under the firm lock: a schedule
        # the rules refuse raises, and nothing of the client is kept.
        NEW_CLIENT_REQUEST_KEY = /\A[A-Za-z0-9_-]{8,100}\z/
        NEW_CLIENT_REPEAT_WINDOW = 1.day

        # The form's key for one New client attempt; anything else is ignored.
        def new_client_request_key
          key = params[:request_key].to_s
          key.match?(NEW_CLIENT_REQUEST_KEY) ? key : nil
        end

        # A keyed fingerprint of what the form sent, so a repeat with changes is
        # told apart from the same form sent twice. No form value is kept in it.
        def new_client_form_digest
          sent = request.request_parameters.except("request_key", :request_key)
          key = Rails.application.key_generator.generate_key("companies/new_client_form", 32)
          OpenSSL::HMAC.hexdigest("SHA256", key, JSON.generate(sorted_form_values(sent)))
        end

        def sorted_form_values(value)
          case value
          when Hash then value.to_h { |key, item| [ key.to_s, sorted_form_values(item) ] }.sort.to_h
          when Array then value.map { |item| sorted_form_values(item) }
          else value
          end
        end

        # The first client this form made, and whether it was sent the same way.
        def repeated_new_client(organization, request_key)
          return unless request_key

          log = AuditLog.where(organization_id: organization.id, action: "companies#create", record_type: "companies", user_id: current_user.id)
            .where("created_at >= ?", NEW_CLIENT_REPEAT_WINDOW.ago)
            .where("metadata ->> 'request_key' = ?", request_key)
            .order(id: :desc).first
          client = log && organization.companies.find_by(id: log.record_id)
          client && [ client, log.metadata["form_digest"] == new_client_form_digest ]
        end

        # One "client created" row, written in the same transaction as the
        # client (a schedule's own history rows would otherwise hold back the
        # request's default row). It carries the form's request key.
        def record_client_created!(company, request_key)
          AuditLog.record!(
            actor: current_audit_actor,
            organization_id: company.organization_id,
            company_id: company.id,
            action: "companies#create",
            record_type: "companies",
            record_id: company.id,
            subject_name: company.name,
            metadata: {
              http_method: request.request_method,
              path: request.path,
              changed_fields: safe_changed_fields - %w[request_key],
              response_status: 201,
              request_key: request_key,
              form_digest: (new_client_form_digest if request_key)
            }.compact,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "activity"
          )
        end

        # What was saved: the schedule and its first paydays, from the same
        # code as the preview, so the confirmation never shows guessed dates.
        def saved_pay_schedule_payload(company)
          schedule = company.company_pay_schedules.where(confirmation_status: "confirmed").order(:effective_on).first
          return unless schedule && schedule.period_rule != "manual" && schedule.pay_date_rule != "manual"

          { frequency: schedule.frequency, first_period_start: schedule.effective_on.iso8601, paydays: NewClientPaydays.paydays(schedule) }
        end

        def create_initial_pay_schedule!(company, plan)
          CompanyPayScheduleChangeService.call!(
            company: company,
            actor: current_user,
            effective_on: plan.effective_on,
            schedule_attributes: plan.schedule_attributes,
            workweek_attributes: plan.workweek_attributes
          )
        rescue ActiveRecord::RecordInvalid => e
          raise NewClientPaydays::Invalid, e.record.errors.full_messages.to_sentence if e.record.is_a?(CompanyPaySchedule) || e.record.is_a?(CompanyWorkweek)

          raise
        end

        def render_company_record_invalid(error)
          messages = error.record.errors.full_messages
          if messages.include?(Organization::CLIENT_LIMIT_REACHED_MESSAGE)
            capacity, refusal = error.record.organization ? NewClientCapacity.refusal(error.record.organization, viewer: current_user) : [ nil, Organization::CLIENT_LIMIT_REACHED_MESSAGE ]
            render json: {
              error: refusal,
              errors: messages,
              code: "client_limit_reached",
              client_capacity: capacity
            }, status: :unprocessable_entity
          else
            render json: { errors: messages }, status: :unprocessable_entity
          end
        end

        def requested_company_entitlement_params
          raw_company = params[:company].is_a?(ActionController::Parameters) ? params[:company] : ActionController::Parameters.new
          raw_nested = if raw_company.key?(:entitlements)
            raw_company[:entitlements]
          elsif params.key?(:entitlements)
            params[:entitlements]
          end
          entitlements_invalid = !(raw_nested.nil? || raw_nested.is_a?(ActionController::Parameters) || raw_nested.is_a?(Hash))
          nested = if raw_nested.is_a?(ActionController::Parameters)
            raw_nested
          elsif raw_nested.is_a?(Hash)
            ActionController::Parameters.new(raw_nested)
          else
            ActionController::Parameters.new
          end

          addon_present = nested.key?(:addon_module_keys) || raw_company.key?(:addon_module_keys) || params.key?(:addon_module_keys)
          raw_addons = if nested.key?(:addon_module_keys)
            nested[:addon_module_keys]
          elsif raw_company.key?(:addon_module_keys)
            raw_company[:addon_module_keys]
          else
            params[:addon_module_keys]
          end
          addon_module_keys = if raw_addons.nil?
            []
          elsif raw_addons.is_a?(Array)
            raw_addons.compact_blank.map(&:to_s)
          else
            raw_addons
          end

          limits_present = nested.key?(:limits) || raw_company.key?(:limits)
          raw_limits = nested.key?(:limits) ? nested[:limits] : raw_company[:limits]
          limits_invalid = !(raw_limits.nil? || raw_limits.is_a?(ActionController::Parameters) || raw_limits.is_a?(Hash))
          limits = if raw_limits.is_a?(ActionController::Parameters)
            raw_limits.to_unsafe_h.stringify_keys.transform_values { |value| coerce_integer_limit(value) }
          elsif raw_limits.is_a?(Hash)
            raw_limits.stringify_keys.transform_values { |value| coerce_integer_limit(value) }
          else
            raw_limits
          end

          {
            entitlements_invalid: entitlements_invalid,
            plan_key: (nested[:plan_key].presence || raw_company[:plan_key].presence || params[:plan_key].presence)&.to_s,
            addon_module_keys_present: addon_present,
            addon_module_keys: addon_module_keys,
            payer_type: (nested[:payer_type].presence || raw_company[:payer_type].presence || params[:payer_type].presence)&.to_s,
            enforcement_mode: (nested[:enforcement_mode].presence || raw_company[:enforcement_mode].presence || params[:enforcement_mode].presence)&.to_s,
            limits_present: limits_present,
            limits_invalid: limits_invalid,
            limits: limits,
            reason: (nested[:reason] || raw_company[:entitlement_reason] || raw_company[:reason] || params[:entitlement_reason] || params[:reason]).to_s.strip.presence
          }
        end

        def elevated_company_entitlement_requested?(requested)
          non_base_plan = requested[:plan_key].present? && requested[:plan_key] != PlatformPlanCatalog::DEFAULT_PLAN_KEY
          has_addons = requested[:addon_module_keys_present] &&
            (requested[:addon_module_keys].is_a?(Array) ? requested[:addon_module_keys].any? : requested[:addon_module_keys].present?)
          custom_enforcement = requested[:enforcement_mode].present?
          custom_payer = requested[:payer_type].present? && requested[:payer_type] != "firm"
          custom_limits = requested[:limits_present] && requested[:limits].present?

          non_base_plan || has_addons || custom_enforcement || custom_payer || custom_limits
        end

        def assign_initial_company_entitlements!(locked_org:, company:, requested:, elevated:)
          return if company.practice_copy?

          org_view = PlatformEntitlements.for_organization(locked_org)
          return unless org_view.enforced? || elevated

          default_mode = org_view.enforced? ? PlatformEntitlements::ENFORCED : PlatformEntitlements::ADVISORY
          plan_key = elevated ? (requested[:plan_key].presence || PlatformPlanCatalog::DEFAULT_PLAN_KEY) : PlatformPlanCatalog::DEFAULT_PLAN_KEY
          addon_module_keys = elevated ? requested[:addon_module_keys] : []
          payer_type = elevated ? (requested[:payer_type].presence || "firm") : "firm"
          enforcement_mode = elevated ? (requested[:enforcement_mode].presence || default_mode) : default_mode
          limits = elevated ? (requested[:limits] || {}) : {}
          reason = elevated ? (requested[:reason].presence || "Initial company provisioning") : "Initial company provisioning"

          PlatformEntitlements::InitialAssigner.new(actor: current_user, reason: reason).assign_company!(
            company: company,
            plan_key: plan_key,
            enforcement_mode: enforcement_mode,
            addon_module_keys: addon_module_keys,
            payer_type: payer_type,
            limits: limits
          )
        end

        def coerce_integer_limit(value)
          return nil if value.nil? || value == ""
          return value if value.is_a?(Integer)
          return value.strip.to_i if value.is_a?(String) && value.strip.match?(/\A-?\d+\z/)

          value
        end

        def render_company_uniqueness_error(error)
          constraint = error.cause&.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
          message = if constraint.in?(%w[index_live_companies_on_lower_subdomain_slug index_live_and_demo_companies_on_lower_subdomain_slug])
            "Subdomain slug is already taken by another company"
          else
            "EIN is already taken by another company"
          end
          render json: { errors: [ message ] }, status: :unprocessable_entity
        end

        # A newly created client is not the client selected before the request.
        def audit_company_id
          return @created_company_for_audit.id if action_name == "create" && @created_company_for_audit

          super
        end

        def company_params
          params.require(:company).permit(
            :filing_contact_name, :kind_of_employer, :employment_code, :establishment_number,
            :name, :ein, :pay_frequency, :active,
            :address_line1, :address_line2, :ssa_address_line1, :ssa_address_line2, :city, :state, :zip,
            :phone, :email,
            :bank_name, :bank_address,
            :check_stock_type, :check_offset_x, :check_offset_y,
            :next_check_number, :simple_payroll_register_enabled, :historical_payroll_enabled,
            :client_payroll_approval_required,
            check_layout_config: {}
          )
        end

        def training_replay_assignments
          params.permit(assignments: %i[user_id workspace_access_level]).fetch(:assignments, [])
        end

        def test_workspace_assignments
          params.permit(assignments: %i[user_id workspace_access_level]).fetch(:assignments, [])
        end

        def staff_company_params
          params.require(:company).permit(*STAFF_EDITABLE_COMPANY_FIELDS)
        end

        def normalize_company_check_layout_config!(update_params, company)
          target_stock_type = update_params[:check_stock_type].presence || company.check_stock_type
          stock_type_changed = update_params.key?(:check_stock_type) && target_stock_type.to_s != company.check_stock_type.to_s

          if update_params.key?(:check_layout_config)
            update_params[:check_layout_config] = CheckLayoutConfigSanitizer.call(
              stock_type: target_stock_type,
              config: update_params[:check_layout_config]
            )
          elsif stock_type_changed
            update_params[:check_layout_config] = {}
          end
        end

        def clear_active_printer_profile_if_calibration_changed(company)
          return unless company.will_save_change_to_check_stock_type? ||
            company.will_save_change_to_check_offset_x? ||
            company.will_save_change_to_check_offset_y? ||
            company.will_save_change_to_check_layout_config?

          company.active_printer_profile = nil
        end

        def company_creator_payload(company)
          return unless StaffRolePolicy.allowed?(current_user, :staff_workspace)
          return @company_creators[company.id] if @company_creators&.key?(company.id)

          RecordCreator.call(company)
        end

        def company_payload(company, detailed: false, total_employee_counts: nil, active_employee_counts: nil)
          payload = {
            creator: company_creator_payload(company),
            id: company.id,
            organization_id: company.organization_id,
            organization_name: company.organization.name,
            name: company.name,
            active: company.active,
            active_employees: active_employee_counts&.fetch(company.id, 0) || company.employees.active.count,
            total_employees: total_employee_counts&.fetch(company.id, 0) || company.employees.not_w9_intake.count,
            pay_frequency: company.pay_frequency,
            historical_payroll_enabled: company.historical_payroll_enabled,
            client_capabilities: StaffRolePolicy.capabilities_for(current_user, company: company),
            client_management: StaffRolePolicy.client_management_allowed?(current_user, company),
            client_payroll_approval_required: company.client_payroll_approval_required,
            **CompanyWorkspacePresentation.fields(company, manifest: true)
          }
          company_type = CompanyWorkspacePresentation.company_type(company, viewer: current_user)
          payload[:company_type] = company_type if company_type

          if detailed
            payload.merge!(
              payroll_intake_source_types: company.payroll_intake_source_types,
              payroll_intake_primary_portal_source: company.payroll_intake_primary_portal_source,
              address_line1: company.address_line1,
              address_line2: company.address_line2,
              ssa_address_line1: company.ssa_address_line1,
              ssa_address_line2: company.ssa_address_line2,
              city: company.city,
              state: company.state,
              zip: company.zip,
              ein: company.ein,
              filing_contact_name: company.filing_contact_name, kind_of_employer: company.kind_of_employer, employment_code: company.employment_code, establishment_number: company.establishment_number,
              phone: company.phone,
              email: company.email,
              bank_name: company.bank_name,
              bank_address: company.bank_address,
              check_stock_type: company.check_stock_type,
              check_offset_x: company.check_offset_x,
              check_offset_y: company.check_offset_y,
              check_layout_config: company.check_layout_config || {},
              next_check_number: company.next_check_number,
              simple_payroll_register_enabled: company.simple_payroll_register_enabled,
              historical_payroll_enabled: company.historical_payroll_enabled,
              client_payroll_approval_required: company.client_payroll_approval_required
            )
            if can_update_payroll_file_formats?(company)
              payload[:payroll_file_format_options] = PayrollIntake::Registry.all.map do |descriptor|
                { key: descriptor.key, label: descriptor.label, portal_submittable: descriptor.portal_submittable? }
              end
            end
          end

          can_update = can_update_company?(company)
          payload[:organization_id] = company.organization_id
          payload[:can_update] = can_update
          payload[:editable_fields] = if can_update
            full_company_management?(company) ? ADMIN_EDITABLE_COMPANY_FIELDS.map(&:to_s) : STAFF_EDITABLE_COMPANY_FIELDS.map(&:to_s)
          else
            []
          end

          payload
        end

        # A test workspace's identity, status and bank/check setup stay with
        # organization admins (archive and restore are the status path), as a
        # Client management grant never applies to a test workspace either.
        def full_company_management?(company)
          return false if company.practice_copy? && !current_user&.organization_admin?

          StaffRolePolicy.allowed?(current_user, :manage_client_administration, company: company)
        end

        def can_update_company?(company)
          role_allows_update = current_user&.organization_admin? || staff_can_update_company?(company)
          return false unless role_allows_update

          TestWorkspaceAccessPolicy.allowed?(
            user: current_user,
            company: company,
            request_method: "PATCH",
            capability: :manage_client_configuration
          )
        end

        def can_update_payroll_file_formats?(company)
          can_update_company?(company) && StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: company)
        end

        def staff_client_access?
          current_user&.organization_admin? || current_user&.accountant? || current_user&.manager?
        end

        def staff_can_update_company?(company)
          staff_client_access? && current_user&.can_access_company?(company.id)
        end

        def employee_counts_by_company(company_ids, active_only: false)
          return {} if company_ids.empty?

          scope = Employee.where(company_id: company_ids).not_w9_intake
          scope = scope.active if active_only
          scope.group(:company_id).count
        end

        def accessible_company!
          company = Company.find(params[:id])
          raise ActiveRecord::RecordNotFound unless current_user&.can_access_company?(company.id)

          company
        end

        def authorize_intake_profile_company!
          raw_id = params[:id].to_s
          unless raw_id.match?(/\A[1-9]\d*\z/)
            render json: { error: "Company not found" }, status: :not_found
            return nil
          end

          company = Company.find_by(id: raw_id.to_i)
          unless company
            render json: { error: "Company not found" }, status: :not_found
            return nil
          end

          header_company_id = request.headers["X-Company-Id"].presence
          if header_company_id.present? && header_company_id.to_i != company.id
            render json: { error: "Company context does not match the requested client" }, status: :forbidden
            return nil
          end

          unless current_user&.can_access_company?(company.id)
            render json: { error: "Not authorized" }, status: :forbidden
            return nil
          end

          if company.test_workspace?
            unless TestWorkspaceAccessPolicy.allowed?(
              user: current_user,
              company: company,
              request_method: request.request_method,
              capability: StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name),
              controller_path: controller_path,
              action_name: action_name
            )
              render json: { error: company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action" }, status: :forbidden
              return nil
            end

            unless company.migration_rehearsal_status == "ready"
              render json: { error: "This test workspace is still being prepared. Try again after its verified copy is ready." }, status: :conflict
              return nil
            end
          end

          company
        end

        def parse_as_of_date
          return PayrollBusinessClock.today if params[:on].blank?

          raw = params[:on].to_s.strip
          unless raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)
            render json: { error: "Invalid date parameter 'on'. Expected YYYY-MM-DD." }, status: :unprocessable_entity
            return nil
          end

          Date.iso8601(raw)
        rescue Date::Error
          render json: { error: "Invalid date parameter 'on'. Expected YYYY-MM-DD." }, status: :unprocessable_entity
          nil
        end

        def payment_disposition_params
          dispositions = params.require(:payment_dispositions)
          unless dispositions.is_a?(ActionController::Parameters)
            raise ArgumentError, "Choose whether each rehearsal payroll was already paid or should be processed in Cornerstone"
          end

          dispositions.each_pair.to_h do |period_id, disposition|
            [ period_id.to_s, disposition.to_s ]
          end
        end

        def render_service_errors(error)
          messages = error.respond_to?(:record) && error.record ? error.record.errors.full_messages : [ error.message ]
          render json: { errors: messages }, status: :unprocessable_entity
        end

        def selected_locked_batch(company)
          return company.historical_import_batches.where(status: "locked").recent_first.first if params[:historical_import_batch_id].blank?

          company.historical_import_batches.where(status: "locked").find(params[:historical_import_batch_id])
        end
      end
    end
  end
end
