# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "timeout"
require "timeout"

module WebsitePublisher
  # Netlify static host (#989, design-phase-3 §1.2). One Netlify site per
  # tenant site, named <NETLIFY_SITE_NAME_PREFIX><site_host_label>, whose
  # custom domain is the platform host and whose domain aliases are the
  # tenant's verified custom domains. Deploys use Netlify's file-digest API,
  # so a deploy goes live atomically once every file is uploaded, and rollback
  # restores an earlier deploy by ID.
  #
  # Every deploy spends shared host credits, so a publish creates at most one
  # (#1332): once the host accepts it, uploads and status polls work on that
  # same deploy ID, and a deploy that doesn't finish is reported, never
  # replaced.
  #
  # ENV:
  #   NETLIFY_API_URL            https:// base of the Netlify REST API (required)
  #   NETLIFY_API_TOKEN          personal or team access token (required)
  #   NETLIFY_ACCOUNT_SLUG       team to create sites under (optional)
  #   NETLIFY_SITE_NAME_PREFIX   prefix keeping site names unique on Netlify (required;
  #                              starts with a lowercase letter or digit, up to 20)
  class Netlify
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 30
    DEPLOY_POLL_ATTEMPTS = 30
    DEPLOY_POLL_INTERVAL = 2
    DEPLOY_POLL_MAX_INTERVAL = 10
    # Wall-clock budget for status polls, slow requests included. It ends
    # inside the admin page's 3-minute refresh window.
    DEPLOY_POLL_BUDGET = 150
    DEPLOY_POLL_MIN_REQUEST = 1
    SITE_NAME_MAX = 63
    TRANSIENT_NETWORK_ERRORS = [
      Timeout::Error, Net::OpenTimeout, Net::ReadTimeout, SocketError, EOFError, IOError,
      Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH, Errno::ETIMEDOUT, OpenSSL::SSL::SSLError
    ].freeze
    PREFIX_PATTERN = /\A[a-z0-9][a-z0-9-]{0,19}\z/

    def self.configuration_failure(env: ENV)
      return "The Netlify API URL isn't configured." unless api_uri(env)
      return "The Netlify API token isn't configured." if env["NETLIFY_API_TOKEN"].to_s.strip.empty?
      # A bare tenant label can collide with someone else's site on the host.
      prefix = site_name_prefix(env)
      return "The Netlify site name prefix isn't configured." if prefix.empty?
      unless PREFIX_PATTERN.match?(prefix)
        return "The Netlify site name prefix must start with a lowercase letter or digit and use only lowercase letters, digits, " \
               "or dashes (up to 20)."
      end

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
      # Exactly as configured: an uppercase or look-alike Unicode prefix is
      # refused, not folded into something else.
      env["NETLIFY_SITE_NAME_PREFIX"].to_s.strip
    end

    def initialize(env: ENV, sleeper: ->(seconds) { sleep(seconds) }, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                   timer: ->(seconds, &call) { Timeout.timeout(seconds) { call.call } })
      failure = self.class.configuration_failure(env: env)
      raise NotConfigured, failure if failure

      @api = self.class.api_uri(env)
      @token = env["NETLIFY_API_TOKEN"].to_s.strip
      @account_slug = env["NETLIFY_ACCOUNT_SLUG"].to_s.strip.presence
      @prefix = self.class.site_name_prefix(env)
      @sleeper = sleeper
      @clock = clock
      @timer = timer
    end

    # Never show the API token in logs, errors, or consoles.
    def inspect
      "#<#{self.class.name} api=#{@api} account=#{@account_slug.inspect} prefix=#{@prefix.inspect}>"
    end

    # Creates exactly one deploy. Every step after the host accepts it works
    # on that deploy ID, and a failure from then on names it.
    def deploy(site_key:, primary_host:, files:, on_created: nil)
      site = find_site(site_key) || create_site(site_key, primary_host)
      ensure_primary_host!(site, primary_host)
      digests = files.to_h { |path, body| [ normalize_path(path), Digest::SHA1.hexdigest(body) ] }
      created = begin
        request(:post, "#{site_path(site)}/deploys", { files: digests })
      rescue RateLimited
        raise
      rescue Transient => error
        # A timeout or server error here leaves it unknown whether the host
        # created the deploy.
        raise DeployUnconfirmed.new(nil, error.message)
      end
      deploy_id = created.is_a?(Hash) ? created["id"].to_s.strip : ""
      raise DeployUnconfirmed.new(nil, "the host's answer had no deploy ID") if deploy_id.empty?

      on_created&.call(deploy_id)
      begin
        required = Array(created["required"]).to_set
        files.each do |path, body|
          normalized = normalize_path(path)
          next unless required.include?(digests.fetch(normalized))

          request(:put, "/deploys/#{escape_segment(deploy_id)}/files#{escape_path(normalized)}", body, content_type: "application/octet-stream")
        end
        ready = wait_until_ready(deploy_id)
      rescue Transient => error
        raise DeployUnconfirmed.new(deploy_id, error.message)
      rescue NotFound, DeployFailed => error
        raise DeployFailed.new("#{error.message} (deploy #{deploy_id})", deploy_id: deploy_id)
      end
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

    # Site names are global on the host, so a refusal here usually means
    # another account already holds the name. Nothing was deployed yet.
    def create_site(site_key, primary_host)
      name = site_name(site_key)
      request(:post, sites_collection, { name: name, custom_domain: primary_host })
    rescue DeployFailed => error
      raise DeployFailed, "The static host wouldn't create the site #{name}; that name may already be taken on the host (#{error.message})"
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

    # Polls the one deploy, waiting a little longer each time, until a
    # monotonic deadline. Each status read as a whole (connect, write, read)
    # must finish in the time left. A status read never starts another
    # deploy, so a brief host hiccup just costs a poll; a "ready" answer
    # counts even if it arrives as time runs out.
    def wait_until_ready(deploy_id)
      deadline = @clock.call + DEPLOY_POLL_BUDGET
      last_seen = "no status yet"
      DEPLOY_POLL_ATTEMPTS.times do |attempt|
        if attempt.positive?
          pause = [ DEPLOY_POLL_INTERVAL * attempt, DEPLOY_POLL_MAX_INTERVAL, deadline - @clock.call ].min
          @sleeper.call(pause) if pause.positive?
        end
        remaining = deadline - @clock.call
        break if remaining < DEPLOY_POLL_MIN_REQUEST

        begin
          current = request(:get, "/deploys/#{escape_segment(deploy_id)}", timeout: remaining)
          case current["state"].to_s
          when "ready" then return current
          when "error" then raise DeployFailed, "The static host rejected the deploy"
          end
          last_seen = "last state: #{current['state'].to_s.truncate(40).presence || 'unknown'}"
        rescue Transient => error
          last_seen = error.message
        end
        break if @clock.call >= deadline
      end
      raise DeployUnconfirmed.new(deploy_id, "still not ready after about #{DEPLOY_POLL_BUDGET} seconds of status checks, #{last_seen}")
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

    # timeout (seconds) caps the whole call as well as its connect, read,
    # and write timeouts. Net::HTTP never retries a call on its own.
    def request(verb, path, body = nil, content_type: "application/json", timeout: nil)
      uri = URI.parse("#{@api}#{path}")
      klass = { get: Net::HTTP::Get, post: Net::HTTP::Post, put: Net::HTTP::Put, patch: Net::HTTP::Patch, delete: Net::HTTP::Delete }.fetch(verb)
      req = klass.new(uri)
      req["Authorization"] = "Bearer #{@token}"
      req["Accept"] = "application/json"
      unless body.nil?
        req["Content-Type"] = content_type
        req.body = content_type == "application/json" ? JSON.generate(body) : body
      end
      open_timeout, read_timeout = [ OPEN_TIMEOUT, READ_TIMEOUT ].map { |limit| timeout ? [ limit, timeout ].min : limit }
      call = lambda do
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, verify_mode: OpenSSL::SSL::VERIFY_PEER, max_retries: 0,
          open_timeout: open_timeout, read_timeout: read_timeout, write_timeout: read_timeout) do |http|
          http.request(req)
        end
      end
      response = timeout ? @timer.call(timeout, &call) : call.call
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
      when 429 then raise RateLimited, "The static host is rate limiting requests (HTTP 429)"
      when 500..599 then raise Transient, "The static host is busy (HTTP #{code})"
      else raise DeployFailed, "The static host refused the request (HTTP #{code})"
      end
    rescue JSON::ParserError
      raise Transient, "The static host sent an unreadable response"
    end
  end
end
