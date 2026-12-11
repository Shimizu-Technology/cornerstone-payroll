# frozen_string_literal: true

# Concurrency-safe per-scope custom domain claim and removal service (#986).
#
# Enforces custom_domain_limit independently per scope:
# - Organization sites (company_id IS NULL): reads limit via SECURITY DEFINER
#   organization_module_runtime_state(organization_id) and serializes on
#   OrganizationLock.acquire!(organization_id, mode: "FOR NO KEY UPDATE") inside
#   TenantScope.with_website_org(organization_id).
# - Company sites (company_id IS NOT NULL): reads company entitlement limit
#   before entering TenantScope.with_website_company, then serializes on
#   Company.lock("FOR UPDATE") inside TenantScope.with_website_company so a
#   managed employer's company.website add-on is never blocked by the parent
#   firm's org domain limit.
class WebsiteDomainService
  class Error < StandardError; end
  class ModuleNotEntitled < Error; end
  class PracticeCopyProhibited < Error; end
  class DomainConflict < Error; end

  class DomainLimitExceeded < Error
    attr_reader :limit, :current_count

    def initialize(limit:, current_count:)
      @limit = limit
      @current_count = current_count
      super("Custom domain limit reached (#{current_count}/#{limit}). Remove an existing domain or increase the limit first.")
    end
  end

  class << self
    def org_runtime_state(organization_id)
      sql = ActiveRecord::Base.sanitize_sql_array([
        "SELECT array_to_json(active_switch_keys)::text AS active_switch_keys_json, " \
        "array_to_json(entitled_module_keys)::text AS entitled_module_keys_json, " \
        "enforcement_mode, custom_domain_limit " \
        "FROM organization_module_runtime_state(?::bigint)",
        organization_id
      ])
      row = ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_one(sql) }
      return nil unless row

      entitled_keys = JSON.parse(row.fetch("entitled_module_keys_json"))
      active_switches = JSON.parse(row.fetch("active_switch_keys_json"))
      enforcement_mode = row.fetch("enforcement_mode")
      entitled = entitled_keys.include?("org.website")
      permitted = enforcement_mode != PlatformEntitlements::ENFORCED || entitled
      raw_limit = row["custom_domain_limit"]
      limit = if !permitted
        0
      elsif raw_limit.nil?
        OrganizationEntitlement::DEFAULT_CUSTOM_DOMAIN_LIMIT
      else
        raw_limit.to_i
      end

      {
        active_switch_keys: active_switches,
        entitled_module_keys: entitled_keys,
        enforcement_mode: enforcement_mode,
        entitled: entitled,
        permitted: permitted,
        publishing_on: active_switches.include?(OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY),
        custom_domain_limit: limit
      }
    end

    # Reads a company's website entitlement, limit, and publishing switch state
    # in its own Payroll company scope BEFORE entering with_website_company.
    def company_runtime_state(company)
      raise PracticeCopyProhibited, "Practice copies cannot use Website features" if company.practice_copy?

      TenantScope.with_company(company.id) do
        read_company_runtime_state_in_scope(company)
      end
    end

    def create_org_domain!(organization:, site:, hostname:, actor:, request_id: nil)
      normalized_host = WebsiteHostRegistry.normalize_hostname(hostname)
      TenantScope.with_website_org(organization.id) do
        ApplicationRecord.transaction do
          OrganizationLock.acquire!(organization.id, mode: "FOR NO KEY UPDATE")
          state = org_runtime_state(organization.id)
          raise ModuleNotEntitled, "Organization is not entitled to Website (org.website)." unless state&.fetch(:permitted)

          locked_site = TenantSite.org_scoped.for_organization(organization.id).lock("FOR UPDATE").find(site.id)
          claim_domain_locked!(
            site: locked_site,
            hostname: normalized_host,
            limit: state.fetch(:custom_domain_limit),
            actor: actor,
            request_id: request_id
          )
        end
      end
    end

    def create_company_domain!(company:, site:, hostname:, actor:, request_id: nil)
      raise PracticeCopyProhibited, "Practice copies cannot use Website features" if company.practice_copy?

      normalized_host = WebsiteHostRegistry.normalize_hostname(hostname)
      ApplicationRecord.transaction do
        company_state = nil
        locked_org_id = nil
        locked_company_id = nil

        # Acquire canonical Organization (FOR SHARE) -> Company (FOR UPDATE) locks
        # matching PlatformEntitlements::Updater#persist_company!, re-read live
        # company entitlement state under lock, then exit Payroll scope so
        # app.current_company_id is cleared before entering Website scope while
        # retaining the transaction's row locks through domain insertion.
        TenantScope.with_company(company.id) do
          OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
          locked_company = Company.lock("FOR UPDATE").find(company.id)
          raise PracticeCopyProhibited, "Practice copies cannot use Website features" if locked_company.practice_copy?
          if locked_company.organization_id != company.organization_id
            raise Error, "Company organization changed while claiming custom domain"
          end

          company_state = read_company_runtime_state_in_scope(locked_company)
          raise ModuleNotEntitled, "Company is not entitled to Website (company.website)." unless company_state.fetch(:permitted)

          locked_org_id = locked_company.organization_id
          locked_company_id = locked_company.id
        end

        TenantScope.with_website_company(locked_org_id, locked_company_id) do
          locked_site = TenantSite.for_company(locked_company_id)
            .for_organization(locked_org_id)
            .lock("FOR UPDATE")
            .find(site.id)
          claim_domain_locked!(
            site: locked_site,
            hostname: normalized_host,
            limit: company_state.fetch(:custom_domain_limit),
            actor: actor,
            request_id: request_id
          )
        end
      end
    end

    # A domain whose ownership was proven (verified, or waiting for its
    # certificate) is routed on the static host, so removing it also queues
    # WebsiteTeardownJob to detach it there and warns the admin to delete the
    # DNS records (#989).
    def remove_domain!(site:, domain:, actor:, request_id: nil)
      now = Time.current
      was_verified = domain.dns_status == "verified"
      routed = was_verified || domain.verified_at.present?
      ApplicationRecord.transaction do
        domain.update!(
          dns_status: "removed",
          ssl_status: "removed",
          is_primary: false,
          dangling_dns_warning_at: (routed ? now : domain.dangling_dns_warning_at)
        )
        WebsiteAuditLog.append!(
          organization_id: site.organization_id,
          company_id: site.company_id,
          event_category: "domain",
          action: "tenant_domain#remove",
          outcome: "success",
          record_type: "TenantDomain",
          record_id: domain.id.to_s,
          request_id: request_id,
          metadata: { hostname: domain.hostname, was_verified: was_verified, routed: routed },
          **audit_actor(actor)
        )
      end
      # The job skips a domain that isn't removed, so a caller's rolled-back
      # transaction can't detach a live domain.
      if routed
        WebsiteTeardownJob.perform_later(site.organization_id, site.company_id, "domain_removed", actor.is_a?(User) ? actor.id : nil, domain.id)
      end
      domain
    end

    private

    def read_company_runtime_state_in_scope(company)
      view = ActiveRecord::Base.uncached { PlatformEntitlements.for_company(company) }
      entitled = view.entitled?("company.website")
      permitted = view.permits?("company.website")
      raw_limit = view.limits["custom_domain_limit"]
      limit = if !permitted
        0
      elsif raw_limit.nil?
        CompanyEntitlement::DEFAULT_CUSTOM_DOMAIN_LIMIT
      else
        raw_limit.to_i
      end
      publishing_on = ModuleSwitch.on?(company, ModuleSwitch::WEBSITE_PUBLISHING_KEY)

      {
        enforcement_mode: view.enforcement_mode,
        entitled: entitled,
        permitted: permitted,
        publishing_on: publishing_on,
        custom_domain_limit: limit
      }
    end

    def claim_domain_locked!(site:, hostname:, limit:, actor:, request_id:)
      TenantDomain.expire_stale_claims!(site: site)

      active_count = site.domains.active_claims.count
      raise DomainLimitExceeded.new(limit: limit, current_count: active_count) if active_count >= limit

      resolved = WebsiteHostRegistry.resolve(hostname)
      if resolved && resolved[:tenant_site_id] != site.id
        raise DomainConflict, "This hostname is already verified on another active site."
      end

      domain = site.domains.create!(
        organization_id: site.organization_id,
        company_id: site.company_id,
        hostname: hostname,
        dns_status: "pending",
        ssl_status: "pending"
      )
      WebsiteAuditLog.append!(
        organization_id: site.organization_id,
        company_id: site.company_id,
        event_category: "domain",
        action: "tenant_domain#create",
        outcome: "success",
        record_type: "TenantDomain",
        record_id: domain.id.to_s,
        request_id: request_id,
        metadata: { hostname: domain.hostname, claim_expires_at: domain.claim_expires_at&.iso8601 },
        **audit_actor(actor)
      )
      domain
    rescue ActiveRecord::RecordNotUnique
      raise DomainConflict, "This hostname already has an active claim on this site or is verified elsewhere."
    end

    def audit_actor(actor)
      if actor.is_a?(User)
        { actor_type: actor.client? ? "client" : "staff", actor_user_id: actor.id }
      else
        { actor_type: "system", actor_label: actor.to_s.presence || "system" }
      end
    end
  end
end
