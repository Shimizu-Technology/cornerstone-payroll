# frozen_string_literal: true

module EmployeeLinks
  # Where an employee signs up: the company's client subdomain once it is
  # enabled and actually opens the employee app (SubdomainReadiness), or the
  # shared EMPLOYEE_APP_URL. Secrets travel in the URL fragment, which browsers
  # never send to a server or put in a Referer header.
  module AppUrl
    module_function

    # Reads the company's own profile rather than the subdomain registry, which
    # opens a system scope and so can't run inside a staff company scope.
    def origin_for(company)
      if subdomain_ready?(company)
        return TenantSubdomainRegistry.tenant_origin(company.subdomain_slug)
      end

      shared_origin
    end

    # The shared employee app (EMPLOYEE_APP_URL), used until a company's own address is ready.
    def shared_origin
      TenantSubdomainRegistry.https_url(ENV["EMPLOYEE_APP_URL"].to_s.strip.delete_suffix("/")).presence
    end

    # The companies a signed-in login can open its own employee view at: each
    # has an active, portal-enabled link inside the demo boundary, and a demo
    # still lists the login's address (Settings → Demo access). Shared by the
    # auth bootstrap and the supervisor workspace.
    def employee_companies_for_login(user)
      user.employee_account_links.portal_eligible.active.includes(company: :organization).filter_map do |link|
        link.company if link.portal_enabled? && EmployeeLinks.demo_boundary_allows?(user, link.company) &&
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

    # The company's address is turned on, so its origin may sign in and call
    # the API. It may not open yet: links wait for subdomain_ready?.
    def subdomain_live?(company)
      slug = company.subdomain_slug
      slug.present? && TenantSubdomainRegistry::SLUG_PATTERN.match?(slug) &&
        !TenantSubdomainRegistry::RESERVED_SLUGS.include?(slug) && company.active? && company.operating? &&
        company.organization.active? && CompanyFeatures.for(company).subdomain_enabled?
    end

    # Turned on, and the host serves the employee app: links can use it.
    def subdomain_ready?(company)
      subdomain_live?(company) && SubdomainReadiness.ready?(company.subdomain_slug)
    end

    def entry_url(company, path:)
      origin = origin_for(company)
      return unless origin

      page = { "claim" => "claim", "reactivate" => "reactivate" }.fetch(path, "activate")
      "#{origin}/#{page}"
    end

    def invite_url(company, path:, secret:)
      url = entry_url(company, path: path)
      "#{url}#token=#{CGI.escape(secret)}" if url
    end

    def sign_up_redirect_url(company)
      origin = origin_for(company)
      "#{origin}/sign-up" if origin
    end
  end
end
