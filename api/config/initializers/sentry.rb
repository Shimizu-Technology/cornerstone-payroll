# frozen_string_literal: true

require "set"
require Rails.root.join("lib/local_deployment")
require Rails.root.join("lib/process_role")
require Rails.root.join("lib/sensitive_text_patterns")
require Rails.root.join("lib/staging_outbound_policy")

# Privacy-hardened Sentry error tracking configuration.
#
# Switched OFF by default: does nothing unless SENTRY_DSN is set AND the app is
# running in production or staging (never in test, development, or local
# production copies). Payroll PII (SSNs, EINs, routing/account numbers, wages,
# names, headers, cookies, bodies, query strings, SQL binds, job args) must
# never leave our servers.
module CornerstoneSentry
  REDACTED = "[REDACTED]"
  # Text patterns live in lib/sensitive_text_patterns.rb, shared with the
  # error alert emails (ErrorAlertScrubber).
  TRACE_CONTEXT_ID_PATTERNS = {
    "trace_id" => /\A[0-9a-f]{32}\z/,
    "span_id" => /\A[0-9a-f]{16}\z/,
    "parent_span_id" => /\A[0-9a-f]{16}\z/
  }.freeze
  # Tax Practice and Tax Client Portal fields (#983-#985) that the global
  # request-log filter leaves readable. Mirrors web/src/lib/sentry.ts.
  TAX_SENSITIVE_KEYS = %w[
    filename file_name client_display_name dependents income_sources other_income
    balance_due balance_due_cents filing_status irs_confirmation drt_confirmation
    notice_number checksum_sha256 disclosure_text_sha256 digest q search comments
  ].freeze
  TAX_SENSITIVE_KEY_PATTERN = /\A(?:#{TAX_SENSITIVE_KEYS.join('|')})\z/i
  # Tax Practice and Tax Client Portal request bodies carry taxpayer details
  # under ordinary keys, so every string value there is masked (as in logs).
  TAX_REQUEST_PATH_PATTERN = %r{\A/api/v1/tax_(?:practice|portal)/}
  MASK_EVERY_STRING = ->(_key, value) { value.replace("[FILTERED]") if value.is_a?(String) }
  ALLOWED_USER_KEYS = %w[id role].freeze
  URL_DATA_KEYS = %w[url path from to].freeze
  BLOCKED_BREADCRUMB_CATEGORIES = /\A(?:sql\.active_record|.*\.active_job|active_job|db\.|redis)/i

  module_function

  def enabled?(env: ENV, rails_env: Rails.env)
    return false if rails_env.test? || rails_env.development?
    return false if LocalDeployment.local?(env)
    return false if env["SENTRY_DSN"].to_s.strip.empty?

    rails_env.production? || StagingOutboundPolicy.staging?(env)
  end

  def init!(env: ENV, rails_env: Rails.env)
    return false unless enabled?(env: env, rails_env: rails_env)

    Sentry.init do |config|
      configure(config, env: env, rails_env: rails_env)
    end
    true
  end

  def configure(config, env: ENV, rails_env: Rails.env)
    config.dsn = env["SENTRY_DSN"].to_s.strip
    config.environment = env["DEPLOYMENT_ENV"].presence || rails_env.to_s
    config.enabled_environments = %w[production staging]
    config.release = env["RENDER_GIT_COMMIT"].presence

    # Set send_default_pii before data_collection: send_default_pii= replaces
    # config.data_collection via DataCollection.backfill.
    config.send_default_pii = false

    # Explicitly disable every data_collection category supported by sentry-ruby 7.3.0
    # (user IP capture is also gated on data_collection.user_info).
    config.data_collection.user_info = false
    config.data_collection.cookies.mode = :off
    config.data_collection.http_headers.request.mode = :off
    config.data_collection.http_headers.response.mode = :off
    config.data_collection.http_bodies = []
    config.data_collection.url_query_params.mode = :off
    config.data_collection.database_query_data = false
    config.data_collection.graphql.document = false
    config.data_collection.graphql.variables = false
    config.data_collection.queues = false
    config.data_collection.stack_frame_variables = false

    # Keep tracing, profiling, and Sentry structured logs off.
    config.traces_sample_rate = 0
    config.profiles_sample_rate = nil
    config.propagate_traces = false
    config.rails.active_job_propagate_traces = false
    config.rails.tracing_subscribers = Set.new
    config.rails.enable_db_query_source = false
    config.rails.structured_logging.enabled = false
    config.before_send_log = ->(_log) { nil }

    # Disable breadcrumb loggers that could capture SQL, Redis, HTTP, or job args.
    config.breadcrumbs_logger = []
    config.rails.active_support_logger_subscription_items = {}

    config.before_send = ->(event, hint) { CornerstoneSentry.before_send(event, hint) }
    config.before_breadcrumb = ->(breadcrumb, hint) { CornerstoneSentry.before_breadcrumb(breadcrumb, hint) }
  end

  def parameter_filter
    ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters + [ TAX_SENSITIVE_KEY_PATTERN ])
  end

  def redact_string(value)
    return value unless value.is_a?(String)

    SensitiveTextPatterns.redact_db_details(SensitiveTextPatterns.redact_text(value, REDACTED), REDACTED)
  end

  # A database error keeps only its first line, with echoed input values redacted.
  def redact_db_message(value)
    return value unless value.is_a?(String)

    SensitiveTextPatterns.redact_db_values(SensitiveTextPatterns.first_line(value), REDACTED)
  end

  def strip_url_query(url)
    return url unless url.is_a?(String)

    redact_string(SensitiveTextPatterns.utf8(url).split(/[?#]/, 2).first.to_s)
  end

  # Keeps the path and query keys; every query value becomes [REDACTED] and
  # the fragment (which can carry an invite #token=) is dropped.
  def redact_url_query(url)
    return url unless url.is_a?(String)

    without_fragment = SensitiveTextPatterns.utf8(url).split("#", 2).first.to_s
    path, query = without_fragment.split("?", 2)
    path = redact_string(path.to_s)
    return path if query.nil? || query.empty?

    redacted_query = query.split("&").map do |pair|
      key, separator, = pair.partition("=")
      separator.empty? ? REDACTED : "#{redact_string(key)}=#{REDACTED}"
    end
    "#{path}?#{redacted_query.join('&')}"
  end

  def scrub_hash(hash, filter: parameter_filter)
    return hash unless hash.is_a?(Hash)

    filtered = filter.filter(deep_dup_strings(hash))
    redact_nested_strings(filtered)
  end

  def scrub_value(value, filter: parameter_filter)
    case value
    when Hash
      scrub_hash(value, filter: filter)
    when Array
      value.map { |item| scrub_value(item, filter: filter) }
    when String
      redact_string(value)
    else
      value
    end
  end

  def before_send(event, hint = nil)
    return nil unless event

    filter = parameter_filter
    hint_exception = hint.is_a?(Hash) ? hint[:exception] : nil
    db_hint_exception = SensitiveTextPatterns.db_error_in_chain?(hint_exception)

    event.server_name = nil if event.respond_to?(:server_name=)

    if event.respond_to?(:transaction) && event.transaction.is_a?(String) && !event.transaction.empty?
      event.transaction = strip_url_query(event.transaction)
    end

    if event.respond_to?(:fingerprint) && event.fingerprint.is_a?(Array)
      event.fingerprint = event.fingerprint.map { |item| scrub_value(item, filter: filter) }
    end

    tags = event.tags.is_a?(Hash) ? scrub_hash(event.tags, filter: filter) : {}
    tags[:process_role] = ProcessRole.current
    event.tags = tags

    if event.user.is_a?(Hash) && !event.user.empty?
      opaque_user = event.user.select { |key, _| ALLOWED_USER_KEYS.include?(key.to_s) }
      event.user = redact_nested_strings(opaque_user)
    end

    if event.message.is_a?(String) && !event.message.empty?
      message = db_hint_exception ? redact_db_message(event.message) : event.message
      event.message = redact_string(message)
    end

    if event.respond_to?(:exception) && event.exception&.values
      event.exception.values.each do |single_exception|
        next unless single_exception.value.is_a?(String)

        value = single_exception.value
        value = redact_db_message(value) if db_hint_exception || SensitiveTextPatterns.db_error_type?(single_exception.type)
        single_exception.value = redact_string(value)
      end
    end

    if event.extra.is_a?(Hash) && !event.extra.empty?
      event.extra = scrub_hash(event.extra, filter: filter)
    end

    if event.contexts.is_a?(Hash) && !event.contexts.empty?
      event.contexts = restore_trace_ids(scrub_hash(event.contexts, filter: filter), event.contexts)
    end

    scrub_request!(event.request, filter: filter) if event.respond_to?(:request) && event.request

    if event.breadcrumbs.respond_to?(:buffer) && event.breadcrumbs.buffer.is_a?(Array)
      event.breadcrumbs.buffer.map! do |crumb|
        crumb ? before_breadcrumb(crumb) : nil
      end
    end

    event
  rescue StandardError
    nil
  end

  def before_breadcrumb(breadcrumb, _hint = nil)
    return nil unless breadcrumb
    return nil if breadcrumb.category.to_s.match?(BLOCKED_BREADCRUMB_CATEGORIES)

    if breadcrumb.message.is_a?(String) && !breadcrumb.message.empty?
      breadcrumb.message = redact_string(breadcrumb.message)
    end

    if breadcrumb.data.is_a?(Hash) && !breadcrumb.data.empty?
      sanitized = breadcrumb.data.each_with_object({}) do |(key, value), memo|
        memo[key] = URL_DATA_KEYS.include?(key.to_s) && value.is_a?(String) ? redact_url_query(value) : value
      end
      breadcrumb.data = scrub_hash(sanitized)
    end

    breadcrumb
  rescue StandardError
    nil
  end

  def scrub_request!(request, filter: parameter_filter)
    if request.data
      request.data = tax_request?(request.url) ? mask_tax_body(request.data) : scrub_value(request.data, filter: filter)
    end
    request.url = redact_url_query(request.url) if request.url.is_a?(String)
    request.query_string = nil
    request.headers = {} if request.headers
    request.cookies = {} if request.cookies
    request.env = {} if request.env
  end

  def tax_request?(url)
    return false unless url.is_a?(String)

    path = SensitiveTextPatterns.utf8(url).sub(%r{\A[a-z][a-z0-9+.-]*://[^/]*}i, "").split(/[?#]/, 2).first.to_s
    path = begin
      Rack::Utils.unescape_path(path)
    rescue ArgumentError
      path
    end
    path.match?(TAX_REQUEST_PATH_PATTERN)
  end

  # On Tax Practice and Tax Client Portal requests every string is masked,
  # whether the body arrived parsed, as a raw string, or as an array, and the
  # Tax keys hide numbers too (`balance_due_cents`, `dependents`).
  def mask_tax_body(value, filter: tax_body_filter)
    case value
    when Hash then scrub_hash(value, filter: filter)
    when Array then value.map { |item| mask_tax_body(item, filter: filter) }
    when String then "[FILTERED]"
    else value
    end
  end

  def tax_body_filter
    ActiveSupport::ParameterFilter.new(
      Rails.application.config.filter_parameters + [ TAX_SENSITIVE_KEY_PATTERN, MASK_EVERY_STRING ]
    )
  end

  # Trace and span IDs are opaque hex that the token pattern would otherwise
  # redact; keep well-formed ones so Sentry can still link events.
  def restore_trace_ids(scrubbed, original)
    return scrubbed unless scrubbed.is_a?(Hash) && original.is_a?(Hash)

    trace_key = original.key?(:trace) ? :trace : "trace"
    original_trace = original[trace_key]
    scrubbed_trace = scrubbed[trace_key]
    return scrubbed unless original_trace.is_a?(Hash) && scrubbed_trace.is_a?(Hash)

    original_trace.each do |key, value|
      pattern = TRACE_CONTEXT_ID_PATTERNS[key.to_s]
      next unless pattern && value.is_a?(String) && value.match?(pattern)

      scrubbed_trace[key] = value
    end
    scrubbed
  end

  def deep_dup_strings(value)
    case value
    when Hash
      value.each_with_object({}) { |(k, v), memo| memo[k] = deep_dup_strings(v) }
    when Array
      value.map { |item| deep_dup_strings(item) }
    when String
      value.frozen? ? value.dup : value
    else
      value
    end
  end

  def redact_nested_strings(value)
    case value
    when Hash
      value.each_with_object({}) { |(k, v), memo| memo[k] = redact_nested_strings(v) }
    when Array
      value.map { |item| redact_nested_strings(item) }
    when String
      redact_string(value)
    else
      value
    end
  end
end

CornerstoneSentry.init!
