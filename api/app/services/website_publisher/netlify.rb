# frozen_string_literal: true

require "digest"
require "json"
require "net/http"

module WebsitePublisher
  # Netlify static host (#989, design-phase-3 §1.2). One Netlify site per
  # tenant site, named <NETLIFY_SITE_NAME_PREFIX><site_host_label>, whose
  # custom domain is the platform host and whose domain aliases are the
  # tenant's verified custom domains. Deploys use Netlify's file-digest API,
  # so a deploy goes live atomically once every file is uploaded, and rollback
  # restores an earlier deploy by ID.
  #
  # ENV:
  #   NETLIFY_API_URL            https:// base of the Netlify REST API (required)
  #   NETLIFY_API_TOKEN          personal or team access token (required)
  #   NETLIFY_ACCOUNT_SLUG       team to create sites under (optional)
  #   NETLIFY_SITE_NAME_PREFIX   prefix keeping site names unique on Netlify (optional)
  class Netlify
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 30
    DEPLOY_POLL_ATTEMPTS = 30
    DEPLOY_POLL_INTERVAL = 2
    SITE_NAME_MAX = 63
    TRANSIENT_NETWORK_ERRORS = [
      Timeout::Error, Net::OpenTimeout, Net::ReadTimeout, SocketError, EOFError, IOError,
      Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH, Errno::ETIMEDOUT, OpenSSL::SSL::SSLError
    ].freeze
    PREFIX_PATTERN = /\A[a-z0-9-]{0,20}\z/

    def self.configuration_failure(env: ENV)
      return "The Netlify API URL isn't configured." unless api_uri(env)
      return "The Netlify API token isn't configured." if env["NETLIFY_API_TOKEN"].to_s.strip.empty?
      return "The Netlify site name prefix must be lowercase letters, digits, or dashes." unless PREFIX_PATTERN.match?(site_name_prefix(env))

      nil
    end

    def self.api_uri(env)
      raw = env["NETLIFY_API_URL"].to_s.strip.delete_suffix("/")
      uri = URI.parse(raw)
      return nil unless uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil?
      # nil, not blank: a trailing bare "?" or "#" is refused too.
      return nil unless uri.query.nil? && uri.fragment.nil?

      uri
    rescue URI::InvalidURIError
      nil
    end

    def self.site_name_prefix(env)
      env["NETLIFY_SITE_NAME_PREFIX"].to_s.strip.downcase
    end

    def initialize(env: ENV, sleeper: ->(seconds) { sleep(seconds) })
      failure = self.class.configuration_failure(env: env)
      raise NotConfigured, failure if failure

      @api = self.class.api_uri(env)
      @token = env["NETLIFY_API_TOKEN"].to_s.strip
      @account_slug = env["NETLIFY_ACCOUNT_SLUG"].to_s.strip.presence
      @prefix = self.class.site_name_prefix(env)
      @sleeper = sleeper
    end

    # Never show the API token in logs, errors, or consoles.
    def inspect
      "#<#{self.class.name} api=#{@api} account=#{@account_slug.inspect} prefix=#{@prefix.inspect}>"
    end

    def deploy(site_key:, primary_host:, files:)
      site = find_site(site_key) || create_site(site_key, primary_host)
      ensure_primary_host!(site, primary_host)
      digests = files.to_h { |path, body| [ normalize_path(path), Digest::SHA1.hexdigest(body) ] }
      created = request(:post, "#{site_path(site)}/deploys", { files: digests })
      deploy_id = created.fetch("id").to_s
      required = Array(created["required"]).to_set
      files.each do |path, body|
        normalized = normalize_path(path)
        next unless required.include?(digests.fetch(normalized))

        request(:put, "/deploys/#{escape_segment(deploy_id)}/files#{escape_path(normalized)}", body, content_type: "application/octet-stream")
      end
      ready = wait_until_ready(deploy_id)
      Deploy.new(deploy_id: deploy_id, deploy_url: ready["deploy_ssl_url"].presence || ready["ssl_url"])
    end

    def restore(site_key:, deploy_id:)
      site = find_site(site_key)
      raise NotFound, "The site is no longer on the static host" unless site

      restored = request(:post, "#{site_path(site)}/deploys/#{escape_segment(deploy_id)}/restore", {})
      Deploy.new(deploy_id: restored.fetch("id", deploy_id), deploy_url: restored["deploy_ssl_url"].presence || restored["ssl_url"])
    end

    def unpublish(site_key:)
      site = find_site(site_key)
      return true unless site

      request(:delete, site_path(site))
      true
    rescue NotFound
      true
    end

    def attach_domain(site_key:, primary_host:, hostname:)
      site = find_site(site_key) || create_site(site_key, primary_host)
      aliases = Array(site["domain_aliases"])
      unless aliases.include?(hostname)
        begin
          request(:patch, site_path(site), { domain_aliases: aliases + [ hostname ] })
        rescue DeployFailed
          raise DomainConflict, "The static host wouldn't add this hostname; another site may already serve it"
        end
      end
      provision_ssl(site)
      ssl_state(site, hostname)
    end

    def domain_ssl_status(site_key:, hostname:)
      site = find_site(site_key)
      return :failed unless site && Array(site["domain_aliases"]).include?(hostname)

      ssl_state(site, hostname)
    end

    def detach_domain(site_key:, hostname:)
      site = find_site(site_key)
      return true unless site

      aliases = Array(site["domain_aliases"])
      request(:patch, site_path(site), { domain_aliases: aliases - [ hostname ] }) if aliases.include?(hostname)
      true
    rescue NotFound
      true
    end

    private

    # <prefix><site_host_label>, or, when that's longer than Netlify allows,
    # a stable shortened name ending in a hash of the full one.
    def site_name(site_key)
      name = "#{@prefix}#{site_key}"
      return name if name.length <= SITE_NAME_MAX

      digest = Digest::SHA256.hexdigest(name)[0, 10]
      "#{name[0, SITE_NAME_MAX - digest.length - 1].delete_suffix('-')}-#{digest}"
    end

    # With a team configured, sites are listed and created only under that
    # team, so a token for several teams never matches another team's site.
    def sites_collection
      @account_slug ? "/#{escape_segment(@account_slug)}/sites" : "/sites"
    end

    def site_path(site)
      "/sites/#{escape_segment(site.fetch('id'))}"
    end

    def find_site(site_key)
      name = site_name(site_key)
      Array(request(:get, "#{sites_collection}?#{URI.encode_www_form(name: name, filter: 'all')}"))
        .find { |site| site.is_a?(Hash) && site["name"] == name }
    end

    def create_site(site_key, primary_host)
      request(:post, sites_collection, { name: site_name(site_key), custom_domain: primary_host })
    end

    def ensure_primary_host!(site, primary_host)
      return if site["custom_domain"] == primary_host

      request(:patch, site_path(site), { custom_domain: primary_host })
    end

    # Netlify issues the certificate once DNS reaches it; until then the
    # request fails and the status stays pending.
    def provision_ssl(site)
      request(:post, "#{site_path(site)}/ssl", {})
    rescue DeployFailed
      nil
    end

    def ssl_state(site, hostname)
      cert = request(:get, "#{site_path(site)}/ssl")
      return :pending unless cert.is_a?(Hash)
      return :failed if cert["state"].to_s == "failed"

      covered = Array(cert["domains"]).map { |domain| WebsiteHostRegistry.normalize_hostname(domain.to_s) }
      return :active if cert["state"].to_s == "issued" && covered.include?(WebsiteHostRegistry.normalize_hostname(hostname))

      :pending
    rescue NotFound, DeployFailed
      :pending
    end

    def wait_until_ready(deploy_id)
      DEPLOY_POLL_ATTEMPTS.times do
        current = request(:get, "/deploys/#{escape_segment(deploy_id)}")
        case current["state"].to_s
        when "ready" then return current
        when "error" then raise DeployFailed, "The static host rejected the deploy"
        end
        @sleeper.call(DEPLOY_POLL_INTERVAL)
      end
      raise Transient, "The static host is still processing the deploy"
    end

    def normalize_path(path)
      normalized = "/#{path.to_s.delete_prefix('/')}"
      if normalized.split("/").any? { |segment| %w[. ..].include?(segment) } || normalized.match?(/[[:cntrl:]\\]/)
        raise DeployFailed, "The bundle has an unsafe file path"
      end

      normalized
    end

    def escape_path(path)
      path.split("/").map { |segment| escape_segment(segment) }.join("/")
    end

    def escape_segment(segment)
      URI.encode_www_form_component(segment.to_s).gsub("+", "%20")
    end

    def request(verb, path, body = nil, content_type: "application/json")
      uri = URI.parse("#{@api}#{path}")
      klass = { get: Net::HTTP::Get, post: Net::HTTP::Post, put: Net::HTTP::Put, patch: Net::HTTP::Patch, delete: Net::HTTP::Delete }.fetch(verb)
      req = klass.new(uri)
      req["Authorization"] = "Bearer #{@token}"
      req["Accept"] = "application/json"
      unless body.nil?
        req["Content-Type"] = content_type
        req.body = content_type == "application/json" ? JSON.generate(body) : body
      end
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, verify_mode: OpenSSL::SSL::VERIFY_PEER,
        open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT, write_timeout: READ_TIMEOUT) do |http|
        http.request(req)
      end
      handle(response)
    rescue *TRANSIENT_NETWORK_ERRORS => error
      raise Transient, "The static host couldn't be reached (#{error.class.name})"
    end

    def handle(response)
      code = response.code.to_i
      case code
      when 200..299
        response.body.to_s.strip.empty? ? {} : JSON.parse(response.body)
      when 404 then raise NotFound, "The static host has no such site or deploy"
      when 429, 500..599 then raise Transient, "The static host is busy (HTTP #{code})"
      else raise DeployFailed, "The static host refused the request (HTTP #{code})"
      end
    rescue JSON::ParserError
      raise Transient, "The static host sent an unreadable response"
    end
  end
end
