# frozen_string_literal: true

module Api
  module V1
    module Kiosk
      # A signed-in kiosk worker acknowledges the active cutoff notice (p3.06,
      # #879). Keyed to the worker's employee record, so the acknowledgment
      # holds on every kiosk and on their phone. Separate from clocking: a
      # refused or failed acknowledgment never ends the session or blocks a punch.
      class CutoffNoticesController < KiosksController
        rescue_from Timekeeping::Cutoff::Error, with: :render_cutoff_error

        def acknowledge
          input = request.request_parameters
          with_resolved_device do |company_id, device_id, device_token|
            company, employee = service.verified_session_employee(
              company_id: company_id, device_id: device_id, device_token: device_token, session_token: session_token_header
            )
            raise ModuleSwitch::Off, "This module is off" unless Timekeeping::Cutoff.enabled?(company)

            notice = Timekeeping::Cutoff.acknowledge!(
              company: company, notice_id: input["notice_id"], stage: input["stage"], surface: "kiosk", employee: employee
            )
            render json: { cutoff_notice: notice }, status: :ok
          end
        end

        private

        def render_cutoff_error(error)
          render json: { code: error.code, error: error.message }, status: error.status
        end
      end
    end
  end
end
