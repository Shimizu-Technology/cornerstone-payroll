# frozen_string_literal: true

module Api
  module V1
    module Public
      # Public Contact, Interest, and Business Tax Inquiry (/intake/business)
      # forms for published Universal Websites (#988). No Clerk or Payroll
      # authentication: the site comes strictly from the browser Origin (or
      # the request host when the site proxies the API), resolved through
      # tenant_domain_resolve, which only answers for a published site whose
      # publishing switch is on, or a verified custom domain. Fails closed
      # (503) when the isolated Website runtime isn't ready, and stores each
      # submission through the INSERT-only website_public_write scope, so an
      # anonymous caller can never read any stored submission.
      class WebsiteFormsController < ActionController::API
        MAX_BODY_BYTES = 16_384
        PERMITTED_KEYS = %w[
          form_kind name email phone business_name subject message entity_type tax_year preferred_contact
          source_path services
        ].push(WebsitePublicFormIntake::HONEYPOT_FIELD).freeze
        UNAVAILABLE = {
          error: "We couldn't send your message right now. Please call or email the office instead.",
          code: "website_forms_unavailable"
        }.freeze

        before_action { response.headers["Cache-Control"] = "no-store" }
        before_action :require_website_isolation!
        before_action :forbid_write_maintenance!
        before_action :limit_body_size!
        before_action :resolve_site!

        def create
          intake = WebsitePublicFormIntake.new(
            site: @site,
            params: submission_params,
            source_hostname: @site_host,
            ip_address: request.remote_ip,
            request_id: request.request_id
          )
          if intake.honeypot_filled?
            PayrollTelemetry.log(:info, "website_form_honeypot", tenant_site_id: @site.fetch(:tenant_site_id),
              request_id: request.request_id)
            return render json: received(SecureRandom.uuid, redacted: false), status: :created
          end

          result = intake.submit!
          enqueue_alert(result) if result.status == "new"
          render json: received(result.reference_uuid, redacted: result.redacted), status: :created
        rescue WebsitePublicFormIntake::Invalid => error
          render json: { error: "Check the highlighted fields and try again.", code: "website_form_invalid", errors: error.errors },
            status: :unprocessable_content
        rescue ActiveRecord::ActiveRecordError, RlsDatabase::IsolatedRuntimeNotReadyError => error
          PayrollTelemetry.log(:error, "website_form_store_failed", error_class: error.class.name,
            tenant_site_id: @site.fetch(:tenant_site_id), request_id: request.request_id)
          render json: UNAVAILABLE, status: :service_unavailable
        end

        private

        def received(reference, redacted:)
          { status: "received", reference: reference, sensitive_data_removed: redacted }
        end

        def require_website_isolation!
          RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
        rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
          PayrollTelemetry.log(:error, "website_isolation_unavailable", error_class: error.class.name,
            controller: controller_path, request_id: request.request_id)
          render json: UNAVAILABLE, status: :service_unavailable
        end

        def forbid_write_maintenance!
          return unless WriteMaintenance.enabled?

          response.headers["Retry-After"] = WriteMaintenance::RETRY_AFTER.to_s
          render json: UNAVAILABLE, status: :service_unavailable
        end

        def limit_body_size!
          length = request.content_length
          return if length.present? ? length.to_i <= MAX_BODY_BYTES : request.raw_post.to_s.bytesize <= MAX_BODY_BYTES

          render json: { error: "This message is too long. Shorten it and try again.", code: "website_form_too_large" },
            status: :content_too_large
        end

        # The browser Origin names the public site. Without one (the site
        # proxies the API on its own host), the request host does.
        def resolve_site!
          origin = request.headers["Origin"]
          @site_host = origin.nil? ? WebsiteHostRegistry.normalize_hostname(request.host) : WebsiteHostRegistry.origin_host(origin)
          @site = WebsiteHostRegistry.resolve(@site_host) if @site_host.present?
          return if @site&.fetch(:active_capabilities)&.include?("public_forms")

          render json: { error: "This website isn't taking messages right now.", code: "website_not_found" }, status: :not_found
        end

        def submission_params
          source = params[:submission].is_a?(ActionController::Parameters) ? params[:submission] : params
          PERMITTED_KEYS.each_with_object({}) do |key, values|
            value = source[key]
            if key == "services"
              values[key] = value.grep(String) if value.is_a?(Array)
            elsif value.is_a?(String)
              values[key] = value
            end
          end
        end

        # Durable staff alert. The submission is already stored, so a queue
        # failure is logged rather than shown to the visitor.
        def enqueue_alert(result)
          WebsiteFormSubmissionAlertJob.perform_later(
            @site.fetch(:organization_id), @site[:company_id], @site.fetch(:tenant_site_id), result.reference_uuid
          )
        rescue StandardError => error
          PayrollTelemetry.log(:error, "website_form_alert_enqueue_failed", error_class: error.class.name,
            tenant_site_id: @site.fetch(:tenant_site_id), request_id: request.request_id)
        end
      end
    end
  end
end
