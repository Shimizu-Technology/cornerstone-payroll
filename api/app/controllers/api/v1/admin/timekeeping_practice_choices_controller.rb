# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Read-only view of the client, category and task choices mirrored from
      # Cornerstone Tax, and a refresh. Nothing here edits a choice: Tax is the
      # one place they are maintained.
      class TimekeepingPracticeChoicesController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from TaxWorkHours::Error, with: :render_tax_error

        before_action :require_module_enabled!

        def index
          response.headers["Cache-Control"] = "private, no-store"
          render json: Timekeeping::PracticeChoices.admin_payload(company: current_company)
        end

        def refresh
          skip_default_audit_log!
          current_company.with_lock do
            revalidate_current_company_write_access!(company: current_company)
          end
          result = Timekeeping::PracticeChoices::Sync.new(company: current_company, actor: current_user).call
          render json: Timekeeping::PracticeChoices.admin_payload(company: current_company).merge("changed" => result.changed)
        end

        private

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::PracticeChoices::SWITCH_KEY)

          render_module_switched_off
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_tax_error(error)
          render json: { code: "tax_#{error.code}", error: error.message }, status: :bad_gateway
        end
      end
    end
  end
end
