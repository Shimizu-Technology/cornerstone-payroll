# frozen_string_literal: true

require "uri"

# Rails.error subscriber that sends scrubbed operational error alerts via the
# existing Resend / StagingMailTransport path.
#
# Safety guarantees:
# - No-op when ERROR_ALERT_RECIPIENTS is unset or blank.
# - Contains ONLY exception class, scrubbed message, controller#action or job
#   class, request id, release SHA, environment, process role, and timestamp.
# - Never includes params, headers, bodies, user names, or record contents.
# - Throttled per (exception class + location) fingerprint and by daily cap.
# - Respects staging/local outbound containment via StagingMailTransport.
# - Never raises into the caller request or job.
class ErrorAlertSubscriber
  REENTRANCY_KEY = :cornerstone_error_alert_subscriber_active
  SAFE_REQUEST_ID_PATTERN = /\A[A-Za-z0-9._\-]{1,128}\z/
  SAFE_LOCATION_PATTERN = /\A[A-Za-z0-9_:#.?!\-\/]{1,160}\z/
  IGNORED_SOURCES = %w[deprecation.active_support].freeze
  # Uncaught errors in `rails runner` already show in the terminal of whoever ran
  # it (every production runner is an interactive session), so they only email
  # when ERROR_ALERT_INCLUDE_RUNNER=true. Explicit reports made inside a runner,
  # such as the recovery drill, carry their own source and still send.
  RUNNER_SOURCE = "application.runner.railties"
  # Process exits and signals (Interrupt is a SignalException) are never faults.
  IGNORED_EXCEPTIONS = [ SystemExit, SignalException ].freeze
  # Marks an exception once it has been considered, so the same failure reported
  # twice (our Solid Queue failed_with hook, then the app executor that wraps the
  # job) sends at most one email.
  ALERTED_IVAR = :@__cornerstone_error_alerted
  APP_FRAME_PATTERN = %r{(app/[\w/]+\.rb):\d+:in [`'](?:[^'`]*[#.])?([\w?!]+)'}

  def initialize(
    env: ENV,
    throttle: nil,
    transport: StagingMailTransport,
    now: -> { Time.current }
  )
    @env = env
    @throttle = throttle || ErrorAlertThrottle.new(env: env, now: now)
    @transport = transport
    @now = now
  end

  def report(error, handled:, severity:, context:, source: nil)
    return nil if Thread.current[REENTRANCY_KEY]

    # Only the call that sets the flag clears it, so a nested report that
    # returns early can't reopen dispatch for the outer delivery.
    Thread.current[REENTRANCY_KEY] = true
    begin
      return nil if error.nil?
      return nil if severity.to_sym == :info
      return nil if IGNORED_SOURCES.include?(source.to_s)
      return nil if IGNORED_EXCEPTIONS.any? { |klass| error.is_a?(klass) }
      return nil if source.to_s == RUNNER_SOURCE && @env["ERROR_ALERT_INCLUDE_RUNNER"] != "true"

      recipients = parse_recipients
      return nil if recipients.empty?

      sender = from_email
      return nil if sender.empty? || !transport_available?
      return nil unless mark_alerted(error)

      exception_class = sanitize_token(error.class.name.to_s, fallback: "StandardError")
      location = extract_location(context, source, error)
      fingerprint = "#{exception_class}|#{location}"
      return nil unless @throttle.allow?(fingerprint)

      environment = extract_environment
      release_sha = extract_release_sha
      request_id = extract_request_id(context)
      scrubbed_message = scrub_message(error)
      occurred_at = @now.call.utc.iso8601

      payload = {
        from: sender,
        to: recipients,
        subject: build_subject(environment: environment, exception_class: exception_class, location: location),
        text: build_body(
          exception_class: exception_class,
          scrubbed_message: scrubbed_message,
          location: location,
          request_id: request_id,
          release_sha: release_sha,
          environment: environment,
          handled: handled,
          severity: severity,
          occurred_at: occurred_at
        )
      }

      @transport.deliver(payload)
    rescue StandardError => e
      Rails.logger.error("[ErrorAlert] Failed to dispatch alert: #{e.class}")
      nil
    ensure
      Thread.current[REENTRANCY_KEY] = nil
    end
  end

  private

  # Scrubbing must never suppress an alert: on any scrubber error the email
  # still goes out, without the message.
  def scrub_message(error)
    ErrorAlertScrubber.scrub(error.message, db_error: SensitiveTextPatterns.db_error_in_chain?(error))
  rescue StandardError => e
    Rails.logger.error("[ErrorAlert] Scrubber failed: #{e.class}")
    ErrorAlertScrubber::SCRUBBER_ERROR_MESSAGE
  end

  def parse_recipients
    @env["ERROR_ALERT_RECIPIENTS"].to_s
      .split(",")
      .map { |address| address.strip.downcase }
      .reject(&:empty?)
      .select { |address| address.match?(URI::MailTo::EMAIL_REGEXP) }
      .uniq
  end

  def from_email
    (@env["ERROR_ALERT_FROM_EMAIL"].presence ||
      @env["RESEND_FROM_EMAIL"].presence ||
      @env["MAILER_FROM_EMAIL"].presence).to_s.strip
  end

  def transport_available?
    return true unless @transport.respond_to?(:available?)

    if @transport == StagingMailTransport
      StagingOutboundPolicy.staging?(@env) || LocalDeployment.local?(@env) || @env["RESEND_API_KEY"].present?
    else
      @transport.available?
    end
  end

  def mark_alerted(error)
    return false if error.instance_variable_get(ALERTED_IVAR)

    error.instance_variable_set(ALERTED_IVAR, true)
    true
  rescue FrozenError
    true
  end

  def extract_location(context, source, error = nil)
    ctx = context.is_a?(Hash) ? context : {}

    controller = ctx[:controller] || ctx["controller"]
    if controller.respond_to?(:action_name)
      candidate = "#{controller.class.name}##{controller.action_name}"
      return sanitize_location(candidate)
    end

    controller_action = ctx[:controller_action] || ctx["controller_action"]
    return sanitize_location(controller_action.to_s) if controller_action.present?

    job = ctx[:job] || ctx["job"]
    return sanitize_location(job.class.name.to_s) if job && !job.is_a?(String)

    job_class = ctx[:job_class] || ctx["job_class"]
    return sanitize_location(job_class.to_s) if job_class.present?

    frame = app_frame(error)
    return frame if frame

    return sanitize_location(source.to_s) if source.present?

    "unknown"
  end

  # First application frame as "app/jobs/x.rb:method" (no line number), so handled
  # errors reported without a controller or job still get distinct throttle keys.
  def app_frame(error)
    line = Array(error&.backtrace).find { |entry| entry.include?("/app/") }
    match = line&.match(APP_FRAME_PATTERN)
    return nil unless match

    location = sanitize_location("#{match[1]}:#{match[2]}")
    location == "unknown" ? nil : location
  rescue StandardError
    nil
  end

  def extract_request_id(context)
    ctx = context.is_a?(Hash) ? context : {}
    controller = ctx[:controller] || ctx["controller"]

    raw = (controller.request.request_id if controller.respond_to?(:request) && controller.request.respond_to?(:request_id)) ||
          ctx[:request_id] || ctx["request_id"] ||
          (Current.request_id if defined?(Current) && Current.respond_to?(:request_id))

    candidate = raw.to_s.strip
    candidate.match?(SAFE_REQUEST_ID_PATTERN) ? candidate : "none"
  rescue StandardError
    "none"
  end

  def extract_release_sha
    raw = (@env["RENDER_GIT_COMMIT"].presence || @env["GIT_COMMIT"].presence || "unknown").to_s.strip
    sanitize_token(raw[0, 40], fallback: "unknown")
  end

  def extract_environment
    raw = (@env["DEPLOYMENT_ENV"].presence || Rails.env.to_s).to_s.strip
    sanitize_token(raw, fallback: "unknown")
  end

  def sanitize_location(value)
    cleaned = value.to_s.strip
    cleaned.match?(SAFE_LOCATION_PATTERN) ? cleaned : "unknown"
  end

  def sanitize_token(value, fallback:)
    cleaned = value.to_s.gsub(/[^A-Za-z0-9_.:\/\-]/, "")
    cleaned.empty? ? fallback : cleaned
  end

  def build_subject(environment:, exception_class:, location:)
    raw = "[Cornerstone Payroll][#{environment}] #{exception_class} in #{location}"
    ErrorAlertScrubber.truncate(raw.gsub(/[\r\n]+/, " "), 160)
  end

  def build_body(
    exception_class:,
    scrubbed_message:,
    location:,
    request_id:,
    release_sha:,
    environment:,
    handled:,
    severity:,
    occurred_at:
  )
    <<~TEXT
      Cornerstone Payroll Error Alert

      Exception: #{exception_class}
      Message: #{scrubbed_message.presence || '(no message)'}
      Location: #{location}
      Request ID: #{request_id}
      Release: #{release_sha}
      Environment: #{environment}
      Process Role: #{ProcessRole.current}
      Severity: #{severity} (#{handled ? 'handled' : 'unhandled'})
      Occurred At: #{occurred_at}
    TEXT
  end
end
