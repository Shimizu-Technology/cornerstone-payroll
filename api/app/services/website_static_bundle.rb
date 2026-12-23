# frozen_string_literal: true

require "digest"
require "erb"
require "json"

# Builds the self-contained static bundle for a Website release (#989) from
# the release's immutable snapshot: one pre-rendered HTML page per visible
# page (plus the Business Tax Inquiry page for tax firms), a 404 page, the
# stylesheet and form script, sitemap.xml, robots.txt, the host's
# _redirects/_headers files (with a migrated firm's legacy routes first), and
# a static /portal fallback page.
#
# Pages load nothing from the API: every word is already in the HTML, so the
# site stays up whatever happens to Rails. Only sending a form calls the API,
# straight from the browser to the snapshot's api_origin, and a failed send
# shows the office's phone and email instead.
#
# Rendering is deterministic (no clocks, no randomness), so rebuilding a
# snapshot always yields the same files and sha256. Every tenant-authored
# value is HTML-escaped, and links pass the same checks as the React templates.
class WebsiteStaticBundle
  # Rollback verifies the original bytes, including CSS and whitespace.
  FORMAT = 5
  SUPPORTED_FORMATS = [ 1, 2, 3, 4, 5 ].freeze
  # The sitemap protocol's XML namespace identifier (not a host we contact).
  SITEMAP_NAMESPACE = "http://www.sitemaps.org/schemas/sitemap/0.9"
  BUSINESS_INQUIRY_PATH = "/intake/business/"
  FORM_ENDPOINT_PATH = "/api/v1/public/website_forms"

  class Invalid < StandardError; end

  Result = Data.define(:files, :sha256) do
    def bytes
      files.values.sum(&:bytesize)
    end

    def manifest
      files.transform_values { |body| Digest::SHA256.hexdigest(body) }
    end
  end

  def self.build(snapshot, media_loader: WebsiteMediaStorage.method(:load))
    new(snapshot, media_loader: media_loader).build
  end

  Manifest = Data.define(:manifest, :bytes, :sha256)

  # Publishing records the same artifact without fetching objects while the site is locked.
  def self.build_manifest(snapshot)
    new(snapshot, media_loader: nil).build
  end

  # SHA-256 over every path and file body, in path order.
  def self.digest(files)
    digest_manifest(files.transform_values { |body| Digest::SHA256.hexdigest(body) })
  end

  def self.digest_manifest(files)
    sha = Digest::SHA256.new
    files.keys.sort.each do |path|
      sha << path << "\0" << files.fetch(path) << "\n"
    end
    sha.hexdigest
  end

  def initialize(snapshot, media_loader: WebsiteMediaStorage.method(:load))
    @media_loader = media_loader
    @snapshot = snapshot.to_h.deep_stringify_keys
    @format = @snapshot["format"]
    raise Invalid, "Unsupported snapshot format" unless SUPPORTED_FORMATS.include?(@format)

    @media = @snapshot.fetch("media", []) if @format >= 3

    @site = @snapshot.fetch("site")
    if @format >= 5
      provider, id = @site.fetch("seo_metadata", {}).values_at("analytics_provider", "analytics_id")
      raise Invalid, "Invalid analytics settings" unless TenantSite.analytics_valid?(provider, id)

      @analytics = provider.presence
    end
    @hosts = @snapshot.fetch("hosts")
    canonical = @hosts["canonical"].to_s
    raise Invalid, "The release has no canonical host" unless WebsiteHostRegistry::BASE_DOMAIN_PATTERN.match?(canonical)

    raw_portal = @snapshot["portal_url"].presence
    @portal_url = raw_portal && WebsitePublisher.https_origin(raw_portal)
    raise Invalid, "The release's portal URL isn't an https:// origin" if raw_portal && @portal_url != raw_portal

    # /portal belongs to the portal redirect, so a page there is left out.
    @pages = Array(@snapshot.fetch("pages")).reject { |page| @portal_url && page["slug"].to_s.casecmp?("portal") }
    raise Invalid, "The release has no pages to publish" if @pages.empty?
    validate_custom_pages! unless @format == 1
    validate_public_media!([ @site, @pages ]) if @format >= 5
  end

  def build
    build_files
  rescue WebsiteRedirectManifest::Invalid => error
    raise Invalid, error.message
  end

  private

  # The embedded preview data is public too, including unused fallback URLs.
  def validate_public_media!(data)
    case data
    when Array
      data.each { |item| validate_public_media!(item) }
    when Hash
      data.each do |key, value|
        if %w[image_url logo_url og_image_url favicon_url].include?(key) &&
            value.to_s.match?(%r{/api/v1/|r2\.cloudflarestorage\.com|\.r2\.dev|[?&](?:x-amz-|signature=|x-goog-signature=)}i)
          raise Invalid, "Choose a public image or upload it to the media library"
        end
        validate_public_media!(value)
      end
    end
  end

  def validate_custom_pages!
    raise Invalid, "Too many pages" if @pages.size > WebsitePageSchema::MAX_PAGES_PER_SITE
    @pages.each do |page|
      next if WebsitePageSchema::PAGE_KEYS.include?(page["page_key"])

      unless WebsitePageSchema.custom_key?(page["page_key"]) && WebsitePageSchema.custom_slug?(page["slug"])
        raise Invalid, "Invalid custom page address"
      end

      errors = WebsitePageSchema.validate_sections(page["sections"], template_key: @site["template_key"], page_key: page["page_key"])
      raise Invalid, "Invalid custom page content" if errors.any?
    end
  end

  def build_files
    renderer = PageRenderer.new(
      format: @format,
      site: @site,
      media: @media,
      pages: @pages,
      canonical_origin: canonical_origin,
      form_endpoint: form_endpoint,
      generated_at: @snapshot["generated_at"]
    )
    files = {}
    media = {}
    Array(@media).each do |entry|
      path = entry.fetch("bundle_path")
      unless path.match?(%r{\A/assets/media/[a-f0-9]{16,64}\.(?:webp|png|jpg|jpeg|mp4|webm)\z})
        raise Invalid, "Invalid media path"
      end
      # Several library entries can share a single content-addressed file.
      media[path] = entry
      next unless @media_loader

      bytes = @media_loader.call(entry)
      raise Invalid, "Media checksum failed" unless bytes && Digest::SHA256.hexdigest(bytes) == entry.fetch("sha256")

      files[path] = bytes.b
    end
    @pages.each { |page| files[file_path(renderer.page_path(page))] = renderer.page_html(page) }
    if renderer.business_inquiry?
      files[file_path(BUSINESS_INQUIRY_PATH)] = renderer.business_inquiry_html
    end
    files["/404.html"] = renderer.not_found_html
    files["/assets/site.css"] = Assets.stylesheet(renderer.colors, format: @format)
    files["/assets/site.css"] += Assets::MEDIA if @format >= 3
    files["/assets/site.css"] += Assets::DIRECTORY if @format >= 4
    files["/assets/site.css"] += Assets::TOURS if renderer.tours?
    files["/assets/analytics.js"] = Assets::GA4 if analytics == "ga4"
    files["/assets/site.js"] = Assets::SCRIPT
    files["/sitemap.xml"] = sitemap(renderer)
    files["/robots.txt"] = robots
    files["/_headers"] = headers_file
    files["/_redirects"] = WebsiteRedirectManifest.redirects_file(redirect_rules(renderer))
    files["/portal/index.html"] = renderer.redirect_html(@portal_url) if @portal_url
    unless @media_loader
      hashes = files.transform_values { |body| Digest::SHA256.hexdigest(body) }
      hashes.merge!(media.transform_values { |entry| entry.fetch("sha256") })
      size = files.values.sum(&:bytesize) + media.values.sum { |entry| entry.fetch("byte_size") }
      return Manifest.new(manifest: hashes.sort.to_h, bytes: size, sha256: self.class.digest_manifest(hashes))
    end

    files = files.sort.to_h.freeze
    Result.new(files: files, sha256: self.class.digest(files))
  end

  def canonical_origin
    "https://#{@hosts.fetch('canonical')}"
  end

  def form_endpoint
    origin = WebsitePublisher.https_origin(@snapshot["api_origin"])
    origin && "#{origin}#{FORM_ENDPOINT_PATH}"
  end

  def file_path(url_path)
    url_path == "/" ? "/index.html" : "#{url_path.chomp('/')}/index.html"
  end

  # Platform rules (legacy routes, p4.06) are checked again here and may
  # never cover a published page, so every page stays a static file.
  def redirect_rules(renderer)
    platform = WebsiteRedirectManifest.normalize_platform_rules(@snapshot["platform_redirects"])
    pages = @pages.map { |page| renderer.page_path(page).chomp("/").presence || "/" }.to_set
    covered = platform.map { |rule| rule.fetch("from").downcase.chomp("/").presence || "/" }.select { |from| pages.include?(from) }
    raise Invalid, "Platform redirects cannot cover a published page: #{covered.sort.join(', ')}" if covered.any?

    WebsiteRedirectManifest.ordered_rules(platform_rules: platform, portal_url: @portal_url, tenant_rules: @snapshot["redirects"])
  end

  def robots_index?
    @site.fetch("seo_metadata", {})["robots_index"] != false
  end

  def sitemap(renderer)
    lastmod = @snapshot["generated_at"].to_s[0, 10]
    paths = @pages.map { |page| renderer.page_path(page) }
    paths << BUSINESS_INQUIRY_PATH if renderer.business_inquiry?
    urls = paths.map do |path|
      lastmod_tag = lastmod.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? "<lastmod>#{lastmod}</lastmod>" : ""
      "  <url><loc>#{ERB::Util.html_escape("#{canonical_origin}#{path}")}</loc>#{lastmod_tag}</url>"
    end
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <urlset xmlns="#{SITEMAP_NAMESPACE}">
      #{urls.join("\n")}
      </urlset>
    XML
  end

  def robots
    return "User-agent: *\nDisallow: /\n" unless robots_index?

    "User-agent: *\nAllow: /\nSitemap: #{canonical_origin}/sitemap.xml\n"
  end

  ANALYTICS_ORIGINS = {
    "plausible" => %w[https://plausible.io https://plausible.io],
    "cloudflare_web_analytics" => %w[https://static.cloudflareinsights.com https://cloudflareinsights.com],
    "ga4" => %w[https://www.googletagmanager.com https://www.google-analytics.com https://region1.google-analytics.com]
  }.freeze

  attr_reader :analytics

  def embeds?
    @pages.any? { |page| Array(page["sections"]).any? { |section| section.is_a?(Hash) && section["type"] == "video_embed" } }
  end

  def headers_file
    connect = WebsitePublisher.https_origin(@snapshot["api_origin"]) || "'none'"
    scripts = "'self'"
    if analytics
      script, *hosts = ANALYTICS_ORIGINS.fetch(analytics)
      scripts += " #{script}"
      connect = [ connect == "'none'" ? nil : connect, *hosts ].compact.join(" ")
    end
    csp = [
      "default-src 'none'", "script-src #{scripts}", "style-src 'self'", "img-src 'self' https: data:",
      "connect-src #{connect}", "form-action 'none'", "base-uri 'none'", "frame-ancestors 'none'"
    ].join("; ")
    csp += "; media-src 'self'" if @format >= 3
    csp += "; frame-src https://www.youtube-nocookie.com https://player.vimeo.com" if @format >= 3 && embeds?
    <<~HEADERS
      /*
        Content-Security-Policy: #{csp}
        X-Content-Type-Options: nosniff
        X-Frame-Options: DENY
        Referrer-Policy: strict-origin-when-cross-origin
        Permissions-Policy: camera=(), microphone=(), geolocation=()
    HEADERS
  end
end
