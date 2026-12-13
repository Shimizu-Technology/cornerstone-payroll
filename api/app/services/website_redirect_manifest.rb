# frozen_string_literal: true

require "cgi"

# Redirect rules a published Website bundle carries (#989): platform rules
# (the legacy cornerstone-tax routes a migrated firm's site keeps answering,
# p4.06), the fixed /portal rules to the firm's branded portal host, and
# optional tenant rules. Each rule is
# { "from" => "/path", "to" => "/path" | "https://...", "status" => 301 | 302 }.
#
# Platform rules come only from code (TaxMigration::LegacyRedirectManifest),
# never from a tenant edit, so they alone may cover /portal paths such as
# /portal/returns/:legacy_id, and they alone may match a query parameter:
# { "query" => { "return_to" => ":return_to" } } renders as
# "/from return_to=:return_to /to 302", so the host passes that value on.
# Tenant rules still can't touch any reserved path or carry a query.
#
# Rules are data, rendered into the host's _redirects file and, for hosts
# without redirect support, into a static fallback page. Every path and URL is
# checked here so a rule can never smuggle whitespace, a second rule, or a
# script URL into the generated files.
module WebsiteRedirectManifest
  class Invalid < StandardError
    attr_reader :errors

    def initialize(errors)
      @errors = errors
      super(errors.join("; "))
    end
  end

  MAX_RULES = 200
  STATUSES = [ 301, 302 ].freeze
  # A site path, optionally with :placeholders and a trailing * splat.
  FROM_PATTERN = %r{\A/(?!/)(?:(?:[A-Za-z0-9\-._~]+|:[a-z_]{1,32})(?:/(?:[A-Za-z0-9\-._~]+|:[a-z_]{1,32}))*(?:/\*)?/?)?\z}
  TO_PATH_PATTERN = %r{\A/(?!/)(?:[A-Za-z0-9\-._~/%=&?#]|:[a-z_]{1,32}|:splat)*\z}
  PLACEHOLDER = /:(?:splat|[a-z_]{1,32})/
  UNSAFE_CHARS = /\s|[[:cntrl:]]|\\/
  # https://host then an optional path, query, or fragment. The host part
  # is matched before any placeholder is substituted, so :splat or :param
  # can only ever land in the path or query, never in the host or port.
  HTTPS_TARGET = %r{\Ahttps://([^/?#]+)([/?#].*)?\z}
  RESERVED_PREFIXES = %w[/portal /assets /_redirects /_headers /sitemap.xml /robots.txt].freeze
  PLATFORM_RESERVED_PREFIXES = (RESERVED_PREFIXES - %w[/portal]).freeze
  PORTAL_STATUS = 302
  MAX_QUERY_PARAMS = 3
  QUERY_KEY_PATTERN = /\A[a-z][a-z0-9_]{0,31}\z/
  QUERY_VALUE_PATTERN = /\A:[a-z_]{1,32}\z/

  module_function

  # The fixed /portal rules, or [] when no branded portal URL is configured.
  def portal_rules(portal_url)
    return [] if portal_url.blank?

    [
      { "from" => "/portal", "to" => portal_url, "status" => PORTAL_STATUS },
      { "from" => "/portal/*", "to" => "#{portal_url}/:splat", "status" => PORTAL_STATUS }
    ]
  end

  # Validates and normalizes tenant rules. Raises Invalid with every problem.
  def normalize_tenant_rules(raw_rules)
    normalize_rules(raw_rules, reserved: RESERVED_PREFIXES, query: false)
  end

  # The same checks for platform rules, which may also cover /portal paths.
  def normalize_platform_rules(raw_rules)
    normalize_rules(raw_rules, reserved: PLATFORM_RESERVED_PREFIXES, query: true)
  end

  # Platform rules first, then /portal, then tenant rules. A host applies the
  # first rule that matches, so a later rule for the same path is dropped.
  def ordered_rules(platform_rules:, portal_url:, tenant_rules:)
    (Array(platform_rules) + portal_rules(portal_url) + Array(tenant_rules)).uniq { |rule| rule_key(rule) }
  end

  # A rule's path plus the query parameters it must carry.
  def rule_key(rule)
    [ rule.fetch("from").downcase, rule["query"].to_h.sort ]
  end

  def normalize_rules(raw_rules, reserved:, query:)
    return [] if raw_rules.nil?
    raise Invalid, [ "redirects must be a list" ] unless raw_rules.is_a?(Array)
    raise Invalid, [ "redirects cannot have more than #{MAX_RULES} rules" ] if raw_rules.length > MAX_RULES

    errors = []
    seen = Set.new
    rules = raw_rules.each_with_index.filter_map do |raw, index|
      prefix = "redirects[#{index}]"
      unless raw.is_a?(Hash)
        errors << "#{prefix} must be an object"
        next
      end
      rule = raw.to_h.stringify_keys
      unknown = rule.keys - (query ? %w[from to status query] : %w[from to status])
      errors << "#{prefix} has unsupported keys: #{unknown.sort.join(', ')}" if unknown.any?
      params = rule["query"]
      errors << "#{prefix}.query must name 1 to #{MAX_QUERY_PARAMS} parameters like return_to=:return_to" if params && !valid_query?(params)

      from = rule["from"].is_a?(String) ? rule["from"].strip : nil
      to = rule["to"].is_a?(String) ? rule["to"].strip : nil
      status = rule.key?("status") ? rule["status"] : 301
      status = Integer(status, exception: false) if status.is_a?(String)

      if from.nil? || !FROM_PATTERN.match?(from) || from.length > WebsitePageSchema::MAX_URL_LENGTH || dot_segment?(from)
        errors << "#{prefix}.from must be a site path like /old-page or /returns/:id"
      elsif reserved?(from, reserved)
        errors << "#{prefix}.from cannot change #{from}"
      elsif !seen.add?([ from.downcase, valid_query?(params) ? params.to_h.sort : [] ])
        errors << "#{prefix}.from repeats another rule"
      end
      errors << "#{prefix}.to must be a site path or an https:// URL" unless valid_target?(to)
      errors << "#{prefix}.status must be 301 or 302" unless STATUSES.include?(status)

      normalized = { "from" => from, "to" => to, "status" => status }
      normalized["query"] = params.to_h.stringify_keys if params && valid_query?(params)
      normalized
    end
    raise Invalid, errors if errors.any?

    rules
  end

  # Parameter names and :placeholders only, so a query can never add
  # whitespace or a second rule to the _redirects line.
  def valid_query?(params)
    params.is_a?(Hash) && params.size.between?(1, MAX_QUERY_PARAMS) &&
      params.all? { |key, value| QUERY_KEY_PATTERN.match?(key.to_s) && value.is_a?(String) && QUERY_VALUE_PATTERN.match?(value) }
  end

  def valid_target?(to)
    return false unless to.is_a?(String) && to.length <= WebsitePageSchema::MAX_URL_LENGTH
    return false if UNSAFE_CHARS.match?(to) || WebsitePageSchema.unsafe_text?(to)
    return TO_PATH_PATTERN.match?(to) && !dot_segment?(to) if to.start_with?("/")

    match = HTTPS_TARGET.match(to)
    return false unless match

    host = match[1]
    # No port, credentials, or placeholder in the host.
    return false if host.include?(":") || host.include?("@")
    return false unless WebsiteHostRegistry::BASE_DOMAIN_PATTERN.match?(host.downcase)

    WebsitePageSchema.valid_https_navigation_url?("https://#{host}#{match[2].to_s.gsub(PLACEHOLDER, 'x')}")
  end

  # A "." or ".." path segment (also percent-encoded), which a host could
  # resolve onto a reserved path such as /portal.
  def dot_segment?(value)
    path = value.split(/[?#]/, 2).first.to_s
    path.split("/").any? { |segment| %w[. ..].include?(CGI.unescape(segment.gsub("+", "%2B"))) }
  end

  def reserved?(from, prefixes = RESERVED_PREFIXES)
    lowered = from.downcase
    prefixes.any? { |reserved| lowered == reserved || lowered.start_with?("#{reserved}/") }
  end

  # The host's _redirects file: one "from [key=:value ...] to status" line per
  # rule. A rule field with whitespace would split into extra rules, so it is
  # refused.
  def redirects_file(rules)
    lines = rules.map do |rule|
      query = rule["query"].to_h.map { |key, value| "#{key}=#{value}" }
      fields = [ rule.fetch("from"), *query, rule.fetch("to"), rule.fetch("status") ].map(&:to_s)
      raise Invalid, [ "redirect rules cannot contain whitespace" ] if fields.any? { |field| field.empty? || UNSAFE_CHARS.match?(field) }

      fields.join(" ")
    end
    lines.empty? ? "" : "#{lines.join("\n")}\n"
  end
end
