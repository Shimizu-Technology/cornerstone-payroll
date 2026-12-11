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
      uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil? ? uri : nil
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

    def deploy(site_key:, primary_host:, files:)
      site = find_site(site_key) || create_site(site_key, primary_host)
      ensure_primary_host!(site, primary_host)
      digests = files.to_h { |path, body| [ normalize_path(path), Digest::SHA1.hexdigest(body) ] }
      created = request(:post, "/sites/#{site.fetch('id')}/deploys", { files: digests })
      deploy_id = created.fetch("id")
      required = Array(created["required"]).to_set
      files.each do |path, body|
        normalized = normalize_path(path)
        next unless required.include?(digests.fetch(normalized))

        request(:put, "/deploys/#{deploy_id}/files#{escape_path(normalized)}", body, content_type: "application/octet-stream")
      end
      ready = wait_until_ready(deploy_id)
      Deploy.new(deploy_id: deploy_id, deploy_url: ready["deploy_ssl_url"].presence || ready["ssl_url"])
    end

    def restore(site_key:, deploy_id:)
      site = find_site(site_key)
      raise NotFound, "The site is no longer on the static host" unless site

      restored = request(:post, "/sites/#{site.fetch('id')}/deploys/#{escape_segment(deploy_id)}/restore", {})
      Deploy.new(deploy_id: restored.fetch("id", deploy_id), deploy_url: restored["deploy_ssl_url"].presence || restored["ssl_url"])
    end

    def unpublish(site_key:)
      site = find_site(site_key)
      return true unless site

      request(:delete, "/sites/#{site.fetch('id')}")
      true
    rescue NotFound
      true
    end

    def attach_domain(site_key:, primary_host:, hostname:)
      site = find_site(site_key) || create_site(site_key, primary_host)
      aliases = Array(site["domain_aliases"])
      unless aliases.include?(hostname)
        begin
          request(:patch, "/sites/#{site.fetch('id')}", { domain_aliases: aliases + [ hostname ] })
        rescue DeployFailed
          raise DomainConflict, "The static host wouldn't add this hostname; another site may already serve it"
        end
      end
      provision_ssl(site.fetch("id"))
      ssl_state(site.fetch("id"), hostname)
    end

    def domain_ssl_status(site_key:, hostname:)
      site = find_site(site_key)
      return :failed unless site && Array(site["domain_aliases"]).include?(hostname)

      ssl_state(site.fetch("id"), hostname)
    end

    def detach_domain(site_key:, hostname:)
      site = find_site(site_key)
      return true unless site

      aliases = Array(site["domain_aliases"])
      request(:patch, "/sites/#{site.fetch('id')}", { domain_aliases: aliases - [ hostname ] }) if aliases.include?(hostname)
      true
    rescue NotFound
      true
    end

    private

    def site_name(site_key)
      name = "#{@prefix}#{site_key}"
      raise DeployFailed, "The site name is too long for the static host" if name.length > SITE_NAME_MAX

      name
    end

    def find_site(site_key)
      name = site_name(site_key)
      Array(request(:get, "/sites?#{URI.encode_www_form(name: name, filter: 'all')}"))
        .find { |site| site.is_a?(Hash) && site["name"] == name }
    end

    def create_site(site_key, primary_host)
      path = @account_slug ? "/#{escape_segment(@account_slug)}/sites" : "/sites"
      request(:post, path, { name: site_name(site_key), custom_domain: primary_host })
    end

    def ensure_primary_host!(site, primary_host)
      return if site["custom_domain"] == primary_host

      request(:patch, "/sites/#{site.fetch('id')}", { custom_domain: primary_host })
    end

    # Netlify issues the certificate once DNS reaches it; until then the
    # request fails and the status stays pending.
    def provision_ssl(site_id)
      request(:post, "/sites/#{site_id}/ssl", {})
    rescue DeployFailed
      nil
    end

    def ssl_state(site_id, hostname)
      cert = request(:get, "/sites/#{site_id}/ssl")
      return :pending unless cert.is_a?(Hash)
      return :failed if cert["state"].to_s == "failed"
      return :active if cert["state"].to_s == "issued" && Array(cert["domains"]).include?(hostname)

      :pending
    rescue NotFound, DeployFailed
      :pending
    end

    def wait_until_ready(deploy_id)
      DEPLOY_POLL_ATTEMPTS.times do
        current = request(:get, "/deploys/#{deploy_id}")
        case current["state"].to_s
        when "ready" then return current
        when "error" then raise DeployFailed, "The static host rejected the deploy"
        end
        @sleeper.call(DEPLOY_POLL_INTERVAL)
      end
      raise Transient, "The static host is still processing the deploy"
    end

    def normalize_path(path)
      "/#{path.to_s.delete_prefix('/')}"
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
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) do |http|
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
