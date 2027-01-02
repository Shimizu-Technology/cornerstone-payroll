# frozen_string_literal: true

module Api
  module V1
    module Admin
      class CompanyModuleSwitchesController < BaseController
        include RecentVerification

        skip_before_action :enforce_high_impact_role_policy!
        before_action :load_module_company!
        before_action :enforce_high_impact_role_policy!

        def show
          if params.key?(:catch_up_from)
            return head :no_content if @module_company.practice_copy?

            date = HrTaskSources.preview_date(params[:catch_up_from])
            key = params[:key] || HrTaskSources::KEY
            unless hr_catch_up_keys.include?(key)
              raise ModuleSwitch::Invalid, "This module does not support HR catch-up"
            end

            return render json: HrTaskSources.preview(@module_company.id, date, key: key)
          end

          render_status
        rescue ModuleSwitch::Invalid => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def update
          unless [ true, false ].include?(params[:on]) && params.key?(:expected_id) &&
              (params[:expected_id].nil? || params[:expected_id].is_a?(Integer))
            raise ModuleSwitch::Invalid, "Supply the requested state and the last activation ID"
          end

          options = { actor: current_user, expected_id: params[:expected_id] }
          if params[:on]
            checks = params[:checks]
            checks = checks.to_unsafe_h if checks.is_a?(ActionController::Parameters)
            ModuleSwitch.turn_on!(@module_company, params[:key], **options, checks: checks || {}, catch_up_from: params[:catch_up_from],
              session_claims: @clerk_token_payload)
          else
            ModuleSwitch.turn_off!(@module_company, params[:key], **options, reason: params[:reason])
          end
          render_status
        rescue ModuleSwitch::NotReady => error
          render json: { error: error.message, code: "w4_go_live_not_ready", failing_checks: error.failures.map(&:as_json) },
            status: :unprocessable_entity
        rescue ModuleSwitch::StepUpRequired
          render_second_factor_required
        rescue ModuleSwitch::Conflict => error
          render json: { error: error.message }, status: :conflict
        rescue ModuleSwitch::Forbidden => error
          render json: { error: error.message }, status: :forbidden
        rescue ModuleSwitch::Invalid, ActiveRecord::RecordInvalid => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        private

        # Treat a route or header outside the user's tenant as a missing resource.
        def require_explicit_company_access
          return if Current.view_as_grant || current_user.nil?

          requested = request.headers["X-Company-Id"]
          return if requested.nil?

          @current_company_id = authorized_explicit_company_id(requested)
          render json: { error: "Company not found" }, status: :not_found unless @current_company_id
        end

        def rls_company_id
          requested = params[:company_id].to_s
          return unless requested.match?(/\A[1-9]\d{0,18}\z/) && requested.to_i <= 2**63 - 1
          return unless current_user&.can_access_company?(requested.to_i)
          return if request.headers["X-Company-Id"].present? && current_company_id != requested.to_i

          requested
        end

        def load_module_company!
          skip_default_audit_log!
          response.headers["Cache-Control"] = "private, no-store"
          @module_company = Company.find_by(id: rls_company_id)
          unless @module_company
            return render json: { error: "Company not found" }, status: :not_found
          end

          return unless @module_company.test_workspace?

          unless TestWorkspaceAccessPolicy.allowed?(
            user: current_user,
            company: @module_company,
            request_method: request.request_method,
            capability: StaffRolePolicy.capability_for(controller_path: controller_path, action_name: action_name),
            controller_path: controller_path,
            action_name: action_name
          )
            return render json: { error: @module_company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action" }, status: :forbidden
          end

          return if @module_company.migration_rehearsal_status == "ready"

          render json: {
            error: "This test workspace is still being prepared. Try again after its verified copy is ready."
          }, status: :conflict
        end

        def render_status
          practice = @module_company.practice_copy?
          histories = ModuleSwitch::KEYS.index_with do |key|
            next [] if practice

            CompanyModuleSwitch.where(company: @module_company, key: key).order(id: :desc).limit(5).to_a
          end
          people = histories.values.flatten.flat_map { |row| [ row.turned_on_by_id, row.turned_off_by_id ] }.compact.uniq
          names = User.where(id: people).pluck(:id, :name).to_h
          missed = practice ? {} : missed_notifications
          w4_readiness = W4GoLiveGates.for(@module_company).as_json unless practice
          entitlements = PlatformEntitlements.for_company(@module_company)

          render json: {
            practice_copy: practice,
            guam_today: PayrollBusinessClock.today.iso8601,
            w4_readiness: w4_readiness,
            modules: histories.map do |key, rows|
              parent = ModuleSwitch::PARENTS[key]
              readiness = RemittanceEstimateReadiness.new(company: @module_company).status if !practice && key == RemittanceEstimateReadiness::KEY
              missed_tasks = HrTaskSources.missed_while_on(@module_company.id, key: key) if !practice && rows.any? && hr_catch_up_keys.include?(key)
              on = open_and_effective?(rows.first)
              parent_on = parent.nil? || open_and_effective?(histories.fetch(parent).first)
              blocker = readiness&.fetch(:activation_blocker) || activation_blocker_for(key, practice: practice, w4_readiness: w4_readiness)
              {
                key: key, label: ModuleSwitch::LABELS.fetch(key), on: on, latest_id: rows.first&.id,
                parent_label: ModuleSwitch::LABELS[parent], parent_on: parent_on,
                required_checks: ModuleSwitch::CHECKS.fetch(key, {}),
                activation_blocker: blocker,
                # Nothing for the office to finish: it opens when the module is released.
                not_available_yet: !practice && ModuleSwitch.demo_only_refused?(@module_company, key),
                activation_warnings: activation_warnings_for(key, practice: practice),
                activation_blocker_runs: activation_blocker_runs_for(key, practice: practice, blocker: blocker),
                **entitlements.switch_status(key, on: on, readiness_pending: practice || !parent_on || blocker.present?),
                note: ModuleSwitch::NOTES[key],
                second_factor_required: ModuleSwitch::SECOND_FACTOR_KEYS.include?(key),
                **(readiness ? { remittance_readiness: readiness } : {}),
                missed_notifications: missed.fetch(key, 0),
                missed_task_sources: missed_tasks,
                history: rows.flat_map { |row| changes_for(row, names) }.first(5)
              }
            end,
            # Switches mapped to a module before their registry ships: entitlement only, never on yet.
            forthcoming_switches: forthcoming_switch_keys.map do |key|
              { key: key, on: false, **entitlements.switch_status(key, on: false, readiness_pending: true) }
            end
          }
        end

        # A real company's Phone clock row without go-live results is inert, so it reads as off.
        def open_and_effective?(activation)
          activation&.open? == true && !ModuleSwitch.inert_activation?(@module_company, activation)
        end

        def forthcoming_switch_keys
          PlatformModuleCatalog.switch_keys_for(:module_switch).select do |key|
            PlatformModuleCatalog.switch_definition(key)[:forthcoming] && ModuleSwitch::KEYS.exclude?(key)
          end
        end

        # Always a second factor, whatever REQUIRE_MFA says: never
        # MfaPolicy.step_up_level, which asks for a first factor while it's off.
        def render_second_factor_required
          label = ModuleSwitch::LABELS.fetch(params[:key])
          if impersonated_session?
            render json: { error: "Exit Sign in as before turning on #{label}." }, status: :forbidden
          elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
            render_enrollment_required(message: "Set up two-step sign-in on your own account before turning on #{label}.")
          else
            render_reverification_required(level: "second_factor")
          end
        end

        def hr_catch_up_keys
          [ HrTaskSources::KEY, *HrComplianceTasks::KEYS ]
        end

        # Warnings shown at switch-on that don't block it: certified payroll's
        # pay schedule alignment (docs/certified-payroll/CALCULATION_DESIGN.md §5.2),
        # and Phone clock starting inside a committed or approved run's dates
        # (W-F design 5.4).
        def activation_warnings_for(key, practice:)
          return [] if practice
          return [ Timekeeping::GoLiveGuard.covered_dates_warning(@module_company) ].compact if key == ModuleSwitch::PHONE_CLOCK_KEY
          return [] if key != ModuleSwitch::CERTIFIED_PAYROLL_KEY

          [ ::CertifiedPayroll::ScheduleAlignment.warning(@module_company) ].compact
        end

        # The pay runs a Phone clock go-live blocker names, so the screen can
        # link to each one to review. Empty when another blocker is shown.
        def activation_blocker_runs_for(key, practice:, blocker:)
          return [] if practice || blocker.blank? || key != ModuleSwitch::PHONE_CLOCK_KEY
          return [] unless (guard = phone_clock_guard) && guard[:message] == blocker

          guard[:runs]
        end

        def phone_clock_guard
          return @phone_clock_guard if defined?(@phone_clock_guard)

          @phone_clock_guard = Timekeeping::GoLiveGuard.blocking_details(@module_company)
        end

        def activation_blocker_for(key, practice:, w4_readiness:)
          return "PTO handoff requires an effective payroll PTO setting." if key == "hr.pto_handoff"
          return if practice
          return ModuleSwitch.demo_only_blocker(key) if ModuleSwitch.demo_only_refused?(@module_company, key)
          if key == ModuleSwitch::PHONE_CLOCK_KEY
            if !@module_company.demo? && !Timekeeping::PolicySettings.for(@module_company).kiosk_wording_approved?
              return Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER
            end

            blocker = ModuleSwitch.phone_clock_single_clock_blocker(@module_company) ||
              phone_clock_guard&.fetch(:message)
            return blocker if blocker
          end
          if key == ModuleSwitch::CUTOFF_CONTROLS_KEY && (blocker = ModuleSwitch.cutoff_controls_activation_blocker(@module_company))
            return blocker
          end
          if key == ModuleSwitch::CLOCK_RULES_KEY && (blocker = ModuleSwitch.clock_rules_activation_blocker(@module_company))
            return blocker
          end
          if key == ModuleSwitch::FINAL_PAY_REHEARSAL_KEY && (blocker = ModuleSwitch.final_pay_rehearsal_activation_blocker(@module_company))
            return blocker
          end
          if ModuleSwitch::NEW_SHAPE_DEMO_ONLY_KEYS.include?(key) && @module_company.legacy_demo?
            return ModuleSwitch::NEW_SHAPE_DEMO_ONLY_ACTIVATION_ERROR
          end

          if key == W4AssistedSigning::SWITCH_KEY && w4_readiness.fetch(:assisted_in_person).any? { |check| check[:status] == "failed" }
            return "Complete the assisted signing checks in W-4 readiness."
          end

          if key == "hr.credentials" && !CompanyCredentialType.where(company_id: @module_company.id, status: "active").exists?
            return ModuleSwitch::CREDENTIALS_BLOCKER
          end

          if key == ModuleSwitch::WEBSITE_PUBLISHING_KEY
            return ModuleSwitch.website_publishing_activation_blocker(@module_company)
          end

          ModuleSwitch.loan_schedules_activation_blocker(@module_company) if key == ModuleSwitch::LOAN_DEDUCTION_SCHEDULES_KEY
        end

        def missed_notifications
          PortalNotificationDelivery.joins(portal_notification_event: :module_switch)
            .where(portal_notification_deliveries: { company_id: @module_company.id, skip_reason: "module_switched_off" })
            .group("company_module_switches.key").count
        end

        def changes_for(row, names)
          started = { id: row.id, on: true, at: row.turned_on_at, by: names[row.turned_on_by_id],
                      checks: row.checks, catch_up_from: row.catch_up_from }
          return [ started ] if row.open?

          [ { id: row.id, on: false, at: row.turned_off_at, by: names[row.turned_off_by_id], reason: row.off_reason }, started ]
        end
      end
    end
  end
end
