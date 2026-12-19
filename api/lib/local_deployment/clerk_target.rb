# frozen_string_literal: true

require "base64"
require "digest"
require "json"
require "net/http"
require "openssl"
require "uri"

module LocalDeployment
  # The Ruby twin of ops/local-prod/clerk_guard.py. In DEPLOYMENT_ENV=local the
  # HTTP guard (StagingOutboundPolicy.http_request!) asks it before every
  # non-GET request to a Clerk host, whoever builds the request
  # (PayrollInvitation, RevokeEmployeeAppClerkJob, ClerkInvitationService or
  # any later writer). It refuses unless:
  #
  # - ops/local-prod/clerk-instance.pin in this checkout names the
  #   operator-approved instance (never a setting), and
  #   CLERK_MFA_ATTESTED_INSTANCE_ID, when set, is that instance;
  # - CLERK_SECRET_KEY is sk_test_, CLERK_PUBLISHABLE_KEY names one
  #   *.clerk.accounts.dev frontend API host and CLERK_ISSUER is that host;
  # - GET /v1/instance with the secret key is the pinned, development instance;
  # - the frontend host's public JWKS and GET /v1/jwks hold identical keys;
  # - the request's bearer token is the secret key it verified (by SHA-256).
  #
  # A verification is kept for the process while the settings and pin stay
  # the same. Errors name settings only, never keys.
  module ClerkTarget
    class Refused < StandardError; end

    Verified = Data.define(:instance_id, :frontend_host, :secret_sha256, :fingerprint)

    PIN_PATH = "ops/local-prod/clerk-instance.pin"
    API = "https://api.clerk.com/v1"
    INSTANCE_ID = /\Ains_[A-Za-z0-9]+\z/
    FRONTEND_HOST = /\A[a-z0-9-]+(?:\.[a-z0-9-]+)*\.clerk\.accounts\.dev\z/
    JWK_FIELDS = %w[kty alg n e crv x y].freeze
    MUTEX = Mutex.new

    module_function

    def pin_path
      File.expand_path("../../../#{PIN_PATH}", __dir__)
    end

    def clerk_host?(host, env: ENV)
      host = host.to_s.downcase.delete_suffix(".")
      host == LocalDeployment::CLERK_API_HOST || host == issuer_host(env)
    end

    # The HTTP guard's check for one outgoing request in local mode.
    def authorize_request!(host, request, env: ENV)
      return true unless LocalDeployment.local?(env) && clerk_host?(host, env: env)
      return true if request.method == "GET"

      verified = verify!(env: env)
      token = request["Authorization"].to_s[/\ABearer (\S+)\z/, 1]
      raise Refused, "Clerk #{request.method} refused: no bearer token" unless token
      unless secure_compare(Digest::SHA256.hexdigest(token), verified.secret_sha256)
        raise Refused, "Clerk #{request.method} refused: the bearer token is not the verified CLERK_SECRET_KEY"
      end
      true
    end

    def verify!(env: ENV)
      fingerprint = fingerprint(env)
      MUTEX.synchronize do
        return @verified if @verified&.fingerprint == fingerprint

        @verified = nil
        @verified = verify_now!(env, fingerprint)
      end
    end

    def reset!
      MUTEX.synchronize { @verified = nil }
    end

    def pinned_instance_id
      path = pin_path
      raise Refused, "#{PIN_PATH} is missing: the operator-approved Clerk instance id is required" if !File.file?(path) || File.symlink?(path)

      values = File.readlines(path, chomp: true).map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
        .to_h { |line| line.split("=", 2).map(&:strip) }
      id = values["instance_id"].to_s
      raise Refused, "#{PIN_PATH} names no approved instance (instance_id=ins_...)" unless id.match?(INSTANCE_ID)

      id
    end

    def publishable_host(key)
      raise Refused, "CLERK_PUBLISHABLE_KEY is not a development (pk_test_) key" unless key.to_s.start_with?("pk_test_")

      encoded = key.delete_prefix("pk_test_")
      decoded = Base64.strict_decode64(encoded + ("=" * (-encoded.length % 4)))
      host = decoded.delete_suffix("$")
      raise Refused, "CLERK_PUBLISHABLE_KEY does not name a Clerk development frontend API host" unless decoded.end_with?("$") && host.match?(FRONTEND_HOST)

      host
    rescue ArgumentError
      raise Refused, "CLERK_PUBLISHABLE_KEY does not decode to a frontend API host"
    end

    def verify_now!(env, fingerprint)
      pinned = pinned_instance_id
      attested = env["CLERK_MFA_ATTESTED_INSTANCE_ID"].to_s.strip
      raise Refused, "CLERK_MFA_ATTESTED_INSTANCE_ID differs from #{PIN_PATH}" if attested != "" && attested != pinned

      secret = env["CLERK_SECRET_KEY"].to_s
      raise Refused, "CLERK_SECRET_KEY is not a development (sk_test_) key" unless secret.start_with?("sk_test_")

      host = publishable_host(env["CLERK_PUBLISHABLE_KEY"])
      raise Refused, "CLERK_ISSUER is not CLERK_PUBLISHABLE_KEY's frontend API host" unless env["CLERK_ISSUER"].to_s.delete_suffix("/") == "https://#{host}"

      instance = get_json("#{API}/instance", secret)
      raise Refused, "the Clerk instance is not a development instance" unless instance["environment_type"] == "development"
      raise Refused, "CLERK_SECRET_KEY belongs to another Clerk instance than #{PIN_PATH} names" unless instance["id"] == pinned

      backend = jwks_material(get_json("#{API}/jwks", secret))
      frontend = jwks_material(get_json("https://#{host}/.well-known/jwks.json", nil))
      raise Refused, "the frontend API host's JWKS differs from the verified instance's JWKS" unless backend == frontend

      Verified.new(instance_id: pinned, frontend_host: host, secret_sha256: Digest::SHA256.hexdigest(secret), fingerprint: fingerprint)
    end

    def get_json(url, secret)
      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = http.read_timeout = 10
      request = Net::HTTP::Get.new(uri)
      request["Authorization"] = "Bearer #{secret}" if secret
      request["User-Agent"] = "cornerstone-local-prod/1"
      response = http.request(request)
      raise Refused, "Clerk verification read #{uri.path} answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      JSON.parse(response.body)
    rescue JSON::ParserError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => e
      raise Refused, "Clerk verification read #{uri&.path} failed (#{e.class})"
    end

    def jwks_material(document)
      keys = document.is_a?(Hash) ? document["keys"] : nil
      raise Refused, "a JWKS document has no keys" unless keys.is_a?(Array) && keys.any?

      material = keys.to_h { |key| [ key["kid"], key.values_at(*JWK_FIELDS) ] }
      raise Refused, "a JWKS document has a key without a unique kid" if material.size != keys.size || material.key?(nil)

      material
    end

    def issuer_host(env)
      issuer = env["CLERK_ISSUER"].to_s
      URI.parse(issuer).host.to_s.downcase if issuer.match?(LocalDeployment::CLERK_DEVELOPMENT_ISSUER)
    rescue URI::InvalidURIError
      nil
    end

    def fingerprint(env)
      pin = File.file?(pin_path) ? File.binread(pin_path) : ""
      Digest::SHA256.hexdigest([ pin, *env.values_at("CLERK_SECRET_KEY", "CLERK_PUBLISHABLE_KEY", "CLERK_ISSUER",
        "CLERK_MFA_ATTESTED_INSTANCE_ID") ].map(&:to_s).join("\0"))
    end

    def secure_compare(left, right)
      left.bytesize == right.bytesize && OpenSSL.fixed_length_secure_compare(left, right)
    end
  end
end
