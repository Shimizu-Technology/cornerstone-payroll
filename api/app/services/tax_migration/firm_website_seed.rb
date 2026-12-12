# frozen_string_literal: true

module TaxMigration
  # Seeds a migrated accounting/tax firm's public Website (p4.06, #998): the
  # organization's own accounting_tax_firm TenantSite with five pages (Home,
  # About, Services, a Form 2848 resource page at /form-2848, and Contact),
  # typed WebsitePageSchema sections and SEO text, then publishes it with the
  # legacy cornerstone-tax _redirects rules (LegacyRedirectManifest).
  #
  # Every page is a static file in the bundle; only the legacy /admin,
  # /staff, /intake and /portal URLs redirect. Copy is generic and filled
  # from the firm's own profile (its name by default); nothing here names a
  # person, a client or a domain.
  #
  # seed! is idempotent: a rerun finds the same site and pages and brings them
  # back to this content. The site address is kept once the site has been
  # published. Run from a console by a platform operator:
  #
  #   seed = TaxMigration::FirmWebsiteSeed.new(organization:, actor:, site_host_label: "firm-label",
  #     profile: { phone: "...", email: "...", address: "...", hours: "..." })
  #   seed.seed!
  #   seed.publish!   # queues WebsitePublishJob
  class FirmWebsiteSeed
    TEMPLATE = "accounting_tax_firm"
    FORM_2848_SLUG = "form-2848"
    PROFILE_KEYS = %i[firm_name tagline phone email address hours form_2848_url].freeze
    BRANDING = { tagline: "tagline", email: "contact_email", phone: "contact_phone", address: "address", hours: "business_hours" }.freeze

    def initialize(organization:, actor:, site_host_label: nil, profile: {})
      @organization = organization
      @actor = actor
      @site_host_label = site_host_label
      @profile = profile.to_h.symbolize_keys
      unknown = @profile.keys - PROFILE_KEYS
      raise ArgumentError, "Unknown firm profile keys: #{unknown.sort.join(', ')}" if unknown.any?
    end

    # The seeded TenantSite.
    def seed!
      refuse_unless_ready!
      TenantScope.with_website_org(@organization.id) do
        ApplicationRecord.transaction do
          site = TenantSite.org_scoped.for_organization(@organization).lock("FOR UPDATE").first ||
            TenantSite.new(organization: @organization, status: "draft")
          created = site.new_record?
          site.template_key = TEMPLATE
          site.site_host_label = @site_host_label if @site_host_label.present? && !site.site_host_label_locked?
          site.branding = site.branding.to_h.merge(branding)
          site.seo_metadata = site.seo_metadata.to_h.merge(
            "title_template" => "%s | #{firm_name}", "default_description" => default_description
          )
          site.save!
          vacate_seeded_slugs!(site)
          pages.each { |attributes| upsert_page!(site, attributes) }
          audit!(site, "tenant_site#legacy_seed", metadata: { created: created, pages: pages.size })
          site
        end
      end
    end

    # Freezes the seeded site into a release carrying the legacy redirect
    # rules and queues WebsitePublishJob. Returns the release.
    def publish!(request_id: nil)
      refuse_unless_ready!
      state = WebsiteDomainService.org_runtime_state(@organization.id)
      raise Refused, "Turn on Website publishing first" unless state&.fetch(:permitted) && state&.fetch(:publishing_on)

      portal_url = TaxPortalOriginRegistry.portal_origin(@organization.portal_host_label)
      release = TenantScope.with_website_org(@organization.id) do
        site = TenantSite.org_scoped.for_organization(@organization).first
        raise Refused, "Seed the firm's site first" unless site&.template_key == TEMPLATE

        WebsiteReleaseService.request_publish!(
          site: site, actor: @actor, portal_url: portal_url, platform_redirects: redirect_rules(site, portal_url),
          notes: "Legacy Tax site cutover (p4.06)", request_id: request_id
        )
      end
      enqueue_publish!(release)
      release
    rescue WebsiteReleaseService::Refused => error
      raise Refused, error.message
    end

    def redirect_rules(site, portal_url)
      api_origin = WebsitePublisher.public_api_origin
      staff_origin = LegacyRedirect.staff_origin
      raise Refused, "WEBSITE_PUBLIC_API_ORIGIN must be an https:// origin" unless api_origin
      raise Refused, "FRONTEND_URL must be an https:// origin" unless staff_origin
      site_host = site.default_host
      raise Refused, "TENANT_SITES_BASE_DOMAIN isn't configured" unless site_host

      LegacyRedirectManifest.rules(site_host: site_host, api_origin: api_origin, staff_origin: staff_origin,
        portal_url: portal_url)
    end

    # The five pages, in order.
    def pages
      [
        page("home", "Home", "/", "Tax and accounting", default_description, home_sections),
        page("about", "About", "about", "About #{firm_name}",
          "Who we are and how #{firm_name} works with individuals and businesses.", about_sections),
        page("services", "Services", "services", "Tax and accounting services",
          "Individual and business tax returns, bookkeeping, planning and IRS representation.", services_sections),
        page("resource", "Form 2848", FORM_2848_SLUG, "Form 2848: Power of Attorney",
          "What IRS Form 2848 does, when we ask for it, and how to get it to us.", form_2848_sections),
        page("contact", "Contact", "contact", "Contact #{firm_name}",
          "Call, email or send #{firm_name} a message.", contact_sections)
      ].each_with_index.map { |attributes, index| attributes.merge(position: index) }
    end

    private

    def page(page_key, title, slug, seo_title, seo_description, sections)
      { page_key: page_key, title: title, slug: slug, seo_title: seo_title, seo_description: seo_description,
        sections: sections, visible: true }
    end

    def home_sections
      [
        { "id" => "hero", "type" => "hero", "eyebrow" => "Tax and accounting", "heading" => firm_name,
          "subheading" => tagline, "cta_label" => "Contact us", "cta_url" => "/contact/",
          "secondary_cta_label" => "Our services", "secondary_cta_url" => "/services/" },
        { "id" => "why", "type" => "feature_list", "heading" => "How we work",
          "items" => [
            { "title" => "One team, all year", "description" => "The same people prepare your return and answer your questions." },
            { "title" => "Clear next steps", "description" => "We tell you what we need, when we need it, and what happens next." },
            { "title" => "Secure client portal", "description" => "Returning clients review returns and upload documents online." }
          ] },
        { "id" => "start", "type" => "cta_banner", "heading" => "Ready to get started?",
          "body" => "Send us a message and we'll reply within one business day.",
          "cta_label" => "Send a message", "cta_url" => "/contact/" }
      ]
    end

    def about_sections
      [
        { "id" => "about", "type" => "rich_text", "heading" => "About #{firm_name}",
          "body" => "#{firm_name} prepares tax returns and keeps the books for individuals, families and local " \
                    "businesses. We explain each return before you sign it, and we keep your documents in one secure place." },
        { "id" => "values", "type" => "feature_list", "heading" => "What you can expect",
          "items" => [
            { "title" => "Plain answers", "description" => "No jargon: we explain what changed and why." },
            { "title" => "Careful review", "description" => "Every return is reviewed before it is filed." },
            { "title" => "Privacy", "description" => "Your information is used only to prepare and file your returns." }
          ] }
      ]
    end

    def services_sections
      [
        { "id" => "services", "type" => "service_cards", "heading" => "Services",
          "intro" => "Tell us what you need and we'll confirm the scope and fee before we start.",
          "items" => [
            { "title" => "Individual tax returns", "description" => "Federal and local returns, dependents and credits.",
              "cta_label" => "Contact us", "cta_url" => "/contact/" },
            { "title" => "Business tax returns", "description" => "Returns for sole proprietors, partnerships and corporations.",
              "cta_label" => "Business tax inquiry", "cta_url" => WebsiteStaticBundle::BUSINESS_INQUIRY_PATH },
            { "title" => "Bookkeeping", "description" => "Monthly or quarterly books, ready for tax time." },
            { "title" => "Tax planning", "description" => "Estimated payments and year-end planning." },
            { "title" => "IRS representation", "description" => "We can speak with the IRS for you once you sign Form 2848.",
              "cta_label" => "About Form 2848", "cta_url" => "/#{FORM_2848_SLUG}/" }
          ] }
      ]
    end

    def form_2848_sections
      links = [ { "title" => "Contact our office", "url" => "/contact/", "description" => "Ask us to prepare Form 2848 for you." } ]
      if @profile[:form_2848_url].present?
        links.unshift({ "title" => "IRS Form 2848 and instructions", "url" => @profile[:form_2848_url],
          "description" => "The current form and its instructions." })
      end
      [
        { "id" => "form-2848", "type" => "rich_text", "heading" => "Form 2848: Power of Attorney and Declaration of Representative",
          "body" => "Form 2848 lets you name us as your representative before the IRS, for the tax matters and years " \
                    "you choose. With it, we can speak with the IRS, receive copies of notices and respond for you. " \
                    "You can revoke it at any time." },
        { "id" => "form-2848-faq", "type" => "faq_list", "heading" => "Common questions",
          "items" => [
            { "question" => "When do you ask for Form 2848?",
              "answer" => "When you'd like us to handle an IRS notice, an audit, a payment plan or another matter with the IRS for you." },
            { "question" => "How do I get it to you?",
              "answer" => "We prepare the form with you. Sign it, then return it in person or upload it through the client portal." },
            { "question" => "Is it the same as Form 8821?",
              "answer" => "No. Form 8821 only lets us see your tax information; Form 2848 also lets us act for you." }
          ] },
        { "id" => "form-2848-links", "type" => "resource_links", "heading" => "Resources", "items" => links }
      ]
    end

    def contact_sections
      details = { "id" => "office", "type" => "contact_details", "heading" => "Office",
                  "phone" => @profile[:phone], "email" => @profile[:email], "address" => @profile[:address],
                  "hours" => @profile[:hours] }.compact
      [
        details,
        { "id" => "message", "type" => "form_embed", "form_kind" => "contact", "heading" => "Send us a message",
          "intro" => "Please don't include Social Security numbers or account numbers.", "submit_label" => "Send message" }
      ]
    end

    # Like the admin publish action: a release no job will ever deploy is
    # marked failed at once, so the next publish isn't blocked for the stale
    # build timeout. The queue's error still reaches the operator.
    def enqueue_publish!(release)
      job = WebsitePublishJob.perform_later(release.id, release.organization_id, release.company_id, @actor.id)
      raise Refused, "The publish couldn't be queued" unless job.present? && job.successfully_enqueued? != false
    rescue StandardError
      TenantScope.with_website_org(@organization.id) do
        release.update!(status: "failed", notes: [ release.notes, "Publish failed: it couldn't be queued" ].compact.join("\n\n")
          .truncate(WebsiteReleaseService::NOTES_MAX))
      end
      raise
    end

    # An admin may have swapped two pages' slugs (About at /services, say).
    # Every page whose slug isn't its seeded one moves to a placeholder first,
    # keeping its ID, so restoring the seeded slugs never collides.
    def vacate_seeded_slugs!(site)
      seeded = pages.to_h { |attributes| [ attributes.fetch(:page_key), attributes.fetch(:slug) ] }
      site.pages.lock("FOR UPDATE").to_a.each do |page|
        next if seeded[page.page_key].nil? || seeded[page.page_key] == page.slug

        page.update_columns(slug: "seed-vacated-#{page.id}")
      end
    end

    def upsert_page!(site, attributes)
      record = site.pages.find_or_initialize_by(page_key: attributes.fetch(:page_key))
      record.assign_attributes(attributes)
      record.save!
    end

    def branding
      values = { "display_name" => firm_name }
      BRANDING.each { |key, field| values[field] = @profile[key] if @profile[key].present? }
      values["tagline"] ||= tagline
      values
    end

    def firm_name
      (@profile[:firm_name].presence || @organization.name).to_s.squish
    end

    def tagline
      @profile[:tagline].presence || "Tax preparation and accounting for individuals and businesses."
    end

    def default_description
      "#{firm_name}: tax preparation, bookkeeping and IRS representation for individuals and businesses."
    end

    def refuse_unless_ready!
      unless @organization.is_a?(Organization) && @organization.persisted?
        raise Refused, "The firm's website needs a saved organization"
      end

      @organization.reload
      raise Refused, "The firm's website needs an active organization" unless @organization.active?
      raise Refused, "The firm's website needs a saved operator user" unless @actor.is_a?(User) && @actor.persisted?
      @actor.reload
      raise Refused, "The firm's website needs an active staff operator" unless @actor.active? && !@actor.tax_client?

      RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
      raise Refused, "The isolated Website runtime isn't ready: #{error.message}"
    end

    def audit!(site, action, metadata:)
      WebsiteAuditLog.append!(
        organization_id: @organization.id, actor_type: "staff", actor_user_id: @actor.id, event_category: "mutation",
        action: action, outcome: "success", record_type: "TenantSite", record_id: site.id.to_s, request_id: Current.request_id,
        metadata: metadata
      )
    end
  end
end
