# frozen_string_literal: true

module Api
  module V1
    module Client
      # The client answers a file request by attaching the file, or says the
      # file they sent was the wrong one.
      class PortalFileRequestsController < BaseController
        include PortalFileRequestActions
        before_action :set_file_request

        def respond
          render_step(file_request_actions.respond!(@file_request, step_params))
        end

        # "That was the wrong file; the right one is coming." Refused in a
        # support session (config/support_session_access.yml).
        def mark_wrong_file
          render_step(file_request_actions.mark_wrong_file!(@file_request, step_params))
        end
      end
    end
  end
end
