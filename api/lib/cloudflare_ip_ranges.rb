# frozen_string_literal: true

require "date"
require "ipaddr"

# Cloudflare's published edge ranges, vendored so request handling never
# depends on a network fetch. Used only to recognise the Cloudflare hop that
# Render's proxy appends to X-Forwarded-For (see CanonicalProxyHeaders); they
# are never added to trusted_proxies.
#
# Refresh: compare with https://www.cloudflare.com/ips-v4 and
# https://www.cloudflare.com/ips-v6, update both lists and REVIEWED_ON, and run
# spec/lib/canonical_proxy_headers_spec.rb. ProductionReadiness warns once
# REVIEWED_ON is older than STALE_AFTER_DAYS.
module CloudflareIpRanges
  REVIEWED_ON = Date.new(2026, 12, 22)
  STALE_AFTER_DAYS = 180

  IPV4 = %w[
    173.245.48.0/20
    103.21.244.0/22
    103.22.200.0/22
    103.31.4.0/22
    141.101.64.0/18
    108.162.192.0/18
    190.93.240.0/20
    188.114.96.0/20
    197.234.240.0/22
    198.41.128.0/17
    162.158.0.0/15
    104.16.0.0/13
    104.24.0.0/14
    172.64.0.0/13
    131.0.72.0/22
  ].freeze

  IPV6 = %w[
    2400:cb00::/32
    2606:4700::/32
    2803:f800::/32
    2405:b500::/32
    2405:8100::/32
    2a06:98c0::/29
    2c0f:f248::/32
  ].freeze

  NETWORKS = (IPV4 + IPV6).map { |cidr| IPAddr.new(cidr) }.freeze

  def self.stale?(today = Date.today)
    (today - REVIEWED_ON).to_i > STALE_AFTER_DAYS
  end

  def self.include?(address)
    address.is_a?(IPAddr) && NETWORKS.any? { |network| network.family == address.family && network.include?(address) }
  end
end
