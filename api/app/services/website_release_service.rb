# frozen_string_literal: true

# Publish and rollback for Universal Website static releases (#989).
#
# Publishing has two halves:
# 1. request_publish! runs in the admin's Website scope. It freezes the site
#    into an immutable TenantSiteRelease snapshot (pages, branding, hosts,
#    /portal URL, redirect rules, form API origin), builds the bundle once to
#    record its sha256 and per-file digests, and leaves the release
#    "building" for WebsitePublishJob.
# 2. deploy! runs in WebsitePublishJob under the audited Website system
#    scope. It refuses unless the isolated runtime verifies, writes aren't
#    paused, the publisher is configured, and publishing is still on; then it
#    rebuilds the bundle from the snapshot, checks the sha256 still matches,
#    deploys it atomically, and moves the site's live pointer. It makes one
#    host deploy at most (#1332): before calling the host a run atomically
#    claims the release (a claim marker in deploy_id), so a second run
#    starts no deploy; the host's deploy ID replaces the marker the moment
#    the host accepts it, and any host failure marks the release failed
#    with the reason.
#
# rollback! re-points the site at an earlier release in one step: the host
# restores that release's deploy (or, if the host has pruned it, redeploys
# the release's own snapshot), then the live pointer moves in one transaction.
module WebsiteReleaseService
  class Refused < StandardError
    attr_reader :code, :status

    def initialize(message, code:, status: :unprocessable_content)
      @code = code
      @status = status
      super(message)
    end
  end

  class MaintenanceActive < StandardError; end

  BUILD_TIMEOUT = 30.minutes
  # Held in deploy_id from the claim until the host returns a deploy ID.
  # Never a host deploy, never shown to admins.
  DEPLOY_CLAIM_PREFIX = "claim:"
  NOTES_MAX = 2_000
  ROLLBACK_SOURCES = %w[live rolled_back unpublished].freeze
  SNAPSHOT_MAX_BYTES = 450_000

  module_function

  # Call inside TenantScope.with_website_org / with_website_company.
  # platform_redirects are code-generated legacy routes
  # (TaxMigration::LegacyRedirectManifest); [] clears them, and nil carries
  # them forward (carried_platform_rules).
  def request_publish!(site:, actor:, portal_url:, redirects: nil, platform_redirects: nil, notes: nil, request_id: nil,
                       now: Time.current)
    raise Refused.new(WebsitePublisher.configuration_failure, code: "website_publisher_unconfigured", status: :service_unavailable) unless WebsitePublisher.configured?

    normalized_notes = normalize_notes!(notes)
    ApplicationRecord.transaction do
      locked = TenantSite.lock("FOR UPDATE").find(site.id)
      expire_stale_builds!(locked, now)
      if locked.releases.where(status: "building").exists?
        raise Refused.new("A publish is already in progress. Wait for it to finish, then try again.",
          code: "website_publish_in_progress", status: :conflict)
      end

      # Without new rules, keep the rules of what's live now, so publishing
      # after a rollback never brings back a rolled-back release's rules.
      live = locked.status == "published" ? locked.published_release&.snapshot : nil
      rules = redirects.nil? ? Array(live&.dig("redirects")) : WebsiteRedirectManifest.normalize_tenant_rules(redirects)
      platform_rules = if platform_redirects.nil?
        carried_platform_rules(locked, live, portal_url)
      else
        WebsiteRedirectManifest.normalize_platform_rules(platform_redirects)
      end
      snapshot = build_snapshot(locked, portal_url: portal_url, redirects: rules, platform_redirects: platform_rules,
        generated_at: now)
      release = locked.releases.create!(
        organization_id: locked.organization_id,
        company_id: locked.company_id,
        version_number: (locked.releases.maximum(:version_number) || 0) + 1,
        status: "building",
        snapshot: snapshot,
        published_by: actor.is_a?(User) ? actor : nil,
        notes: normalized_notes
      )
      audit!(locked, actor, action: "tenant_site_release#publish_requested", outcome: "success", request_id: request_id,
        record: release, metadata: { version_number: release.version_number, sha256: snapshot.dig("artifact", "sha256") })
      release
    end
  rescue WebsiteRedirectManifest::Invalid => error
    raise Refused.new(error.message, code: "website_redirects_invalid")
  rescue WebsiteStaticBundle::Invalid => error
    raise Refused.new(error.message, code: "website_nothing_to_publish")
  end

  # Runs from WebsitePublishJob. Returns :live, :failed, :superseded, or :skipped.
  #
  # The switch check may enter a Payroll company scope, and the host call is
  # slow. Load the snapshot, claim a verified build and record the outcome
  # in separate short Website scopes. All object and host I/O runs between them.
  #
  # A teardown can land while the files upload. It marks the building
  # release unpublished under the site lock, so the final scope sees that
  # and takes this deploy back off the host instead of going live. If the
  # switch is off when the upload finishes, the deploy comes straight back
  # down too; a host failure there queues WebsiteTeardownJob so the site
  # never stays live with publishing off.
  def deploy!(release_id:, organization_id:, company_id:, requested_by_id: nil, adapter: nil)
    raise MaintenanceActive, "Writes are paused for maintenance" if WriteMaintenance.enabled?

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    adapter ||= WebsitePublisher.adapter
    scope = { organization_id: organization_id, company_id: company_id, requested_by_id: requested_by_id }
    still_on = publishing_on?(organization_id, company_id)

    snapshot = in_system_scope(release_id, scope, "Read a Website release for the static host") do |release, site|
      next :skipped if release.deploy_id.present?
      next fail_release!(release, site, "Website publishing is off", requested_by_id) unless still_on

      release.snapshot
    end
    return snapshot unless snapshot.is_a?(Hash)

    # The immutable snapshot is sufficient for all downloads. A teardown or a
    # competing job may finish while we build, so recheck before claiming.
    build_error = nil
    bundle = begin
      WebsiteStaticBundle.build(snapshot)
    rescue WebsiteStaticBundle::Invalid, KeyError => error
      build_error = "The release snapshot can't be built (#{error.class.name})"
      nil
    end
    still_on = publishing_on?(organization_id, company_id)
    prepared = in_system_scope(release_id, scope, "Claim a verified Website release") do |release, site|
      next :skipped if release.deploy_id.present?
      next fail_release!(release, site, "Website publishing is off", requested_by_id) unless still_on
      next fail_release!(release, site, build_error, requested_by_id) if build_error
      if bundle.sha256 != release.snapshot.dig("artifact", "sha256")
        next fail_release!(release, site, "The release snapshot no longer matches its recorded sha256", requested_by_id)
      end

      # The claim is one conditional UPDATE, committed before the host call:
      # of two runs that both got here, Postgres lets only one set it.
      claim = "#{DEPLOY_CLAIM_PREFIX}#{SecureRandom.hex(8)}"
      claimed = TenantSiteRelease.where(id: release.id, status: "building", deploy_id: nil).update_all(deploy_id: claim, updated_at: Time.current)
      if claimed.zero?
        PayrollTelemetry.log(:warn, "website_publish_duplicate_skipped", release_id: release.id)
        next :skipped
      end

      { site_key: site.site_host_label, primary_host: release.snapshot.dig("hosts", "default"), claim: claim }
    end
    return prepared unless prepared.is_a?(Hash)

    failure = nil
    failure_deploy_id = nil
    deploy = begin
      adapter.deploy(site_key: prepared[:site_key], primary_host: prepared[:primary_host], files: bundle.files,
        on_created: ->(deploy_id) { record_deploy_started!(release_id, scope, prepared[:claim], deploy_id) })
    rescue WebsitePublisher::Error => error
      # Never retried: another try would spend another host deploy.
      PayrollTelemetry.log(:error, "website_publish_deploy_failed", release_id: release_id, error_class: error.class.name)
      failure = error.message
      failure_deploy_id = error.deploy_id
      nil
    end
    if deploy && !publishing_on?(organization_id, company_id)
      take_down!(adapter, prepared[:site_key], organization_id, company_id, requested_by_id)
      failure = "Website publishing was turned off during the deploy"
    end
    known_deploy_id = deploy&.deploy_id || failure_deploy_id

    outcome = TenantScope.as_website_system(
      reason: "Record a Website release deploy", actor: "WebsitePublishJob", organization_id: organization_id,
      company_id: company_id, action: "tenant_site_release#deploy", metadata: { release_id: release_id, requested_by_user_id: requested_by_id }
    ) do
      ApplicationRecord.transaction do
        release = TenantSiteRelease.find_by(id: release_id, organization_id: organization_id, company_id: company_id)
        next :skipped unless release

        site = TenantSite.lock("FOR UPDATE").find(release.tenant_site_id)
        release.reload
        # Swap the claim for the host's deploy ID (or clear it), even if
        # recording it as the host accepted it failed.
        release.deploy_id = known_deploy_id&.to_s&.truncate(200, omission: "") if claim_marker?(release.deploy_id) || release.deploy_id.nil?
        unless release.status == "building"
          release.save! if release.deploy_id_changed?
          next superseded(site)
        end
        next fail_release!(release, site, failure, requested_by_id) if failure
        # The site's address can't change mid-publish (TenantSite refuses it),
        # but a release built for another address must never go live.
        if site.default_host != release.snapshot.dig("hosts", "default") || site.site_host_label != prepared[:site_key]
          fail_release!(release, site, "The site's address changed during the publish", requested_by_id)
          next superseded(site)
        end

        go_live!(site, release, deploy, previous_status: nil)
        system_audit!(site, action: "tenant_site_release#deploy", outcome: "success", record: release,
          metadata: { version_number: release.version_number, deploy_id: deploy.deploy_id, sha256: bundle.sha256,
                      files: bundle.files.size, bytes: bundle.bytes, requested_by_user_id: requested_by_id })
        :live
      end
    end
    return outcome unless outcome.is_a?(Hash)

    # This release stopped building while its files uploaded: a teardown
    # unpublished the site, or a newer release went live. Put the host back
    # the way the database says it is.
    if deploy && outcome[:restore_deploy_id]
      begin
        adapter.restore(site_key: prepared[:site_key], deploy_id: outcome[:restore_deploy_id])
      rescue WebsitePublisher::Error => error
        PayrollTelemetry.log(:error, "website_publish_restore_failed", release_id: release_id, error_class: error.class.name)
        raise
      end
    elsif deploy
      take_down!(adapter, prepared[:site_key], organization_id, company_id, requested_by_id)
    end
    :superseded
  end

  # Yields the still-building release and its site inside an audited Website
  # system scope, or returns :skipped when there's nothing left to do. Every
  # lookup carries the job's organization and company, so a release ID from
  # another tenant finds nothing.
  def in_system_scope(release_id, scope, reason)
    release_system_scope(release_id, scope, reason) do
      release = TenantSiteRelease.find_by(id: release_id, organization_id: scope.fetch(:organization_id), company_id: scope.fetch(:company_id))
      next :skipped unless release&.status == "building"

      yield release, release.tenant_site
    end
  end

  def release_system_scope(release_id, scope, reason, &)
    TenantScope.as_website_system(
      reason: reason, actor: "WebsitePublishJob", organization_id: scope.fetch(:organization_id),
      company_id: scope.fetch(:company_id), action: "tenant_site_release#deploy",
      metadata: { release_id: release_id, requested_by_user_id: scope[:requested_by_id] }, &
    )
  end

  # Swaps this run's claim for the host's deploy ID as soon as the host
  # accepts the deploy, so an operator can find it if it never finishes.
  # The swap holds whatever the release's status is now.
  def record_deploy_started!(release_id, scope, claim, deploy_id)
    release_system_scope(release_id, scope, "Record the static host deploy a Website release started") do
      TenantSiteRelease.where(id: release_id, organization_id: scope.fetch(:organization_id), company_id: scope.fetch(:company_id), deploy_id: claim)
        .update_all(deploy_id: deploy_id.to_s.truncate(200, omission: ""), updated_at: Time.current)
    end
  rescue StandardError => error
    # The deploy is already under way; failing to note it mustn't abandon it.
    PayrollTelemetry.log(:error, "website_publish_deploy_id_unrecorded", release_id: release_id, error_class: error.class.name)
  end

  # What the host should serve once a release lost its race: the site's
  # current release, or nothing.
  def superseded(site)
    live = site.status == "published" ? site.published_release : nil
    { restore_deploy_id: live&.deploy_id }
  end

  # Takes a site off the static host. If the host can't be reached, queues
  # WebsiteTeardownJob, which retries until it is gone.
  def take_down!(adapter, site_key, organization_id, company_id, requested_by_id)
    adapter.unpublish(site_key: site_key)
  rescue WebsitePublisher::Error => error
    PayrollTelemetry.log(:error, "website_publish_takedown_failed", organization_id: organization_id, company_id: company_id,
      error_class: error.class.name)
    trigger = company_id ? "company_publishing_off" : "org_publishing_off"
    WebsiteTeardownJob.perform_later(organization_id, company_id, trigger, requested_by_id)
  end

  # One-click rollback, called from the admin API outside any Website scope
  # so no database connection is held across the host call. The release is
  # checked in the admin's Website scope, the host restores its deploy (or,
  # if the host pruned it, redeploys its own snapshot), the publishing switch
  # is checked again, and only then does the live pointer move.
  def rollback!(organization_id:, company_id:, release_id:, actor:, request_id: nil, adapter: WebsitePublisher.adapter, now: Time.current)
    target = tenant_scope(organization_id, company_id) do
      site = tenant_site(organization_id, company_id)
      release = site && site.releases.find_by(id: release_id)
      raise Refused.new("Release not found.", code: "website_release_not_found", status: :not_found) unless release

      check_rollback!(site, release, now)
      { site_key: site.site_host_label, deploy_id: release.deploy_id, snapshot: release.snapshot }
    end
    raise Refused.new("Turn on Website publishing first.", code: "website_publishing_off", status: :conflict) unless publishing_on?(organization_id, company_id)

    deploy = begin
      adapter.restore(site_key: target[:site_key], deploy_id: target[:deploy_id])
    rescue WebsitePublisher::NotFound
      bundle = WebsiteStaticBundle.build(target[:snapshot])
      if bundle.sha256 != target[:snapshot].dig("artifact", "sha256")
        raise Refused.new("That release's files no longer match its recorded fingerprint.", code: "website_release_corrupt")
      end

      adapter.deploy(site_key: target[:site_key], primary_host: target[:snapshot].dig("hosts", "default"), files: bundle.files)
    end
    unless publishing_on?(organization_id, company_id)
      take_down!(adapter, target[:site_key], organization_id, company_id, actor.try(:id))
      raise Refused.new("Website publishing was turned off during the rollback.", code: "website_publishing_off", status: :conflict)
    end

    tenant_scope(organization_id, company_id) do
      ApplicationRecord.transaction do
        site = TenantSite.lock("FOR UPDATE").find(tenant_site(organization_id, company_id).id)
        release = site.releases.find(release_id)
        check_rollback!(site, release, now)
        previous_id = site.published_release_id
        go_live!(site, release, deploy, previous_status: "rolled_back", now: now)
        audit!(site, actor, action: "tenant_site_release#rollback", outcome: "success", request_id: request_id, record: release,
          metadata: { version_number: release.version_number, deploy_id: deploy.deploy_id, from_release_id: previous_id })
        release
      end
    end
  end

  # Only a release that actually went live can be restored. One whose
  # deploy was interrupted before going live (a teardown mid-upload leaves it
  # unpublished with a deploy ID) never counts.
  def restorable?(release)
    ROLLBACK_SOURCES.include?(release.status) && host_deploy_id(release).present? && release.published_at.present?
  end

  # The release's deploy on the host; nil while only a claim is held.
  def host_deploy_id(release)
    release.deploy_id unless claim_marker?(release.deploy_id)
  end

  def claim_marker?(deploy_id)
    deploy_id.to_s.start_with?(DEPLOY_CLAIM_PREFIX)
  end

  def check_rollback!(site, release, now)
    unless restorable?(release)
      raise Refused.new("That release was never published, so there's nothing to roll back to.", code: "website_release_not_restorable")
    end
    if site.published_release_id == release.id && site.status == "published"
      raise Refused.new("That release is already live.", code: "website_release_already_live", status: :conflict)
    end
    if site.releases.where(status: "building").where(created_at: (now - BUILD_TIMEOUT)..).exists?
      raise Refused.new("A publish is in progress. Wait for it to finish, then try again.", code: "website_publish_in_progress", status: :conflict)
    end
  end

  def tenant_scope(organization_id, company_id, &)
    if company_id
      TenantScope.with_website_company(organization_id, company_id, &)
    else
      TenantScope.with_website_org(organization_id, &)
    end
  end

  def tenant_site(organization_id, company_id)
    TenantSite.find_by(organization_id: organization_id, company_id: company_id)
  end

  # Whether the scope's publishing switch is on and the module still
  # permitted, read without entering a Website scope.
  def publishing_on?(organization_id, company_id)
    if company_id.nil?
      state = WebsiteDomainService.org_runtime_state(organization_id)
      return state.present? && state.fetch(:permitted) && state.fetch(:publishing_on)
    end

    company = TenantScope.with_company(company_id) { Company.find_by(id: company_id, organization_id: organization_id) }
    return false if company.nil? || company.practice_copy?

    state = WebsiteDomainService.company_runtime_state(company)
    state.fetch(:permitted) && state.fetch(:publishing_on)
  end

  # The platform rules a publish without new ones keeps, or nil for none.
  # While a release is live it decides, so publishing after a rollback never
  # brings back a rolled-back release's rules. With nothing live (a new or
  # torn-down site), the newest release that recorded platform rules
  # decides, an explicit [] included, so a teardown doesn't lose them.
  #
  # Rules aimed at the firm's portal are rebuilt on the portal URL this
  # publish uses (the portal label can change before the portal opens), and
  # dropped when there's no portal now. Earlier releases keep their own
  # snapshots for rollback.
  def carried_platform_rules(site, live, portal_url)
    source = live || site.releases.where("snapshot ->> 'platform_redirects' IS NOT NULL").order(version_number: :desc).first&.snapshot
    return nil unless source&.key?("platform_redirects")

    old_origin = source["portal_url"].presence
    Array(source["platform_redirects"]).filter_map do |rule|
      target = rule.fetch("to")
      to_portal = old_origin && (target == old_origin || target.start_with?("#{old_origin}/"))
      next rule unless to_portal || WebsiteRedirectManifest.reserved?(rule.fetch("from"), %w[/portal])
      next nil if portal_url.blank?

      to_portal ? rule.merge("to" => "#{portal_url}#{target.delete_prefix(old_origin)}") : rule
    end
  end

  def build_snapshot(site, portal_url:, redirects:, generated_at:, platform_redirects: nil)
    default_host = site.default_host
    raise Refused.new("The base domain for published sites isn't configured.", code: "website_publisher_unconfigured", status: :service_unavailable) unless default_host

    pages = site.pages.ordered.select(&:visible).map do |page|
      page.slice(:page_key, :title, :slug, :seo_title, :seo_description, :sections, :position, :show_in_nav).stringify_keys
    end
    if pages.empty?
      raise Refused.new("Add at least one visible page before publishing.", code: "website_nothing_to_publish")
    end

    active_domains = site.domains.where(dns_status: "verified", ssl_status: "active").order(is_primary: :desc, id: :asc).to_a
    snapshot = {
      "format" => WebsiteStaticBundle::FORMAT,
      "generated_at" => generated_at.utc.iso8601,
      "site" => {
        "id" => site.id,
        "site_host_label" => site.site_host_label,
        "template_key" => site.template_key,
        "branding" => site.branding.to_h,
        "seo_metadata" => site.seo_metadata.to_h
      },
      "pages" => pages,
      "hosts" => {
        "default" => default_host,
        "canonical" => active_domains.first&.hostname || default_host,
        "custom" => active_domains.map(&:hostname)
      },
      "api_origin" => WebsitePublisher.public_api_origin,
      "portal_url" => portal_url.presence,
      "redirects" => redirects
    }
    # Only a migrated firm's site carries platform rules (an explicit []
    # records that they were cleared); every other snapshot keeps its
    # earlier shape.
    snapshot["platform_redirects"] = platform_redirects unless platform_redirects.nil?
    assets = TenantSiteMediaAsset.resolve(site, [ snapshot["site"], pages ])
    raise WebsiteStaticBundle::Invalid, "Choose available media from this site" unless assets

    snapshot["media"] = assets.map(&:manifest)
    bundle = WebsiteStaticBundle.build_manifest(snapshot)
    snapshot["artifact"] = { "sha256" => bundle.sha256, "bytes" => bundle.bytes, "files" => bundle.manifest }
    if snapshot.to_json.bytesize > SNAPSHOT_MAX_BYTES
      raise Refused.new("This site has too much content to publish in one release. Shorten some pages and try again.",
        code: "website_release_too_large")
    end

    snapshot
  end

  def go_live!(site, release, deploy, previous_status:, now: Time.current)
    ApplicationRecord.transaction do
      locked = TenantSite.lock("FOR UPDATE").find(site.id)
      previous = locked.published_release
      if previous_status && previous && previous.id != release.id && previous.status == "live"
        previous.update!(status: previous_status)
      end
      release.update!(status: "live", deploy_id: deploy.deploy_id, deploy_url: deploy.deploy_url&.truncate(500, omission: ""),
        published_at: now)
      locked.update!(status: "published", first_published_at: locked.first_published_at || now, published_release: release)
      site.reload
    end
  end

  # A failed release never keeps a claim marker, only a real host deploy ID.
  def fail_release!(release, site, reason, requested_by_id)
    release.update!(status: "failed", deploy_id: host_deploy_id(release), notes: failure_notes(release.notes, reason))
    system_audit!(site, action: "tenant_site_release#deploy", outcome: "error", record: release, reason: reason,
      metadata: { version_number: release.version_number, requested_by_user_id: requested_by_id })
    PayrollTelemetry.log(:warn, "website_publish_failed", tenant_site_id: site.id, release_id: release.id)
    :failed
  end

  def expire_stale_builds!(site, now)
    site.releases.where(status: "building").where(created_at: ...(now - BUILD_TIMEOUT)).find_each do |stale|
      stale.update!(status: "failed", deploy_id: host_deploy_id(stale), notes: failure_notes(stale.notes, "timed out"))
    end
  end

  # The release's notes with the failure line after them. The failure line
  # always fits whole; the earlier notes give way when space runs out.
  def failure_notes(notes, reason)
    line = "Publish failed: #{reason}".truncate(NOTES_MAX)
    room = NOTES_MAX - line.length - 2
    return line if notes.blank? || room < 10

    "#{notes.truncate(room)}\n\n#{line}"
  end

  def normalize_notes!(notes)
    return nil if notes.nil?
    raise Refused.new("Notes must be text.", code: "website_release_notes_invalid") unless notes.is_a?(String)

    trimmed = notes.strip
    raise Refused.new("Keep notes under #{NOTES_MAX} characters.", code: "website_release_notes_invalid") if trimmed.length > NOTES_MAX

    trimmed.presence
  end

  def audit!(site, actor, action:, outcome:, request_id:, record: nil, reason: nil, metadata: {})
    WebsiteAuditLog.append!(
      organization_id: site.organization_id, company_id: site.company_id, event_category: "publish", action: action,
      outcome: outcome, reason: reason, record_type: record&.class&.name, record_id: record&.id&.to_s, request_id: request_id,
      metadata: metadata, **audit_actor(actor)
    )
  end

  def system_audit!(site, action:, outcome:, record: nil, reason: nil, metadata: {})
    audit!(site, "WebsitePublishJob", action: action, outcome: outcome, request_id: Current.request_id, record: record,
      reason: reason, metadata: metadata)
  end

  def audit_actor(actor)
    return { actor_type: actor.client? ? "client" : "staff", actor_user_id: actor.id } if actor.is_a?(User)

    { actor_type: "system", actor_label: actor.to_s.presence || "system" }
  end
end
