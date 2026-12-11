# frozen_string_literal: true

# Redirect rules a published Website bundle carries (#989): the fixed /portal
# rules to the firm's branded portal host plus optional tenant rules (legacy
# routes after a migration, populated later by p4.06). Each rule is
# { "from" => "/path", "to" => "/path" | "https://...", "status" => 301 | 302 }.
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
  FROM_PATTERN = %r{\A/(?:[A-Za-z0-9\-._~]+|:[a-z_]{1,32})?(?:/(?:[A-Za-z0-9\-._~]+|:[a-z_]{1,32}))*(?:/\*)?/?\z}
  TO_PATH_PATTERN = %r{\A/(?!/)(?:[A-Za-z0-9\-._~/%=&?#]|:[a-z_]{1,32}|:splat)*\z}
  RESERVED_PREFIXES = %w[/portal /assets /_redirects /_headers /sitemap.xml /robots.txt].freeze
  PORTAL_STATUS = 302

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
      unknown = rule.keys - %w[from to status]
      errors << "#{prefix} has unsupported keys: #{unknown.sort.join(', ')}" if unknown.any?

      from = rule["from"].is_a?(String) ? rule["from"].strip : nil
      to = rule["to"].is_a?(String) ? rule["to"].strip : nil
      status = rule.key?("status") ? rule["status"] : 301
      status = Integer(status, exception: false) if status.is_a?(String)

      if from.nil? || !FROM_PATTERN.match?(from) || from.length > WebsitePageSchema::MAX_URL_LENGTH
        errors << "#{prefix}.from must be a site path like /old-page or /returns/:id"
      elsif RESERVED_PREFIXES.any? { |reserved| from == reserved || from.start_with?("#{reserved}/") }
        errors << "#{prefix}.from cannot change #{from}"
      elsif !seen.add?(from.downcase)
        errors << "#{prefix}.from repeats another rule"
      end
      errors << "#{prefix}.to must be a site path or an https:// URL" unless valid_target?(to)
      errors << "#{prefix}.status must be 301 or 302" unless STATUSES.include?(status)

      { "from" => from, "to" => to, "status" => status }
    end
    raise Invalid, errors if errors.any?

    rules
  end

  def valid_target?(to)
    return false unless to.is_a?(String) && to.length <= WebsitePageSchema::MAX_URL_LENGTH
    return false if WebsitePageSchema.unsafe_text?(to)
    return TO_PATH_PATTERN.match?(to) if to.start_with?("/")

    WebsitePageSchema.valid_https_navigation_url?(to.gsub(/:(?:splat|[a-z_]{1,32})/, "x"))
  end

  # The host's _redirects file: one "from to status" line per rule.
  def redirects_file(rules)
    lines = rules.map { |rule| "#{rule.fetch('from')} #{rule.fetch('to')} #{rule.fetch('status')}" }
    lines.empty? ? "" : "#{lines.join("\n")}\n"
  end
end
