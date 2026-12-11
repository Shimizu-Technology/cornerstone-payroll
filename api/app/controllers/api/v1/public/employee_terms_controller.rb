# frozen_string_literal: true

module Api
  module V1
    module Public
      class EmployeeTermsController < ActionController::API
        def show
          response.headers["Cache-Control"] = "no-store"
          terms = EmployeeTermsVersion.current
          unless terms
            return render json: { error: "Sign-up is unavailable because the Employee App Terms have not been published." },
              status: :service_unavailable
          end

          render json: {
            version: terms.version, title: EmployeeTermsVersion::TITLE,
            effective_date: terms.published_at.in_time_zone("Guam").to_date.iso8601,
            text_digest: terms.text_digest, terms_url: terms.terms_url, privacy_url: terms.privacy_url
          }
        end

        # GET /api/v1/public/employee_terms/:kind/:version_number
        # The wording of a published Terms or Privacy Notice version, for the
        # employee app's /legal pages. A version shows once it takes effect and
        # stays readable afterwards, so the one an employee agreed to can be
        # read again.
        def document
          response.headers["Cache-Control"] = "no-store"
          text = EmployeeLegalText.in_effect.find_by(kind: params[:kind], version_number: params[:version_number])
          return render json: { error: "Not found" }, status: :not_found unless text

          render json: {
            kind: text.kind, version: text.label, title: text.title, body: text.body,
            effective_date: text.effective_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date.iso8601
          }
        end
      end
    end
  end
end
