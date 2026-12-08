# frozen_string_literal: true

require "set"
require Rails.root.join("lib/local_deployment")
require Rails.root.join("lib/process_role")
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
  SSN_PATTERN = /(?<!\d)\d{3}[-\s]?\d{2}[-\s]?\d{4}(?!\d)/
  EIN_PATTERN = /(?<!\d)\d{2}[-\s]?\d{7}(?!\d)/
  LONG_DIGIT_PATTERN = /(?<!\d)\d{8,}(?!\d)/
  EMAIL_PATTERN = /(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/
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
    ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
  end

  def redact_string(value)
    return value unless value.is_a?(String)

    redacted = value
    redacted = redacted.gsub(SSN_SHAPED_PARAM_VALUE_PATTERN, REDACTED) if defined?(SSN_SHAPED_PARAM_VALUE_PATTERN)
    redacted
      .gsub(SSN_PATTERN, REDACTED)
      .gsub(EIN_PATTERN, REDACTED)
      .gsub(LONG_DIGIT_PATTERN, REDACTED)
      .gsub(EMAIL_PATTERN, REDACTED)
  end

  def first_line_only(value)
    return value unless value.is_a?(String)

    value.split(/\r?\n/, 2).first.to_s
  end

  def db_statement_exception_type?(type_name)
    name = type_name.to_s
    return false if name.empty?
    return true if name.start_with?("PG::")

    klass = name.safe_constantize
    return false unless klass.is_a?(Class)

    (defined?(ActiveRecord::StatementInvalid) && klass <= ActiveRecord::StatementInvalid) ||
      (defined?(PG::Error) && klass <= PG::Error)
  end

  def db_statement_exception_in_chain?(exception)
    seen = Set.new
    current = exception
    while current && !seen.include?(current.object_id)
      seen << current.object_id
      return true if defined?(ActiveRecord::StatementInvalid) && current.is_a?(ActiveRecord::StatementInvalid)
      return true if defined?(PG::Error) && current.is_a?(PG::Error)

      current = current.respond_to?(:cause) ? current.cause : nil
    end
    false
  end

  def strip_url_query(url)
    return url unless url.is_a?(String)

    redact_string(url.split(/[?#]/, 2).first.to_s)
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
    db_hint_exception = db_statement_exception_in_chain?(hint_exception)

    event.server_name = nil if event.respond_to?(:server_name=)

    if event.respond_to?(:transaction) && event.transaction.is_a?(String) && !event.transaction.empty?
      event.transaction = strip_url_query(event.transaction)
    end

    if event.respond_to?(:fingerprint) && event.fingerprint.is_a?(Array)
      event.fingerprint = event.fingerprint.map { |item| scrub_value(item, filter: filter) }
    end

    tags = event.tags.is_a?(Hash) ? event.tags.dup : {}
    tags[:process_role] = ProcessRole.current
    event.tags = redact_nested_strings(tags)

    if event.user.is_a?(Hash) && !event.user.empty?
      opaque_user = event.user.select { |key, _| ALLOWED_USER_KEYS.include?(key.to_s) }
      event.user = redact_nested_strings(opaque_user)
    end

    if event.message.is_a?(String) && !event.message.empty?
      message = db_hint_exception ? first_line_only(event.message) : event.message
      event.message = redact_string(message)
    end

    if event.respond_to?(:exception) && event.exception&.values
      event.exception.values.each do |single_exception|
        next unless single_exception.value.is_a?(String)

        value = single_exception.value
        if db_hint_exception || db_statement_exception_type?(single_exception.type)
          value = first_line_only(value)
        end
        single_exception.value = redact_string(value)
      end
    end

    if event.extra.is_a?(Hash) && !event.extra.empty?
      event.extra = scrub_hash(event.extra, filter: filter)
    end

    if event.contexts.is_a?(Hash) && !event.contexts.empty?
      event.contexts = scrub_hash(event.contexts, filter: filter)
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
        memo[key] = URL_DATA_KEYS.include?(key.to_s) && value.is_a?(String) ? strip_url_query(value) : value
      end
      breadcrumb.data = scrub_hash(sanitized)
    end

    breadcrumb
  rescue StandardError
    nil
  end

  def scrub_request!(request, filter: parameter_filter)
    request.url = strip_url_query(request.url) if request.url.is_a?(String)
    request.query_string = nil
    request.data = scrub_value(request.data, filter: filter) if request.data
    request.headers = {} if request.headers
    request.cookies = {} if request.cookies
    request.env = {} if request.env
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
