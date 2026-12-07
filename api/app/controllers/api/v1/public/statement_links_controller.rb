# frozen_string_literal: true

module Api
  module V1
    module Public
      # The page behind an emailed pay stub link (#880). No sign-in: the token
      # is the credential and arrives in the JSON body, never the URL, so it
      # stays out of logs and Referer headers. Every unknown token is the
      # same 404.
      class StatementLinksController < ActionController::API
        before_action :set_no_store_headers!
        before_action :reject_authorization_header!

        rescue_from Timekeeping::Kiosk::Error, with: :render_link_error

        # POST /api/v1/public/statement_links/lookup
        def lookup
          with_link { |access| render json: access.summary }
        end

        # POST /api/v1/public/statement_links/download
        def download
          with_link do |access|
            result = access.download!
            send_data result.fetch(:body), type: "application/pdf", disposition: "attachment", filename: result.fetch(:filename)
          end
        end

        private

        def with_link
          resolved = WorkerStatements::LinkAccess.resolve(request.request_parameters["token"])
          unless resolved
            return render json: { code: "link_not_found", error: WorkerStatements::LinkAccess::NOT_FOUND }, status: :not_found
          end

          link_id, company_id = resolved
          Current.set(request_id: request.request_id, ip_address: request.remote_ip, user_agent: request.user_agent) do
            TenantScope.with_company(company_id) { yield WorkerStatements::LinkAccess.new(link_id: link_id) }
          end
        end

        def set_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
          response.headers["Referrer-Policy"] = "no-referrer"
          response.headers["X-Content-Type-Options"] = "nosniff"
        end

        def reject_authorization_header!
          return if request.headers["Authorization"].blank?

          render json: { code: "link_auth_forbidden", error: "Pay stub links don't take a sign-in." }, status: :forbidden
        end

        def render_link_error(error)
          render json: { code: error.code, error: error.message }, status: error.status
        end
      end
    end
  end
end
