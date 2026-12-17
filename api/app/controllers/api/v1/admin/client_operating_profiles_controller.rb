# frozen_string_literal: true

module Api
  module V1
    module Admin
      class ClientOperatingProfilesController < BaseController
        before_action :load_and_authorize_target_company!

        # GET /api/v1/admin/companies/:company_id/operating_profile?on=YYYY-MM-DD
        def show
          as_of = parse_as_of_date
          return unless as_of

          render json: profile_payload(as_of)
        end

        def update
          return update_primary_hours_source if params.key?(:primary_hours_source)

          profile = ClientOperatingProfiles::UpdateService.new(
            company: @target_company,
            actor: current_user,
            effective_on: params[:effective_on],
            changes: params[:changes].try(:to_unsafe_h),
            reason: params[:reason],
            lock_version: params[:lock_version],
            reset_override_keys: params[:reset_override_keys],
            adopt_firm_defaults: adopt_firm_defaults_param
          ).call

          render json: profile_payload(PayrollBusinessClock.today).merge(saved: serialize_profile(profile))
        rescue ClientOperatingProfiles::UpdateService::Forbidden => error
          render json: { error: error.message }, status: :forbidden
        rescue ClientOperatingProfiles::UpdateService::Conflict, ActiveRecord::StaleObjectError => error
          render json: { error: error.message }, status: :conflict
        rescue ClientOperatingProfiles::UpdateService::Invalid, ActiveRecord::RecordInvalid => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def activate_lifecycle_mode
          unless StaffRolePolicy.allowed?(current_user, :manage_organization)
            return render json: { error: StaffRolePolicy.error_message(:manage_organization) }, status: :forbidden
          end

          if lifecycle_mode_locked?
            return render json: { error: "Employee lifecycle mode is locked until its milestone launches." }, status: :unprocessable_entity
          end

          result = ClientOperatingProfiles::LifecycleModeActivationService.activate!(
            company: @target_company,
            actor: current_user
          )
          case result.status
          when :activated, :already_active
            render json: profile_payload(PayrollBusinessClock.today).merge(
              activation_status: result.status.to_s,
              saved: serialize_profile(result.profile)
            )
          when :blocked
            render json: {
              error: result.preflight.error_messages.join(" "),
              blockers: result.preflight.blockers_hash,
              errors: result.preflight.error_messages,
              lifecycle_mode_activation_status: "blocked"
            }, status: :unprocessable_entity
          else
            render json: { error: "No scheduled Client-managed lifecycle mode is due for activation." }, status: :unprocessable_entity
          end
        end

        private

        def adopt_firm_defaults_param
          case params[:adopt_firm_defaults]
          when nil, false, "false" then false
          when true, "true" then true
          else params[:adopt_firm_defaults]
          end
        end

        def update_primary_hours_source
          @target_company.with_lock(requires_new: true) do
            actor = revalidate_current_company_write_access!(company: @target_company, capability: :manage_organization)
            editable = OperatingProfileCatalog.editable_keys_for(user: actor, company: @target_company)
            unless StaffRolePolicy.allowed?(actor, :payroll_operations) && editable.include?("hours_source")
              raise ClientOperatingProfiles::UpdateService::Forbidden, "You do not have permission to change the hours source."
            end
            if params.key?(:changes) || params.key?(:reset_override_keys) || params.key?(:adopt_firm_defaults)
              raise ClientOperatingProfiles::UpdateService::Invalid, "Save the primary hours source separately from payroll rules."
            end

            current = HoursSources::Configuration.new(@target_company)
            key = params[:primary_hours_source]
            reason = params[:reason].is_a?(String) && params[:reason].strip
            unless reason.present? && reason.length <= 2000
              raise ClientOperatingProfiles::UpdateService::Invalid, "Enter a reason for changing the primary hours source."
            end
            unless current.available_primary_keys.include?(key)
              raise ClientOperatingProfiles::UpdateService::Invalid, "Choose an enabled hours source."
            end
            unless current.primary == params[:expected_primary_hours_source]
              raise ClientOperatingProfiles::UpdateService::Conflict, "The primary hours source changed. Reload the operating profile."
            end
            unless current.primary == key
              @target_company.update!(
                primary_hours_source: key,
                legacy_run_hours_source: @target_company.legacy_run_hours_source || current.primary
              )
              AuditLog.record!(
                user: actor, company_id: @target_company.id, organization_id: @target_company.organization_id,
                action: "company.primary_hours_source", record_type: "Company", record_id: @target_company.id,
                subject_name: @target_company.name, event_category: "configuration",
                metadata: { before: params[:expected_primary_hours_source], after: key, reason: reason }
              )
            end
          end

          render json: profile_payload(PayrollBusinessClock.today)
        end

        def rls_company_id
          raw_id = params[:company_id].to_s
          return unless raw_id.match?(/\A[1-9]\d{0,18}\z/) && raw_id.to_i <= 2**63 - 1

          raw_id if current_user&.can_access_company?(raw_id.to_i)
        end

        def profile_payload(as_of)
          features = CompanyFeatures.for(@target_company, on: as_of)
          effective = serialize_profile(features.profile, on: as_of)
          profiles = @target_company.client_operating_profiles.history_order.to_a
          available_dates = ClientOperatingProfiles::EffectiveDates.new(company: @target_company, latest: profiles.first).available
          scheduled = profiles.first if profiles.first && profiles.first.effective_on > as_of

          {
            as_of: as_of.iso8601,
            effective: effective,
            history: profiles.map { |profile| profile.id == features.profile.id ? effective : serialize_profile(profile) },
            lock_version: profiles.first&.lock_version || 0,
            available_effective_dates: available_dates.map(&:iso8601),
            today_forward_keys: ClientOperatingProfiles::TodayForwardWriter::KEYS,
            workbook_overtime_defaults: workbook_overtime_defaults(available_dates),
            workbook_setup: workbook_setup,
            hours_sources: HoursSources::Configuration.new(@target_company, on: as_of).payload,
            catalog: OperatingProfileCatalog.serialize,
            client_name: @target_company.name,
            offering_presets: OperatingProfileCatalog::OFFERING_PRESETS,
            locked_keys: OperatingProfileCatalog.locked_keys,
            connected_source_active: @target_company.time_tracking_sources.active.where(source_type: "aire_services").exists?,
            payroll_intake_source_types: @target_company.payroll_intake_source_types,
            editable_keys: OperatingProfileCatalog.editable_keys_for(user: current_user, company: @target_company),
            layered_settings: layered_settings(features, as_of),
            # The scheduled version as payroll will resolve it from its start,
            # so editing it starts from what a reset key inherits then, not the
            # option value it still stores (see explicit_override_keys).
            scheduled_layered_settings: scheduled &&
              layered_settings(CompanyFeatures.for(@target_company, on: scheduled.effective_on), scheduled.effective_on),
            employee_lifecycle_preflight: lifecycle_mode_locked? ? nil : ClientOperatingProfiles::LifecycleModePreflight.summary_for(@target_company, as_of: as_of)
          }
        end

        # The firm-defaultable settings with the layer each value comes from,
        # matching what payroll resolves: the pay-calculation settings through
        # the profile's intake format (PayrollIntake::EffectiveSettings), the
        # portal preferences through CompanyFeatures. inherited_value is what a
        # reset would resolve to, by the same route.
        def layered_settings(features, as_of)
          resolver = features.config_resolver
          format = features.profile.effective_intake_rules_format
          intake = if format.present? && PayrollIntake::Registry.keys.include?(format)
            PayrollIntake::EffectiveSettings.for(company: @target_company, source_type: format, on: as_of,
              preloaded_profile: features.persisted? ? features.profile : nil)
          end
          firm_default = resolver.organization_default
          {
            legacy_pinned: !resolver.layered?,
            intake_format: intake&.source_type,
            firm_default: firm_default&.serialize,
            settings: PlatformConfigCatalog::SETTING_KEYS.map do |key|
              option = PlatformConfigCatalog.option_for(key)
              resolution = resolver.resolve(key)
              intake_field = ClientOperatingProfiles::ResolvedSettings::INTAKE_FIELDS[key]
              value, provenance, inherited = if intake_field && intake
                [ intake.public_send(intake_field), intake.provenance.fetch(key),
                  PayrollIntake::EffectiveSettings.inherited_value(company: @target_company, source_type: intake.source_type,
                    resolver: resolver, key: key, on: as_of) ]
              else
                [ resolution.value, resolution.provenance, resolver.inherited(key).value ]
              end
              {
                key: key, label: OperatingProfileCatalog.fetch(key).label, option_key: option.key,
                owning_module: option.owning_module, pay_calc: option.pay_calc, value: value,
                provenance: PlatformConfigCatalog.label(provenance), provenance_key: provenance.to_s,
                explicit_override: resolver.layered? && resolver.explicit?(key), inherits: resolver.inherits?(key),
                firm_default_value: firm_default&.defines?(key) ? firm_default.value_for(key) : nil,
                inherited_value: inherited
              }
            end
          }
        end

        def workbook_overtime_defaults(dates)
          dates.each_with_object({}) do |date, result|
            defaults = PayrollIntake::EffectiveSettings.period_totals_workbook_defaults(
              company: @target_company, source_type: "cornerstone_workbook", start_date: date
            )
            result[date.iso8601] = defaults if defaults
          end
        end

        def workbook_setup
          drafts = @target_company.pay_periods.where(status: "draft", cycle: "regular", run_purpose: "regular")
            .includes(:company_workweek, :company_pay_schedule).order(:start_date, :id).group_by(&:start_date)
          {
            portal_selected: @target_company.portal_submittable_intake_descriptor&.key == "cornerstone_workbook",
            earliest_draft_date: drafts.keys.first,
            drafts: drafts.transform_values { |periods| workbook_draft_setup(periods.first) }
          }
        end

        def workbook_draft_setup(period)
          source = "cornerstone_workbook"
          settings = PayrollIntake::EffectiveSettings.for(company: @target_company, pay_period: period, source_type: source)
          workweek_problem = begin
            PayrollIntake::WorkweekEvidence.new(
              pay_period: period, overtime_mode: settings.overtime_mode, workweek_alignment: settings.workweek_alignment
            ).capture!
            nil
          rescue ArgumentError => error
            error.message
          end
          { workweek_problem: workweek_problem }
        end

        def lifecycle_mode_locked?
          CompanyFeatures::LOCKED_OFF.include?("client_portal.employee_lifecycle_mode")
        end

        def audit_company_id
          @target_company&.id || super
        end

        def load_and_authorize_target_company!
          raw_company_id = params[:company_id].to_s
          unless raw_company_id.match?(/\A[1-9]\d*\z/)
            return render json: { error: "Company not found" }, status: :not_found
          end

          @target_company = Company.find_by(id: raw_company_id.to_i)
          unless @target_company
            return render json: { error: "Company not found" }, status: :not_found
          end

          header_company_id = request.headers["X-Company-Id"].presence
          if header_company_id.present? && header_company_id.to_i != @target_company.id
            return render json: { error: "Company context does not match the requested client" }, status: :forbidden
          end

          unless current_user&.can_access_company?(@target_company.id)
            return render json: { error: "You do not have access to this company" }, status: :forbidden
          end

          return unless @target_company.test_workspace?

          unless TestWorkspaceAccessPolicy.allowed?(
            user: current_user,
            company: @target_company,
            request_method: request.request_method,
            capability: StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name),
            controller_path: controller_path,
            action_name: action_name
          )
            return render json: { error: @target_company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action" }, status: :forbidden
          end

          return if @target_company.migration_rehearsal_status == "ready"

          render json: {
            error: "This test workspace is still being prepared. Try again after its verified copy is ready."
          }, status: :conflict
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

        # A practice copy never opens the employee app; a demo company reports
        # its real switches, like a live client (CompanyFeatures).
        def serialize_profile(profile, on: profile.effective_on)
          payload = profile.serialize_payload(on: on)
          return payload unless @target_company.practice_copy?

          payload.merge(
            employee_portal_enabled: false,
            options: payload.fetch(:options).merge("subdomain_enabled" => false)
          )
        end
      end
    end
  end
end
