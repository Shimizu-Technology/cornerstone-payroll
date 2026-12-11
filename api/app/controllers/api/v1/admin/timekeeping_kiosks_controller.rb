# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingKiosksController < BaseController
        # Typed-PIN checks and typed-PIN saves share these per-minute buckets,
        # so a save can't probe past the check limit. The dialog checks once per
        # complete PIN, so only scripted probing reaches them.
        TYPED_PINS_PER_USER_PER_MINUTE = 30
        TYPED_PINS_PER_COMPANY_PER_MINUTE = 60
        TYPED_PIN_LIMITED_ACTION = "timekeeping_kiosk#typed_pin_rate_limited"

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::Kiosk::Error, with: :render_kiosk_error
        # A missing lookup key (kiosk spec 6.2) is an outage, not a server error.
        rescue_from Timekeeping::KioskLookupKey::KeyUnavailable, with: :render_kiosk_unavailable

        # Every response is no-store, including the ones that carry raw PINs.
        before_action :set_no_store_headers!
        # Listing, revocation and unlocks stay available while the switch is paused.
        before_action :require_module_enabled!,
          only: %i[create renew change_site configure_worker_credential update_settings assign_worker_pin check_worker_pin
                   assign_all_worker_pins]
        before_action :limit_typed_pins!, only: %i[check_worker_pin assign_worker_pin]
        before_action :require_switch_history!,
          only: %i[index revoke disable_worker_credential unlock unlock_all unlock_worker_credential unsaved_actions
                   handle_unsaved_action]

        def index
          render json: service.workspace_payload(company: current_company)
        end

        def create
          skip_default_audit_log!
          input = request.request_parameters
          # Pairings use the company's configured pairing_duration_days; a per-device custom expiry is not supported.
          if input.key?("expires_in_days")
            return render json: {
              code: "unsupported_device_ttl",
              error: "Time-clock setup length is configured in company kiosk settings. Per-device expiry is not supported."
            }, status: :unprocessable_entity
          end

          result = service.create_device!(
            company: current_company,
            site_id: input["site_id"],
            name: input["name"],
            authorize: write_authorizer
          )
          render json: result, status: :created
        end

        def revoke
          skip_default_audit_log!
          input = request.request_parameters
          device = service.revoke_device!(
            company: current_company,
            device_id: params[:id],
            reason: input["reason"],
            pending_only: ActiveModel::Type::Boolean.new.cast(input["pending_only"]) == true,
            authorize: write_authorizer
          )
          render json: { device: device }
        end

        def renew
          skip_default_audit_log!
          device = service.renew_device!(company: current_company, device_id: params[:id], authorize: write_authorizer)
          render json: { device: device }
        end

        def change_site
          skip_default_audit_log!
          input = request.request_parameters
          device = service.change_device_site!(
            company: current_company,
            device_id: params[:id],
            site_id: input["site_id"],
            authorize: write_authorizer
          )
          render json: { device: device }
        end

        def configure_worker_credential
          skip_default_audit_log!
          input = request.request_parameters
          credential = service.configure_worker_credential!(
            company: current_company,
            employee_id: params[:employee_id],
            worker_code: input["worker_code"],
            pin: input["pin"],
            authorize: write_authorizer
          )
          render json: { credential: credential }
        end

        def update_settings
          skip_default_audit_log!
          input = request.request_parameters
          kwargs = {
            company: current_company,
            identification_mode: input["identification_mode"],
            break_types: input["break_types"],
            authorize: write_authorizer
          }
          kwargs[:pairing_duration_days] = input["pairing_duration_days"] if input.key?("pairing_duration_days")
          render json: service.update_settings!(**kwargs)
        end

        # The PIN is shown once when generated; mode may be generate, custom, or worker_self_set.
        def assign_worker_pin
          skip_default_audit_log!
          input = request.request_parameters
          render json: service.assign_worker_pin!(
            company: current_company,
            employee_id: params[:employee_id],
            mode: input["mode"],
            pin: input["pin"],
            worker_code: input["worker_code"],
            authorize: write_authorizer
          )
        end

        # Whether a typed PIN can be given to this worker, so the dialog can
        # say why before Save. The PIN stays in the body, out of URLs and logs.
        def check_worker_pin
          skip_default_audit_log!
          render json: service.check_custom_worker_pin(
            company: current_company,
            employee_id: params[:employee_id],
            pin: request.request_parameters["pin"],
            authorize: write_authorizer
          )
        end

        def assign_all_worker_pins
          skip_default_audit_log!
          input = request.request_parameters
          render json: service.assign_all_worker_pins!(
            company: current_company,
            rotate_valid: input["rotate_valid"],
            confirm: input["confirm"],
            authorize: write_authorizer
          )
        end

        def disable_worker_credential
          skip_default_audit_log!
          credential = service.disable_worker_credential!(
            company: current_company,
            employee_id: params[:employee_id],
            authorize: write_authorizer
          )
          render json: { credential: credential }
        end

        def unlock
          skip_default_audit_log!
          device = service.unlock_device!(company: current_company, device_id: params[:id], authorize: write_authorizer)
          render json: { device: device }
        end

        def unlock_all
          skip_default_audit_log!
          render json: service.unlock_all_devices!(company: current_company, authorize: write_authorizer)
        end

        def unlock_worker_credential
          skip_default_audit_log!
          credential = service.unlock_worker_code!(
            company: current_company,
            employee_id: params[:employee_id],
            authorize: write_authorizer
          )
          render json: { credential: credential }
        end

        # Didn't save (spec 8.8): stays readable after the module is switched off.
        def unsaved_actions
          render json: service.unsaved_actions_payload(company: current_company, state: params[:state], cursor: params[:cursor])
        end

        def handle_unsaved_action
          skip_default_audit_log!
          render json: service.handle_unsaved_action!(
            company: current_company,
            intent_id: params[:id],
            note: request.request_parameters["note"],
            authorize: write_authorizer
          )
        end

        private

        def service
          @service ||= Timekeeping::Kiosk.new
        end

        def set_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::Kiosk::SWITCH_KEY)

          render_module_switched_off
        end

        def require_switch_history!
          return if Timekeeping::Kiosk.manageable_while_paused?(current_company)

          render_module_switched_off
        end

        def limit_typed_pins!
          return if action_name == "assign_worker_pin" && request.request_parameters["mode"].to_s.strip != "custom"

          # Authentication has already resolved the trusted user here, which
          # Rack::Attack's middleware cannot key on.
          limits = { "user" => TYPED_PINS_PER_USER_PER_MINUTE, "company" => TYPED_PINS_PER_COMPANY_PER_MINUTE }
          # The company bucket counts only requests the user bucket let through,
          # so one throttled admin can't use up the company's share.
          scope = nil
          count = Rack::Attack.cache.count("kiosk-typed-pins/user/#{current_user.id}/company/#{current_company.id}", 1.minute)
          if count > limits["user"]
            scope = "user"
          else
            count = Rack::Attack.cache.count("kiosk-typed-pins/company/#{current_company.id}", 1.minute)
            scope = "company" if count > limits["company"]
          end
          return unless scope

          # Only the first refusal in each minute is recorded, so a script can't flood the log.
          if count == limits[scope] + 1
            AuditLog.record!(user: current_user, company_id: current_company.id, action: TYPED_PIN_LIMITED_ACTION,
              record_type: "Company", record_id: current_company.id, event_category: "security",
              metadata: { limit_scope: scope, limit_per_minute: limits[scope], endpoint: action_name,
                employee_id: params[:employee_id].to_s })
          end
          response.set_header("Retry-After", "60")
          render json: { code: "pin_check_rate_limited", error: "Too many PIN checks. Wait a minute, then try again." },
            status: :too_many_requests
        end

        def write_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_kiosk_unavailable
          render json: { error: "Time clock sign-in is temporarily unavailable", code: "kiosk_unavailable" }, status: :service_unavailable
        end

        def render_kiosk_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
