# frozen_string_literal: true

module EmployeeLinks
  # Where an employee signs up: the company's enabled client subdomain, or the
  # shared EMPLOYEE_APP_URL. Invite links and printed codes use the subdomain
  # only once it actually opens the employee app (SubdomainReadiness); until
  # then there is no link to send. Secrets travel in the URL fragment, which
  # browsers never send to a server or put in a Referer header.
  module AppUrl
    module_function

    NOT_LIVE = "This company's web address isn't live yet. Invites can go out once Shimizu Technology confirms it's live."
    NOT_LIVE_FOR_CLIENT = "Your company's web address isn't live yet. Invites can go out once Cornerstone confirms it's live."

    # Reads the company's own profile rather than the subdomain registry, which
    # opens a system scope and so can't run inside a staff company scope.
    def origin_for(company)
      if subdomain_live?(company)
        return TenantSubdomainRegistry.tenant_origin(company.subdomain_slug)
      end

      TenantSubdomainRegistry.https_url(ENV["EMPLOYEE_APP_URL"].to_s.strip.delete_suffix("/")).presence
    end

    # Where an invite or printed code points: origin_for, except nil while the
    # company's address is turned on but doesn't open the employee app yet.
    def link_origin_for(company)
      return origin_for(company) unless subdomain_live?(company)

      origin_for(company) if SubdomainReadiness.ready?(company)
    end

    # Refuses an invite while the company's address is on but not live, and
    # otherwise returns the origin links should use (nil when none is set up).
    # Call before any transaction: the first check of an address makes a request.
    def require_live_address!(company)
      raise EmployeeLinks::Error, NOT_LIVE if subdomain_live?(company) && !SubdomainReadiness.ready?(company)

      origin_for(company)
    end

    # NOT_LIVE names Shimizu Technology, which firm staff deal with; client
    # managers hear from Cornerstone. Other messages pass through unchanged.
    def client_message_for(message, actor)
      actor&.client? && message == NOT_LIVE ? NOT_LIVE_FOR_CLIENT : message
    end

    # The companies a signed-in login can open its own employee view at: each
    # has an active, portal-enabled link inside the demo boundary, and a demo
    # still lists the login's address (Settings → Demo access). Shared by the
    # auth bootstrap and the supervisor workspace.
    def employee_companies_for_login(user)
      user.employee_account_links.portal_eligible.active.includes(company: :organization).filter_map do |link|
        link.company if link.portal_enabled? && EmployeeLinks.phone_login_allowed_at?(user, link.company) &&
          EmployeeLinks.demo_boundary_allows?(user, link.company) &&
          EmployeeLinks.demo_address_listed?(user, link.company)
      end.uniq
    end

    # Where a login opens its own employee view: the one company it has a link
    # to, or, with several employers, the preferred (active) company's when it
    # is one of them. Nil when there is no single answer; employee_views_for_login
    # lists every entrance.
    def origin_for_login(user, preferred_company_id: nil)
      companies = employee_companies_for_login(user)
      company = companies.one? ? companies.first : companies.find { |candidate| candidate.id == preferred_company_id }
      origin_for(company) if company
    end

    # One entrance per employer, so a login with two or more employers still
    # has a working employee view link.
    def employee_views_for_login(user)
      employee_companies_for_login(user).filter_map do |company|
        url = origin_for(company)
        { company_id: company.id, company_name: company.name, url: url } if url
      end
    end

    # Whether a browser Origin is the employee app's: an enabled client
    # subdomain or the shared EMPLOYEE_APP_URL. Outside production, also the
    # local development servers.
    def app_origin?(origin)
      return false unless origin.is_a?(String) && origin.present?
      return true if TenantSubdomainRegistry.enabled_origin_company_id(origin)

      shared = TenantSubdomainRegistry.https_url(ENV["EMPLOYEE_APP_URL"].to_s.strip)
      return true if shared && origin == URI(shared).origin.downcase

      !Rails.env.production? && PayrollCors.static_origin?(origin)
    end

    # The company's address is turned on, so its origin may sign in and call
    # the API. It may not open yet: invite links wait for subdomain_ready?.
    def subdomain_live?(company)
      slug = company.subdomain_slug
      slug.present? && TenantSubdomainRegistry::SLUG_PATTERN.match?(slug) &&
        !TenantSubdomainRegistry::RESERVED_SLUGS.include?(slug) && company.active? && company.operating? &&
        company.organization.active? && CompanyFeatures.for(company).subdomain_enabled?
    end

    # Turned on, and the host serves the employee app: links can use it.
    def subdomain_ready?(company)
      subdomain_live?(company) && SubdomainReadiness.ready?(company)
    end

    # What a screen may say about the address: nil while it's off, false while
    # it's on but doesn't open the employee app yet, true once it does.
    def address_ready(company)
      SubdomainReadiness.ready?(company) if subdomain_live?(company)
    end

    # origin: an address the caller already checked with link_origin_for.
    def entry_url(company, path:, origin: nil)
      origin ||= link_origin_for(company)
      return unless origin

      page = { "claim" => "claim", "reactivate" => "reactivate" }.fetch(path, "activate")
      "#{origin}/#{page}"
    end

    # next_page: "w4" opens the W-4 after sign-up (onboarding spec v6 §2.3).
    # It rides in the fragment with the token, so no server sees it either.
    NEXT_PAGES = %w[w4].freeze

    def invite_url(company, path:, secret:, next_page: nil)
      url = entry_url(company, path: path)
      return unless url

      fragment = "token=#{CGI.escape(secret)}"
      fragment += "&next=#{next_page}" if NEXT_PAGES.include?(next_page)
      "#{url}##{fragment}"
    end

    def sign_up_redirect_url(company)
      origin = origin_for(company)
      "#{origin}/sign-up" if origin
    end
  end
end
