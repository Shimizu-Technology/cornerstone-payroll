# frozen_string_literal: true

require "ipaddr"

# Trusted office addresses for the public Tax intake form. A front-desk tablet
# doing walk-in intake sends every submission from the office's one public IP,
# so those addresses get a higher hourly limit (Rack::Attack
# "tax_intake/submissions_office_ip"). Everyone else keeps the normal limit.
#
# TAX_INTAKE_OFFICE_IPS is a comma-separated list of public IPs or CIDR ranges
# (for example "203.0.113.10, 198.51.100.0/29"). Ranges wider than /24 (IPv4)
# or /48 (IPv6) are ignored, so a typo like 0.0.0.0/0 can't lift the limit for
# everyone. Invalid entries are ignored too; production:readiness warns about
# them. Any error while checking means "not an office", so the normal limit
# applies.
module TaxIntakeOfficeNetwork
  ENV_KEY = "TAX_INTAKE_OFFICE_IPS"
  MIN_IPV4_PREFIX = 24
  MIN_IPV6_PREFIX = 48

  Parsed = Data.define(:networks, :rejected)

  @cache = {}
  @cache_mutex = Mutex.new

  module_function

  def office?(ip, env: ENV)
    return false if ip.blank?

    networks = parse(env[ENV_KEY]).networks
    return false if networks.empty?

    address = IPAddr.new(ip.to_s)
    networks.any? { |network| network.family == address.family && network.include?(address) }
  rescue StandardError
    false
  end

  # Entries that are set but ignored (invalid or too wide). Counts only, so
  # nothing about the configured addresses is printed.
  def rejected_count(env: ENV)
    parse(env[ENV_KEY]).rejected
  end

  def configured_count(env: ENV)
    parse(env[ENV_KEY]).networks.length
  end

  def parse(raw)
    key = raw.to_s
    cached = @cache[key]
    return cached if cached

    parsed = build(key)
    @cache_mutex.synchronize do
      @cache.clear if @cache.size > 8
      @cache[key] = parsed
    end
  end

  def build(raw)
    networks = []
    rejected = 0
    raw.split(",").map(&:strip).reject(&:empty?).each do |entry|
      network = IPAddr.new(entry)
      if network.prefix < (network.ipv4? ? MIN_IPV4_PREFIX : MIN_IPV6_PREFIX)
        rejected += 1
      else
        networks << network
      end
    rescue IPAddr::Error
      rejected += 1
    end
    Parsed.new(networks: networks.freeze, rejected: rejected)
  end
end
