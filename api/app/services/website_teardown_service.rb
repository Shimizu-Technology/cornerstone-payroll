# frozen_string_literal: true

# Automated Website teardown (#989). Runs from WebsiteTeardownJob when
# org.website.publishing or company.website.publishing turns off (including
# a plan downgrade that revokes the Website entitlement, which closes the
# switch), and when an admin removes a custom domain.
#
# Each run first verifies the isolated runtime, then works under the audited
# Website system scope with every lookup pinned to the job's organization and
# company. The database side happens first and is enough on its own to stop
# public form posts and CORS: the site is marked unpublished, its custom
# domains are removed with a dangling-DNS warning, and the host registry is
# invalidated. Then the static host deletes the deployment and domain
# routing. A host failure raises so the job retries; re-running is harmless.
module WebsiteTeardownService
  TRIGGERS = %w[org_publishing_off company_publishing_off entitlement_revoked domain_removed].freeze
  ACTOR = "WebsiteTeardownJob"

  Result = Data.define(:status, :site_id, :removed_hostnames, :dangling_dns_hostnames)

  module_function

  def teardown_site!(organization_id:, company_id:, trigger:, requested_by_id: nil, adapter: nil)
    raise ArgumentError, "Unknown Website teardown trigger: #{trigger}" unless TRIGGERS.include?(trigger)

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    # A switch turned back on before this job ran wins: the admin publishes again.
    if WebsiteReleaseService.publishing_on?(organization_id, company_id)
      return system_scope(organization_id, company_id, trigger, requested_by_id, "Skip Website teardown: publishing is back on") do
        site = scoped_site(organization_id, company_id)
        audit!(organization_id, company_id, "tenant_site#teardown", "success", site, reason: "Publishing was turned back on",
          metadata: { trigger: trigger, skipped: true, requested_by_user_id: requested_by_id })
        Result.new(status: :skipped, site_id: site&.id, removed_hostnames: [], dangling_dns_hostnames: [])
      end
    end

    adapter ||= WebsitePublisher.adapter
    result, on_host = system_scope(organization_id, company_id, trigger, requested_by_id, "Tear down a Website after publishing turned off") do
      site = scoped_site(organization_id, company_id)
      next [ Result.new(status: :nothing_to_do, site_id: nil, removed_hostnames: [], dangling_dns_hostnames: []), false ] unless site

      unpublish_records!(site, trigger, requested_by_id)
    end
    return result if result.site_id.nil?

    WebsiteHostRegistry.invalidate_public_form_hosts!
    return result unless on_host

    site_key = system_scope(organization_id, company_id, trigger, requested_by_id, "Read a Website site key for teardown") do
      scoped_site(organization_id, company_id)&.site_host_label
    end
    # Re-checked right before the host call: a delayed job from an earlier
    # switch-off must never delete a site that was turned back on and
    # published again since.
    if WebsiteReleaseService.publishing_on?(organization_id, company_id)
      system_scope(organization_id, company_id, trigger, requested_by_id, "Skip Website host teardown: publishing is back on") do
        audit!(organization_id, company_id, "tenant_site#unpublish", "success", nil, reason: "Publishing was turned back on",
          metadata: { trigger: trigger, skipped: true })
      end
      return result
    end
    host_call(organization_id, company_id, trigger, requested_by_id, "tenant_site#unpublish", result) do
      adapter.unpublish(site_key: site_key)
    end
    result
  end

  def teardown_domain!(organization_id:, company_id:, tenant_domain_id:, requested_by_id: nil, adapter: nil)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    adapter ||= WebsitePublisher.adapter
    found = system_scope(organization_id, company_id, "domain_removed", requested_by_id, "Remove a custom domain from the static host") do
      domain = TenantDomain.find_by(id: tenant_domain_id, organization_id: organization_id, company_id: company_id)
      next nil unless domain && %w[removed expired failed].include?(domain.dns_status)

      [ domain.tenant_site.site_host_label, domain.hostname, domain.id ]
    end
    return :skipped unless found

    site_key, hostname, domain_id = found
    result = Result.new(status: :domain_removed, site_id: nil, removed_hostnames: [ hostname ], dangling_dns_hostnames: [ hostname ])
    host_call(organization_id, company_id, "domain_removed", requested_by_id, "tenant_domain#detach", result, record_id: domain_id) do
      adapter.detach_domain(site_key: site_key, hostname: hostname)
    end
    WebsiteHostRegistry.invalidate_public_form_hosts!
    :detached
  end

  # The database half of a site teardown, inside the system scope. Returns
  # [Result, whether anything may be on the static host].
  #
  # A site may be on the host if it ever had a release (deployed, or still
  # uploading when this ran) or a custom domain attached there. Those rows
  # outlive this teardown, so a retry after a host failure still unpublishes;
  # unpublishing a site the host doesn't have is a no-op.
  def unpublish_records!(site, trigger, requested_by_id, now: Time.current)
    ApplicationRecord.transaction do
      locked = TenantSite.lock("FOR UPDATE").find(site.id)
      live = locked.published_release
      on_host = locked.releases.exists? || locked.domains.where.not(verified_at: nil).exists?
      live.update!(status: "unpublished") if live && live.status == "live"
      # A publish still uploading must not go live afterwards: WebsitePublishJob
      # sees this and takes its upload back down.
      locked.releases.where(status: "building").find_each { |building| building.update!(status: "unpublished") }
      locked.update!(status: "unpublished", published_release: nil) if locked.status == "published" || locked.published_release_id

      routed = locked.domains.where(dns_status: "verified").or(locked.domains.where(dns_status: "pending").where.not(verified_at: nil)).to_a
      routed.each do |domain|
        domain.update!(dns_status: "removed", ssl_status: "removed", is_primary: false, dangling_dns_warning_at: now)
      end
      hostnames = routed.map(&:hostname)
      audit!(locked.organization_id, locked.company_id, "tenant_site#teardown", "success", locked,
        metadata: { trigger: trigger, unpublished_release_id: live&.id, removed_hostnames: hostnames,
                    requested_by_user_id: requested_by_id })
      [
        Result.new(status: :torn_down, site_id: locked.id, removed_hostnames: hostnames, dangling_dns_hostnames: hostnames),
        on_host
      ]
    end
  end

  # Calls the static host, then records the outcome. Host errors are
  # recorded and re-raised so the job retries.
  def host_call(organization_id, company_id, trigger, requested_by_id, action, result, record_id: nil)
    yield
    system_scope(organization_id, company_id, trigger, requested_by_id, "Record a Website teardown on the static host") do
      audit!(organization_id, company_id, action, "success", nil, record_id: record_id,
        metadata: { trigger: trigger, hostnames: result.removed_hostnames })
    end
  rescue WebsitePublisher::Error => error
    system_scope(organization_id, company_id, trigger, requested_by_id, "Record a failed Website teardown on the static host") do
      audit!(organization_id, company_id, action, "error", nil, record_id: record_id, reason: error.message,
        metadata: { trigger: trigger, error_class: error.class.name, hostnames: result.removed_hostnames })
    end
    PayrollTelemetry.log(:error, "website_teardown_host_failed", organization_id: organization_id, company_id: company_id,
      action: action, error_class: error.class.name)
    raise
  end

  def system_scope(organization_id, company_id, trigger, requested_by_id, reason, &)
    TenantScope.as_website_system(
      reason: reason, actor: ACTOR, organization_id: organization_id, company_id: company_id,
      action: "website#teardown", metadata: { trigger: trigger, requested_by_user_id: requested_by_id }, &
    )
  end

  def scoped_site(organization_id, company_id)
    TenantSite.find_by(organization_id: organization_id, company_id: company_id)
  end

  def audit!(organization_id, company_id, action, outcome, site, reason: nil, record_id: nil, metadata: {})
    WebsiteAuditLog.append!(
      organization_id: organization_id, company_id: company_id, actor_type: "system", actor_label: ACTOR,
      event_category: "teardown", action: action, outcome: outcome, reason: reason,
      record_type: site ? "TenantSite" : (record_id ? "TenantDomain" : nil), record_id: (site&.id || record_id)&.to_s,
      request_id: Current.request_id, metadata: metadata
    )
  end
end
