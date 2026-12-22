# frozen_string_literal: true

require "ipaddr"

# Runs first in the stack so request logging, Rack::Attack, RemoteIp and audit
# logs all see one client address.
#
# 1. Forwarded and Client-Ip are client-controlled. They are removed.
# 2. Hosted traffic reaches Puma as Cloudflare edge -> Render proxy (private
#    REMOTE_ADDR) -> app. Render's proxy appends its TCP peer, a Cloudflare
#    edge, to X-Forwarded-For, so every resolver used to stop at that edge.
#    Cloudflare itself appends the address that connected to it, and sets
#    CF-Connecting-IP to the same address. When the request provably has that
#    shape and both Cloudflare-written values agree, X-Forwarded-For is
#    replaced with that one address. Anything else is left unchanged.
#
# Only the entry directly left of the single Cloudflare hop is used. Entries
# further left are whatever the client sent, and CF-Connecting-IP on its own
# can be chosen by a sender that reaches Render by another path.
# True-Client-IP is never read: Cloudflare only writes it on Enterprise zones.
class CanonicalProxyHeaders
  ORIGINAL_FORWARDED_FOR = "payroll.original_x_forwarded_for"
  # Private hops Render may add after the Cloudflare edge. Only this many,
  # plus the edge and the client, are read from the right; anything further
  # left is client-supplied and never parsed, however long it is.
  MAX_PRIVATE_HOPS = 3
  TAIL_HOPS = MAX_PRIVATE_HOPS + 2
  IP_LITERAL = /\A[0-9a-f:.]{2,45}\z/i

  def initialize(app)
    @app = app
    @warned = {}
  end

  def call(env)
    env.delete("HTTP_FORWARDED")
    env.delete("HTTP_CLIENT_IP")
    resolve_cloudflare_client(env)
    @app.call(env)
  end

  private

  def resolve_cloudflare_client(env)
    forwarded = env["HTTP_X_FORWARDED_FOR"].to_s
    return if forwarded.empty?

    remote = parse(env["REMOTE_ADDR"])
    return unless remote && trusted_proxy?(remote)

    hops = tail_hops(forwarded)
    MAX_PRIVATE_HOPS.times do
      break unless hops.any? && (hop = parse(hops.last)) && trusted_proxy?(hop)

      hops.pop
    end
    return unless CloudflareIpRanges.include?(parse(hops.pop))

    client = parse(hops.pop)
    # A private address here would let RemoteIp skip it and read further left.
    return unless client && !trusted_proxy?(client)

    connecting = parse(env["HTTP_CF_CONNECTING_IP"])
    return warn_once(:cf_connecting_ip_missing) unless connecting
    return warn_once(:cf_connecting_ip_mismatch) unless connecting == client

    env[ORIGINAL_FORWARDED_FOR] = forwarded
    env["HTTP_X_FORWARDED_FOR"] = client.to_s
  end

  # The last TAIL_HOPS entries, found from the right, so an oversized
  # client-supplied prefix costs nothing and cannot opt out of resolution.
  def tail_hops(forwarded)
    hops = []
    stop = forwarded.length
    TAIL_HOPS.times do
      comma = stop.zero? ? nil : forwarded.rindex(",", stop - 1)
      hops.unshift(forwarded[(comma ? comma + 1 : 0)...stop])
      break unless comma

      stop = comma
    end
    hops
  end

  def parse(value)
    value = value.to_s
    return if value.length > 64

    value = value.strip
    return unless IP_LITERAL.match?(value)

    IPAddr.new(value).native
  rescue IPAddr::Error
    nil
  end

  def trusted_proxy?(address)
    proxies = Rails.application.config.action_dispatch.trusted_proxies.presence ||
              ActionDispatch::RemoteIp::TRUSTED_PROXIES
    proxies.any? { |proxy| proxy === address.to_s }
  end

  # Header names only, never addresses: tells the deploy check why a
  # Cloudflare-shaped request kept the edge address.
  def warn_once(reason)
    return if @warned[reason]

    @warned[reason] = true
    Rails.logger&.warn("[CanonicalProxyHeaders] Cloudflare hop seen; kept edge address (#{reason})")
    nil
  end
end
