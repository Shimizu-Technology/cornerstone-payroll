# frozen_string_literal: true

require "resolv"

# Custom-domain ownership checks and SSL provisioning for Universal Websites
# (#989).
#
# A claimed domain stays dns_status "pending" until both its DNS ownership
# and its certificate are proven, and only then becomes "verified" with
# ssl_status "active". tenant_domain_resolve (and so public form intake and
# CORS) answers only for verified domains, so a domain never serves forms or
# gets CORS headers before it has HTTPS, and the anti-squatting unique index
# on verified hostnames decides any race between two sites.
#
#   1. check!: the admin asks us to check. Database reads and writes run in
#      the admin's Website scope; DNS and static host calls run between
#      them, so no connection is held while they wait. We look up the TXT record
#      _<prefix>.<hostname> for the domain's own random verification token
#      and, where the hostname has a CNAME, require it to point at the site's
#      platform host. Both targets come from ENV, never from code.
#   2. On success we attach the hostname to the site on the static host,
#      record verified_at (ownership proven), give the claim time for the
#      certificate, and queue WebsiteDomainSslJob.
#   3. WebsiteDomainSslJob polls the host. When the certificate is issued the
#      domain flips to verified/active in one write; a failed certificate,
#      an expired claim, or a hostname another site verified first detaches
#      it again.
module WebsiteDomainVerifier
  class Refused < StandardError
    attr_reader :code, :status

    def initialize(message, code:, status: :unprocessable_content)
      @code = code
      @status = status
      super(message)
    end
  end

  SSL_CLAIM_WINDOW = 3.days
  SSL_POLL_INTERVAL = 5.minutes
  CHECKABLE = %w[pending failed].freeze

  # Looks up DNS records with short timeouts. A lookup that errors or times
  # out raises LookupFailed, so it can never pass as "no record". Tests pass
  # their own resolver with the same two methods.
  class Resolver
    class LookupFailed < StandardError; end

    TIMEOUTS = [ 2, 3 ].freeze

    def txt_records(name)
      with_dns { |dns| dns.getresources(name, Resolv::DNS::Resource::IN::TXT).map { |record| record.strings.join } }
    end

    def cname_target(name)
      with_dns do |dns|
        record = dns.getresources(name, Resolv::DNS::Resource::IN::CNAME).first
        record&.name&.to_s
      end
    end

    private

    def with_dns
      Resolv::DNS.open do |dns|
        dns.timeouts = TIMEOUTS
        yield dns
      end
    rescue Resolv::ResolvError, Resolv::ResolvTimeout, SocketError, Errno::ECONNREFUSED => error
      raise LookupFailed, error.class.name
    end
  end

  CheckResult = Data.define(:txt_found, :cname_target, :cname_ok, :ownership_proven, :lookup_failed)

  module_function

  def txt_record_prefix(env: ENV)
    prefix = env.fetch("WEBSITE_DNS_VERIFY_PREFIX", "site-verify").to_s.strip.downcase
    prefix.match?(/\A[a-z0-9-]{1,40}\z/) ? prefix : "site-verify"
  end

  def txt_record_name(domain)
    "_#{txt_record_prefix}.#{domain.hostname}"
  end

  # Setup instructions for the admin: the TXT ownership record and where the
  # hostname must point.
  def instructions(domain, site)
    {
      txt_record: { type: "TXT", name: txt_record_name(domain), value: domain.verification_token },
      routing_record: { type: "CNAME", name: domain.hostname, value: site.default_host,
                        apex_note: "If this is a root domain that can't use a CNAME, use an ALIAS or ANAME record pointing at the same target." }
    }
  end

  # What the admin should delete once a routed domain is removed, so nobody
  # else can point the hostname at their own site.
  def dangling_dns_message(domain, site)
    "Delete the DNS records for #{domain.hostname} at your DNS provider: the CNAME or ALIAS record pointing at " \
      "#{site.default_host || 'our hosting'} and the TXT record #{txt_record_name(domain)}. Until you do, the domain " \
      "still points at our hosting even though it no longer shows your site."
  end

  # Call outside any Website scope (the admin API does). Raises Refused (the
  # caller records the refusal) or returns [domain, CheckResult]; a check
  # that doesn't find the records is audited here as denied.
  def check!(organization_id:, company_id:, domain_id:, actor:, request_id: nil, resolver: Resolver.new,
             adapter: WebsitePublisher.adapter, now: Time.current)
    target = in_tenant_scope(organization_id, company_id) do
      site, domain = load_site_and_domain(organization_id, company_id, domain_id)
      ensure_checkable!(site, domain, now)
      { hostname: domain.hostname, token: domain.verification_token, txt_name: txt_record_name(domain),
        platform_host: site.default_host, site_key: site.site_host_label }
    end

    result = lookup(target, resolver)
    unless result.ownership_proven
      domain = in_tenant_scope(organization_id, company_id) do
        site, domain = load_site_and_domain(organization_id, company_id, domain_id)
        reason = if result.lookup_failed then "DNS lookup failed"
        elsif result.txt_found then "CNAME points elsewhere"
        else "TXT record not found"
        end
        audit!(site, actor, domain, "tenant_domain#verify", "denied", request_id, reason: reason,
          metadata: { txt_found: result.txt_found, cname_target: result.cname_target, lookup_failed: result.lookup_failed })
        domain
      end
      return [ domain, result ]
    end
    unless WebsiteReleaseService.publishing_on?(organization_id, company_id)
      raise Refused.new("Turn on Website publishing first.", code: "website_publishing_off", status: :conflict)
    end

    ssl = begin
      adapter.attach_domain(site_key: target[:site_key], primary_host: target[:platform_host], hostname: target[:hostname])
    rescue WebsitePublisher::DomainConflict
      in_tenant_scope(organization_id, company_id) do
        load_site_and_domain(organization_id, company_id, domain_id).last.update!(dns_status: "failed", ssl_status: "failed")
      end
      raise Refused.new("This hostname is already connected to another site.", code: "domain_conflict", status: :conflict)
    rescue WebsitePublisher::Error => error
      # The alias may already be on the host even though a later step failed.
      # Ownership is proven, so record it: removal, expiry, and teardown then
      # know to detach it, and checking again finishes the setup.
      in_tenant_scope(organization_id, company_id) do
        site, domain = load_site_and_domain(organization_id, company_id, domain_id)
        if CHECKABLE.include?(domain.dns_status)
          domain.update!(verified_at: domain.verified_at || now, claim_expires_at: [ domain.claim_expires_at, now + SSL_CLAIM_WINDOW ].compact.max,
            dns_status: "pending", ssl_status: "pending")
        end
        audit!(site, actor, domain, "tenant_domain#verify", "error", request_id, reason: "static host error while attaching",
          metadata: { ownership_proven: true, error_class: error.class.name })
      end
      raise
    end

    domain = in_tenant_scope(organization_id, company_id) do
      site, domain = load_site_and_domain(organization_id, company_id, domain_id)
      next nil unless CHECKABLE.include?(domain.dns_status)

      domain.update!(verified_at: domain.verified_at || now, claim_expires_at: now + SSL_CLAIM_WINDOW, dns_status: "pending", ssl_status: "pending")
      audit!(site, actor, domain, "tenant_domain#verify", "success", request_id, metadata: { ownership_proven: true, ssl: ssl.to_s })
      WebsiteDomainSslJob.perform_later(domain.id, organization_id, company_id)
      domain
    end
    unless domain
      # Removed while we checked: take it straight back off the host.
      detach_outside!(adapter, target[:site_key], target[:hostname], organization_id, company_id, domain_id)
      raise Refused.new("This domain was removed while it was being checked.", code: "domain_not_checkable", status: :conflict)
    end

    [ domain, result ]
  end

  def load_site_and_domain(organization_id, company_id, domain_id)
    site = TenantSite.find_by(organization_id: organization_id, company_id: company_id)
    domain = site&.domains&.find_by(id: domain_id)
    raise Refused.new("Domain not found", code: "domain_not_found", status: :not_found) unless domain

    [ site, domain ]
  end

  def ensure_checkable!(site, domain, now)
    unless CHECKABLE.include?(domain.dns_status)
      raise Refused.new("Only domains waiting for verification can be checked.", code: "domain_not_checkable", status: :conflict)
    end
    if site.default_host.blank?
      raise Refused.new("The base domain for published sites isn't configured.", code: "website_publisher_unconfigured", status: :service_unavailable)
    end
    if domain.claim_expired?(now)
      TenantDomain.expire_stale_claims!(site: site, now: now)
      raise Refused.new("This domain claim expired. Remove it and add the domain again.", code: "domain_claim_expired", status: :conflict)
    end
    if (owner = WebsiteHostRegistry.resolve(domain.hostname)) && owner[:tenant_site_id] != site.id
      raise Refused.new("This hostname is already verified on another site.", code: "domain_conflict", status: :conflict)
    end
  end

  # TXT must carry the domain's own token; a CNAME, if there is one, must
  # point at the site's platform host. A failed or timed-out lookup fails.
  def lookup(target, resolver)
    lookup_failed = false
    txt = begin
      Array(resolver.txt_records(target.fetch(:txt_name)))
    rescue Resolver::LookupFailed
      lookup_failed = true
      []
    end
    txt_found = txt.any? { |value| ActiveSupport::SecurityUtils.secure_compare(value.to_s.strip, target.fetch(:token)) }
    cname = begin
      WebsiteHostRegistry.normalize_hostname(resolver.cname_target(target.fetch(:hostname)))
    rescue Resolver::LookupFailed
      lookup_failed = true
      nil
    end
    cname_ok = !lookup_failed && (cname.nil? || cname == WebsiteHostRegistry.normalize_hostname(target.fetch(:platform_host)))
    CheckResult.new(txt_found: txt_found, cname_target: cname, cname_ok: cname_ok,
      ownership_proven: txt_found && cname_ok && !lookup_failed, lookup_failed: lookup_failed)
  end

  # Runs from WebsiteDomainSslJob. Returns :active, :pending, :failed,
  # :expired, :publishing_off, or :skipped. The host is asked, and a failed
  # domain detached, outside the Website system scope.
  def poll_ssl!(tenant_domain_id:, organization_id:, company_id:, adapter: nil, now: Time.current)
    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    adapter ||= WebsitePublisher.adapter
    found = system_scope(organization_id, company_id, "Check a custom domain's certificate") do
      domain = TenantDomain.find_by(id: tenant_domain_id, organization_id: organization_id, company_id: company_id)
      waiting = domain&.verified_at && (domain.dns_status == "pending" ||
        (domain.dns_status == "expired" && domain.dangling_dns_warning_at.nil?))
      next nil unless waiting

      { site_key: domain.tenant_site.site_host_label, hostname: domain.hostname,
        expired: domain.dns_status == "expired" || domain.claim_expired?(now) }
    end
    return :skipped unless found

    status = found[:expired] ? :expired : adapter.domain_ssl_status(site_key: found[:site_key], hostname: found[:hostname])
    return :pending if status == :pending
    # Publishing turned off: the teardown removes this routed domain.
    return :publishing_off if status == :active && !WebsiteReleaseService.publishing_on?(organization_id, company_id)

    outcome = system_scope(organization_id, company_id, "Record a custom domain's certificate result") do
      ApplicationRecord.transaction do
        # Locked and re-checked: an admin's removal (or anything else that
        # moved the domain on) since the check above always wins.
        domain = TenantDomain.lock("FOR UPDATE").find_by(id: tenant_domain_id, organization_id: organization_id, company_id: company_id)
        still_waiting = domain && (domain.dns_status == "pending" ||
          (status == :expired && domain.dns_status == "expired" && domain.dangling_dns_warning_at.nil?))
        next :skipped unless still_waiting

        finish!(domain, status, now)
      end
    end
    if %i[failed expired].include?(outcome)
      detach_outside!(adapter, found[:site_key], found[:hostname], organization_id, company_id, tenant_domain_id)
    end
    outcome
  end

  def finish!(domain, status, now)
    site = domain.tenant_site
    case status
    when :active
      begin
        ApplicationRecord.transaction(requires_new: true) do
          domain.update!(dns_status: "verified", ssl_status: "active")
        end
      rescue ActiveRecord::RecordNotUnique
        domain.reload.update!(dns_status: "failed", ssl_status: "failed", dangling_dns_warning_at: now)
        audit!(site, "WebsiteDomainSslJob", domain, "tenant_domain#ssl", "denied", nil, reason: "hostname verified on another site first")
        return :failed
      end
      audit!(site, "WebsiteDomainSslJob", domain, "tenant_domain#ssl", "success", nil, metadata: { hostname: domain.hostname })
      WebsiteHostRegistry.invalidate_public_form_hosts!
      :active
    when :expired
      domain.update!(dns_status: "expired", ssl_status: "removed", dangling_dns_warning_at: now)
      audit!(site, "WebsiteDomainSslJob", domain, "tenant_domain#ssl", "error", nil, reason: "certificate not issued before the claim expired")
      :expired
    else
      domain.update!(dns_status: "failed", ssl_status: "failed", dangling_dns_warning_at: now)
      audit!(site, "WebsiteDomainSslJob", domain, "tenant_domain#ssl", "error", nil, reason: "certificate provisioning failed")
      :failed
    end
  end

  # Detaches a hostname on the static host; if the host can't be reached,
  # WebsiteTeardownJob retries it.
  def detach_outside!(adapter, site_key, hostname, organization_id, company_id, domain_id)
    adapter.detach_domain(site_key: site_key, hostname: hostname)
  rescue WebsitePublisher::Error => error
    PayrollTelemetry.log(:error, "website_domain_detach_failed", tenant_domain_id: domain_id, error_class: error.class.name)
    WebsiteTeardownJob.perform_later(organization_id, company_id, "domain_removed", nil, domain_id)
  end

  def in_tenant_scope(organization_id, company_id, &)
    WebsiteReleaseService.tenant_scope(organization_id, company_id, &)
  end

  def system_scope(organization_id, company_id, reason, &)
    TenantScope.as_website_system(
      reason: reason, actor: "WebsiteDomainSslJob", organization_id: organization_id, company_id: company_id,
      action: "tenant_domain#ssl", &
    )
  end

  def audit!(site, actor, domain, action, outcome, request_id, reason: nil, metadata: {})
    actor_fields = if actor.is_a?(User)
      { actor_type: actor.client? ? "client" : "staff", actor_user_id: actor.id }
    else
      { actor_type: "system", actor_label: actor.to_s }
    end
    WebsiteAuditLog.append!(
      organization_id: site.organization_id, company_id: site.company_id, event_category: "domain", action: action,
      outcome: outcome, reason: reason, record_type: "TenantDomain", record_id: domain.id.to_s, request_id: request_id,
      metadata: { hostname: domain.hostname }.merge(metadata), **actor_fields
    )
  end
end
