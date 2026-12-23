# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TimekeepingKiosksController < BaseController
        include TimekeepingKiosksActions

        # Staff only (AIRE PIN carry-over): the client controller shares the
        # actions concern, so this action lives here and nowhere else.
        before_action :require_switch_history!, only: :expire_legacy_pins

        def expire_legacy_pins
          skip_default_audit_log!
          render json: service.expire_legacy_pins!(company: current_company, authorize: write_authorizer)
        end
      end
    end
  end
end
