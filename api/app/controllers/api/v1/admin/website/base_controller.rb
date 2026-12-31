# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Website
        # Shared non-CompanyRlsScoped base for Organization and Company Website
        # Admin APIs (#986). Never includes CompanyRlsScoped or Payroll Auditable:
        # every request fails closed (503) if RlsDatabase.verify_isolated_runtime!
        # fails, refuses View-As and impersonation tokens, refuses practice copies,
        # enters TenantScope.with_website_org or TenantScope.with_website_company
        # directly, and records mutations in isolated website_audit_logs.
        class BaseController < ActionController::API
          include ClerkAuthenticatable
          include MediaActions

          ISOLATION_UNAVAILABLE = {
            error: "Website administration is temporarily unavailable. Try again shortly.",
            code: "website_isolation_unavailable"
          }.freeze

          prepend_before_action :require_website_isolation!
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          around_action :reset_current_context, prepend: true
          before_action :set_website_request_context
          before_action :refuse_view_as!
          before_action :forbid_write_maintenance!, unless: -> { request.get? || request.head? }

          def show
            site = scoped_site
            pages = site ? site.pages.ordered.to_a : []
            domains = if site
              TenantDomain.expire_stale_claims!(site: site) unless WriteMaintenance.enabled?
              site.domains.order(:id).to_a
            else
              []
            end

            render json: {
              scope: website_scope_kind,
              organization_id: website_organization_id,
              company_id: website_company_id,
              entitled: website_runtime_state.fetch(:entitled),
              permitted: website_runtime_state.fetch(:permitted),
              publishing_on: website_runtime_state.fetch(:publishing_on),
              custom_domain_limit: website_runtime_state.fetch(:custom_domain_limit),
              # The configured platform domain, so an admin can preview
              # <site_host_label>.sites.<domain> before the site exists.
              sites_base_domain: WebsiteHostRegistry.base_domain,
              site: site && serialize_site(site),
              pages: pages.map { |page| serialize_page(page) },
              domains: domains.map { |domain| serialize_domain(domain, site) },
              releases_count: site ? site.releases.count : 0
            }
          end

          def upsert
            site = scoped_site
            creating = site.nil?
            attrs = permitted_site_params

            if creating
              site = TenantSite.new(
                organization_id: website_organization_id,
                company_id: website_company_id,
                **attrs
              )
            end

            ApplicationRecord.transaction do
              unless creating
                site.lock!
                site.assign_attributes(attrs)
              end
              site.save!
              if creating && params[:seed_default_pages] != false
                seed_default_pages!(site)
              end
              record_website_audit!(
                event_category: "mutation",
                action: creating ? "tenant_site#create" : "tenant_site#update",
                record_type: "TenantSite",
                record_id: site.id.to_s,
                metadata: { template_key: site.template_key, site_host_label: site.site_host_label }
              )
            end

            render json: {
              site: serialize_site(site),
              pages: site.pages.ordered.map { |page| serialize_page(page) }
            }, status: creating ? :created : :ok
          rescue ActiveRecord::RecordInvalid => error
            render json: { error: "Validation failed", errors: error.record.errors.full_messages }, status: :unprocessable_content
          rescue ActiveRecord::RecordNotUnique
            render json: { error: "This site host label is already in use.", code: "site_host_label_taken" }, status: :conflict
          rescue ActiveRecord::StatementInvalid => error
            if error.message.include?("site_host_label is immutable")
              render json: { error: "site_host_label cannot be changed after the site has been published", code: "site_host_label_locked" },
                status: :unprocessable_content
            else
              raise
            end
          end

          def pages_index
            site = require_scoped_site!
            return unless site

            render json: { pages: site.pages.ordered.map { |page| serialize_page(page) } }
          end

          def upsert_page
            site = require_scoped_site!
            return unless site

            page_key = params[:page_key].to_s
            unless TenantSitePage::PAGE_KEYS.include?(page_key) || WebsitePageSchema.custom_key?(page_key)
              return render json: { error: "Unknown page_key", code: "invalid_page_key" }, status: :unprocessable_content
            end

            site.with_lock { write_page(site, page_key) }
          rescue ActiveRecord::RecordInvalid => error
            render json: { error: "Validation failed", errors: error.record.errors.full_messages }, status: :unprocessable_content
          rescue ActiveRecord::RecordNotUnique
            render json: { error: "A page with that slug already exists on this site.", code: "page_slug_taken" }, status: :conflict
          end

          def domains_index
            site = require_scoped_site!
            return unless site

            TenantDomain.expire_stale_claims!(site: site) unless WriteMaintenance.enabled?
            domains = site.domains.order(:id).to_a
            render json: {
              custom_domain_limit: website_runtime_state.fetch(:custom_domain_limit),
              active_claims_count: site.domains.active_claims.count,
              domains: domains.map { |domain| serialize_domain(domain, site) }
            }
          end

          def create_domain
            site = require_site_for_domain_claim!
            return unless site

            hostname = params[:hostname]
            unless hostname.is_a?(String) && hostname.strip.present?
              return render json: { error: "Supply a custom domain hostname" }, status: :unprocessable_content
            end

            domain = claim_scoped_domain!(site: site, hostname: hostname)
            render json: { domain: serialize_domain(domain, site) }, status: :created
          rescue WebsiteDomainService::DomainLimitExceeded => error
            render json: {
              error: error.message,
              code: "custom_domain_limit_exceeded",
              limit: error.limit,
              current_count: error.current_count
            }, status: :unprocessable_content
          rescue WebsiteDomainService::DomainConflict => error
            render json: { error: error.message, code: "domain_conflict" }, status: :conflict
          rescue WebsiteDomainService::ModuleNotEntitled => error
            render json: { error: error.message, code: PlatformEntitlements::ModuleNotEntitled::CODE }, status: :forbidden
          rescue WebsiteDomainService::PracticeCopyProhibited => error
            render json: { error: error.message, code: "practice_copy_website_prohibited" }, status: :forbidden
          rescue ActiveRecord::RecordInvalid => error
            render json: { error: "Validation failed", errors: error.record.errors.full_messages }, status: :unprocessable_content
          end

          def destroy_domain
            site = require_scoped_site!
            return unless site

            domain = find_scoped_record!(site.domains, params[:id], label: "Domain")
            return unless domain

            updated = WebsiteDomainService.remove_domain!(
              site: site,
              domain: domain,
              actor: current_user,
              request_id: request.request_id
            )
            render json: {
              domain: serialize_domain(updated, site),
              dangling_dns_warning: updated.dangling_dns_warning_at ? WebsiteDomainVerifier.dangling_dns_message(updated, site) : nil
            }
          end

          def show_domain
            site = require_scoped_site!
            return unless site

            domain = find_scoped_record!(site.domains, params[:id], label: "Domain")
            return unless domain

            render json: { domain: serialize_domain(domain, site) }
          end

          # Checks the domain's DNS records now. Proven ownership attaches the
          # domain to the static host and starts its certificate; the domain
          # only serves (and gets public form CORS) once that is issued. Runs
          # outside the request-wide Website scope so no connection is held
          # during DNS and host calls.
          def verify_domain
            domain_id = positive_bigint_param(params[:id])
            return render json: { error: "Domain not found" }, status: :not_found unless domain_id

            ready = with_website_scope do
              require_publishing_ready!(action: "tenant_domain#verify", event_category: "domain", record_type: "TenantDomain", record_id: domain_id)
            end
            return unless ready

            domain, check = WebsiteDomainVerifier.check!(
              organization_id: website_organization_id, company_id: website_company_id, domain_id: domain_id,
              actor: current_user, request_id: request.request_id
            )
            with_website_scope do
              site = scoped_site
              render json: {
                domain: serialize_domain(domain, site),
                check: {
                  txt_record_found: check.txt_found,
                  cname_target: check.cname_target,
                  cname_ok: check.cname_ok,
                  lookup_failed: check.lookup_failed,
                  ownership_proven: check.ownership_proven
                },
                message: if check.ownership_proven
                           "We found your DNS records. HTTPS is being set up, which can take up to an hour."
                         elsif check.lookup_failed
                           "We couldn't reach DNS to check this domain. Try again in a few minutes."
                         elsif !check.txt_found
                           "We couldn't find the TXT record yet. DNS changes can take a while to appear, so check again later."
                         else
                           "The domain points somewhere else. Point it at #{site.default_host} and check again."
                         end
              }
            end
          rescue WebsiteDomainVerifier::Refused => error
            refuse_website_action!(error.message, code: error.code, status: error.status, action: "tenant_domain#verify",
              event_category: "domain", record_type: "TenantDomain", record_id: domain_id)
          rescue WebsitePublisher::Error => error
            website_host_failed!(error, action: "tenant_domain#verify", event_category: "domain", record_type: "TenantDomain", record_id: domain_id,
              message: "The website host didn't finish connecting this domain. Your live site is unchanged; check the domain again " \
                       "in a few minutes to finish setting it up.")
          end

          def releases_index
            site = require_scoped_site!
            return unless site

            releases = site.releases.newest_first.limit(50).to_a
            render json: { releases: releases.map { |release| serialize_release(release, site) } }
          end

          def publishing_status
            site = scoped_site
            render json: publishing_payload(site)
          end

          # Freezes the site into a release and queues WebsitePublishJob to
          # deploy it to the static host.
          def publish
            site = require_scoped_site!
            return unless site
            return unless require_publishing_ready!(action: "tenant_site_release#publish", event_category: "publish", record: site)

            redirects = params.key?(:redirects) ? redirect_rules_param : nil
            release = WebsiteReleaseService.request_publish!(
              site: site, actor: current_user, portal_url: website_portal_url, redirects: redirects,
              notes: params[:notes], request_id: request.request_id
            )
            unless enqueue_publish(release, site)
              # Don't leave a release "building" that no job will ever deploy.
              release.update!(status: "failed", notes: [ release.notes, "Publish failed: it couldn't be queued" ].compact.join("\n\n")
                .truncate(WebsiteReleaseService::NOTES_MAX))
              record_website_audit!(event_category: "publish", action: "tenant_site_release#publish", outcome: "error",
                reason: "website_publish_queue_unavailable", record_type: "TenantSiteRelease", record_id: release.id.to_s)
              return render json: {
                error: "We couldn't start publishing right now. Nothing changed on your live site. Try again in a few minutes.",
                code: "website_publish_queue_unavailable"
              }, status: :service_unavailable
            end
            render json: { release: serialize_release(release, site.reload) }, status: :accepted
          rescue WebsiteReleaseService::Refused => error
            refuse_website_action!(error.message, code: error.code, status: error.status, action: "tenant_site_release#publish",
              event_category: "publish", record_type: "TenantSite", record_id: site&.id)
          end

          # One-click rollback: the static host re-serves an earlier release.
          # Runs outside the request-wide Website scope so no connection is
          # held during the host call (see WebsiteReleaseService.rollback!).
          def rollback_release
            release_id = positive_bigint_param(params[:id])
            return render json: { error: "Release not found" }, status: :not_found unless release_id

            ready = with_website_scope do
              require_publishing_ready!(action: "tenant_site_release#rollback", event_category: "publish",
                record_type: "TenantSiteRelease", record_id: release_id)
            end
            return unless ready

            WebsiteReleaseService.rollback!(
              organization_id: website_organization_id, company_id: website_company_id, release_id: release_id,
              actor: current_user, request_id: request.request_id
            )
            with_website_scope do
              site = scoped_site
              render json: { site: serialize_site(site), release: serialize_release(site.releases.find(release_id), site) }
            end
          rescue WebsiteReleaseService::Refused => error
            refuse_website_action!(error.message, code: error.code, status: error.status, action: "tenant_site_release#rollback",
              event_category: "publish", record_type: "TenantSiteRelease", record_id: release_id)
          rescue WebsitePublisher::Error => error
            website_host_failed!(error, action: "tenant_site_release#rollback", event_category: "publish",
              record_type: "TenantSiteRelease", record_id: release_id)
          end

          def submissions_index
            site = require_scoped_site!
            return unless site

            relation = site.form_submissions.newest_first
            if params[:status].present?
              unless WebsiteFormSubmission::STATUSES.include?(params[:status].to_s)
                return render json: { error: "Invalid submission status filter" }, status: :unprocessable_content
              end
              relation = relation.where(status: params[:status].to_s)
            end
            if params[:form_kind].present?
              unless WebsiteFormSubmission::FORM_KINDS.include?(params[:form_kind].to_s)
                return render json: { error: "Invalid form_kind filter" }, status: :unprocessable_content
              end
              relation = relation.where(form_kind: params[:form_kind].to_s)
            end

            submissions = relation.limit(100).to_a
            render json: { submissions: submissions.map { |submission| serialize_submission(submission) } }
          end

          def update_submission
            site = require_scoped_site!
            return unless site

            submission = find_scoped_record!(site.form_submissions, params[:id], label: "Submission")
            return unless submission

            new_status = params[:status].to_s
            unless WebsiteFormSubmission::STATUSES.include?(new_status)
              return render json: { error: "Invalid submission status" }, status: :unprocessable_content
            end

            ApplicationRecord.transaction do
              submission.update!(status: new_status)
              record_website_audit!(
                event_category: "submission",
                action: "website_form_submission#update_status",
                record_type: "WebsiteFormSubmission",
                record_id: submission.id.to_s,
                metadata: { status: submission.status }
              )
            end

            render json: { submission: serialize_submission(submission) }
          rescue ActiveRecord::RecordInvalid => error
            render json: { error: "Validation failed", errors: error.record.errors.full_messages }, status: :unprocessable_content
          end

          def purge_submission
            site = require_scoped_site!
            return unless site

            submission = find_scoped_record!(site.form_submissions, params[:id], label: "Submission")
            return unless submission

            ApplicationRecord.transaction do
              submission.purge!
              record_website_audit!(
                event_category: "submission",
                action: "website_form_submission#purge",
                record_type: "WebsiteFormSubmission",
                record_id: submission.id.to_s,
                metadata: { reference_uuid: submission.reference_uuid }
              )
            end

            render json: { submission: serialize_submission(submission) }
          end

          private

          def auth_disabled?
            false
          end

          def view_as_requested?
            request.headers[ViewAsGrant::HEADER] != nil
          end

          def reset_current_context
            yield
          ensure
            Current.finish_action
          end

          def require_website_isolation!
            RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
          rescue RlsDatabase::IsolatedRuntimeNotReadyError, ActiveRecord::ActiveRecordError => error
            PayrollTelemetry.log(:error, "website_isolation_unavailable", error_class: error.class.name,
              controller: controller_path, request_id: request.request_id)
            render json: ISOLATION_UNAVAILABLE, status: :service_unavailable
          end

          def set_website_request_context
            Current.user = current_user
            Current.actor = AuditActor.for_user(current_user)
            Current.request_id = request.request_id
            Current.ip_address = request.remote_ip
            Current.user_agent = request.user_agent
          end

          def refuse_view_as!
            return unless view_as_requested? || @clerk_token_payload&.key?("act") == true

            render json: {
              error: "Website administration cannot be accessed while viewing as another user.",
              code: "website_view_as_prohibited"
            }, status: :forbidden
          end

          def forbid_write_maintenance!
            return unless WriteMaintenance.enabled?

            render_write_maintenance
          end

          def render_write_maintenance(message = nil)
            response.headers["Retry-After"] = WriteMaintenance::RETRY_AFTER.to_s
            render json: WriteMaintenance.payload(message), status: :service_unavailable
          end

          def positive_bigint_param(raw)
            value = raw.to_s
            value.to_i if value.match?(TenantScope::POSITIVE_ID) && value.to_i <= 2**63 - 1
          end

          def require_site_for_domain_claim!
            require_scoped_site!
          end

          # The firm's branded portal URL for the /portal redirect, or nil.
          def website_portal_url
            nil
          end

          # Publishing, rollback, and domain checks need the publishing switch
          # on and a configured static host. Renders and audits the refusal.
          def require_publishing_ready!(action:, event_category:, record: nil, record_type: record&.class&.name, record_id: record&.id)
            refusal = { action: action, event_category: event_category, record_type: record_type, record_id: record_id }
            unless website_runtime_state.fetch(:publishing_on)
              refuse_website_action!("Turn on Website publishing first.", code: "website_publishing_off", status: :conflict, **refusal)
              return false
            end
            if (failure = WebsitePublisher.configuration_failure)
              refuse_website_action!("Website publishing isn't available right now. #{failure}", code: "website_publisher_unconfigured",
                status: :service_unavailable, **refusal)
              return false
            end
            true
          end

          # Records in the request's Website scope, or a short one for the
          # actions that run outside it.
          def in_website_scope(&)
            TenantScope.current ? yield : with_website_scope(&)
          end

          def refuse_website_action!(message, code:, status:, action:, event_category:, record_type: nil, record_id: nil)
            in_website_scope do
              record_website_audit!(event_category: event_category, action: action, outcome: "denied", reason: code,
                record_type: record_type, record_id: record_id&.to_s)
            end
            render json: { error: message, code: code }, status: status
          end

          def website_host_failed!(error, action:, event_category:, record_type: nil, record_id: nil,
                                   message: "The website host didn't respond. Nothing changed on your live site. Try again in a few minutes.")
            PayrollTelemetry.log(:error, "website_host_failed", error_class: error.class.name, action: action, request_id: request.request_id)
            in_website_scope do
              record_website_audit!(event_category: event_category, action: action, outcome: "error", reason: error.message,
                record_type: record_type, record_id: record_id&.to_s, metadata: { error_class: error.class.name })
            end
            render json: {
              error: message,
              code: "website_host_unavailable"
            }, status: :bad_gateway
          end

          # True once the job is on the queue.
          def enqueue_publish(release, site)
            job = WebsitePublishJob.perform_later(release.id, site.organization_id, site.company_id, current_user.id)
            job.present? && job.successfully_enqueued? != false
          rescue StandardError => error
            PayrollTelemetry.log(:error, "website_publish_enqueue_failed", release_id: release.id, error_class: error.class.name)
            false
          end

          def redirect_rules_param
            raw = params[:redirects]
            return raw unless raw.is_a?(Array)

            raw.map { |rule| rule.is_a?(ActionController::Parameters) ? rule.to_unsafe_h : rule }
          end

          def publishing_payload(site)
            failure = WebsitePublisher.configuration_failure
            publishing_on = website_runtime_state.fetch(:publishing_on)
            live = site&.published_release
            building = site&.releases&.where(status: "building")&.newest_first&.first
            visible_pages = site ? site.pages.where(visible: true).count : 0
            warnings = if site
              site.domains.where(dns_status: %w[removed expired failed]).where.not(dangling_dns_warning_at: nil).order(:id).map do |domain|
                { domain_id: domain.id, hostname: domain.hostname, since: domain.dangling_dns_warning_at.iso8601,
                  message: WebsiteDomainVerifier.dangling_dns_message(domain, site) }
              end
            else
              []
            end
            {
              publishing_on: publishing_on,
              publisher_configured: failure.nil?,
              publisher_unavailable_reason: failure,
              site_status: site&.status,
              default_host: site&.default_host,
              portal_redirect_url: website_portal_url,
              live_release: live && serialize_release(live, site),
              building_release: building && serialize_release(building, site),
              readiness_checks: [
                readiness_check("website_publishing_on", "Website publishing is on", publishing_on),
                readiness_check("website_publisher_configured", "Static hosting is configured", failure.nil?),
                readiness_check("website_site_created", "The site is set up", site.present?),
                readiness_check("website_has_visible_page", "At least one page is visible", visible_pages.positive?)
              ],
              dangling_dns_warnings: warnings
            }
          end

          def readiness_check(key, label, passed)
            { key: key, label: label, status: passed ? "passed" : "failed" }
          end

          def require_scoped_site!
            site = scoped_site
            return site if site

            render json: { error: "Website has not been initialized yet.", code: "website_not_found" }, status: :not_found
            nil
          end

          def find_scoped_record!(relation, raw_id, label:)
            id = positive_bigint_param(raw_id)
            record = id && relation.find_by(id: id)
            return record if record

            render json: { error: "#{label} not found" }, status: :not_found
            nil
          end

          def permitted_site_params
            source = params[:site].is_a?(ActionController::Parameters) ? params[:site] : params
            attrs = {}
            attrs[:template_key] = source[:template_key] if source.key?(:template_key)
            attrs[:site_host_label] = source[:site_host_label] if source.key?(:site_host_label)
            if source.key?(:notification_settings)
              raw = source[:notification_settings]
              attrs[:notification_settings] = raw.is_a?(ActionController::Parameters) ? raw.to_unsafe_h : raw
            end
            if source.key?(:branding)
              raw = source[:branding]
              attrs[:branding] = raw.is_a?(ActionController::Parameters) ? raw.to_unsafe_h : raw
            end
            if source.key?(:seo_metadata)
              raw = source[:seo_metadata]
              attrs[:seo_metadata] = raw.is_a?(ActionController::Parameters) ? raw.to_unsafe_h : raw
            end
            attrs
          end

          def write_page(site, page_key)
            page = site.pages.find_by(page_key: page_key)
            return delete_custom_page(page) if request.patch? && params[:delete_page] == true

            creating = page.nil?
            attrs = permitted_page_params

            if creating
              page = site.pages.build(
                organization_id: site.organization_id,
                company_id: site.company_id,
                page_key: page_key,
                **attrs
              )
            else
              page.assign_attributes(attrs)
            end

            page.save!
            record_website_audit!(
              event_category: "mutation",
              action: creating ? "tenant_site_page#create" : "tenant_site_page#update",
              record_type: "TenantSitePage",
              record_id: page.id.to_s,
              metadata: { page_key: page.page_key, slug: page.slug }
            )

            render json: { page: serialize_page(page) }, status: creating ? :created : :ok
          end

          def delete_custom_page(page)
            return head :not_found unless page
            unless WebsitePageSchema.custom_key?(page.page_key)
              return render json: { error: "Template pages cannot be deleted." }, status: :unprocessable_content
            end

            page.destroy!
            record_website_audit!(event_category: "mutation", action: "tenant_site_page#delete",
              record_type: "TenantSitePage", record_id: page.id.to_s,
              metadata: { page_key: page.page_key, slug: page.slug })
            head :no_content
          end

          def permitted_page_params
            source = params[:page].is_a?(ActionController::Parameters) ? params[:page] : params
            attrs = {}
            %i[title slug seo_title seo_description position visible show_in_nav].each do |key|
              attrs[key] = source[key] if source.key?(key)
            end
            if source.key?(:sections)
              raw = source[:sections]
              attrs[:sections] = raw.is_a?(Array) ? raw.map { |entry| entry.is_a?(ActionController::Parameters) ? entry.to_unsafe_h : entry } : raw
            end
            attrs
          end

          def seed_default_pages!(site)
            WebsitePageSchema.default_pages_for(site.template_key, layout_style: site.branding["layout_style"]).each do |page_attrs|
              site.pages.create!(
                organization_id: site.organization_id,
                company_id: site.company_id,
                **page_attrs
              )
            end
          end

          def record_website_audit!(event_category:, action:, outcome: "success", reason: nil, record_type: nil, record_id: nil, metadata: {})
            WebsiteAuditLog.append!(
              organization_id: website_organization_id,
              company_id: website_company_id,
              actor_type: current_user.client? ? "client" : "staff",
              actor_user_id: current_user.id,
              event_category: event_category,
              action: action,
              outcome: outcome,
              reason: reason,
              record_type: record_type,
              record_id: record_id,
              request_id: request.request_id,
              metadata: metadata
            )
          end

          def serialize_site(site)
            {
              id: site.id,
              organization_id: site.organization_id,
              company_id: site.company_id,
              site_host_label: site.site_host_label,
              site_host_label_locked: site.site_host_label_locked?,
              default_host: site.default_host,
              template_key: site.template_key,
              status: site.status,
              branding: site.branding,
              notification_settings: site.notification_settings,
              seo_metadata: site.seo_metadata,
              published_release_id: site.published_release_id,
              first_published_at: site.first_published_at&.iso8601,
              created_at: site.created_at&.iso8601,
              updated_at: site.updated_at&.iso8601
            }
          end

          def serialize_page(page)
            {
              id: page.id,
              page_key: page.page_key,
              title: page.title,
              slug: page.slug,
              seo_title: page.seo_title,
              seo_description: page.seo_description,
              sections: page.sections,
              position: page.position,
              visible: page.visible,
              show_in_nav: page.show_in_nav,
              updated_at: page.updated_at&.iso8601
            }
          end

          def serialize_domain(domain, site)
            closed = %w[removed expired].include?(domain.dns_status)
            {
              id: domain.id,
              hostname: domain.hostname,
              dns_status: domain.dns_status,
              ssl_status: domain.ssl_status,
              verification_token: domain.verification_token,
              claim_expires_at: domain.claim_expires_at&.iso8601,
              verified_at: domain.verified_at&.iso8601,
              dangling_dns_warning_at: domain.dangling_dns_warning_at&.iso8601,
              is_primary: domain.is_primary,
              ownership_proven: domain.verified_at.present? && !closed,
              serving: domain.dns_status == "verified" && domain.ssl_status == "active",
              verification: closed ? nil : WebsiteDomainVerifier.instructions(domain, site),
              dangling_dns_warning: domain.dangling_dns_warning_at && (closed || domain.dns_status == "failed") ? WebsiteDomainVerifier.dangling_dns_message(domain, site) : nil,
              created_at: domain.created_at&.iso8601,
              updated_at: domain.updated_at&.iso8601
            }
          end

          def serialize_release(release, site)
            current = site.published_release_id == release.id && site.status == "published"
            {
              id: release.id,
              version_number: release.version_number,
              status: release.status,
              current: current,
              rollback_eligible: !current && WebsiteReleaseService.restorable?(release),
              content_sha256: release.artifact_sha256,
              file_count: release.snapshot.is_a?(Hash) ? release.snapshot.dig("artifact", "files")&.size : nil,
              published_by_id: release.published_by_id,
              published_at: release.published_at&.iso8601,
              deploy_id: WebsiteReleaseService.host_deploy_id(release),
              deploy_url: release.deploy_url,
              notes: release.notes,
              created_at: release.created_at&.iso8601
            }
          end

          def serialize_submission(submission)
            {
              id: submission.id,
              reference_uuid: submission.reference_uuid,
              form_kind: submission.form_kind,
              status: submission.status,
              submitter_name: submission.submitter_name,
              submitter_email: submission.submitter_email,
              submitter_phone: submission.submitter_phone,
              payload: submission.payload,
              redacted_sensitive_patterns: submission.redacted_sensitive_patterns,
              source_hostname: submission.source_hostname,
              submitted_at: submission.submitted_at&.iso8601,
              purged_at: submission.purged_at&.iso8601
            }
          end
        end
      end
    end
  end
end
