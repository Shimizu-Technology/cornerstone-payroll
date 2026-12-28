# frozen_string_literal: true

module Api
  module V1
    module Client
      # Who a client calls or writes to with a question: the firm that runs
      # the company they have open (X-Company-Id), never their login's home
      # firm. Read-only for everyone; the firm changes it in its own settings.
      class FirmContactsController < BaseController
        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }

        # GET /api/v1/client/firm_contact
        def show
          render json: FirmSupportContact.for_company(current_company)
        end
      end
    end
  end
end
