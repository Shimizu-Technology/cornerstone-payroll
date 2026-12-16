# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "set"
require "time"

module LocalDeployment
  # The local production copy's mail decision log: LOCAL_MAIL_CAPTURE_DIR/
  # events.jsonl, one JSON line per event. Outside DEPLOYMENT_ENV=local every
  # method does nothing (and message only yields), so production, staging,
  # test and development behave exactly as before. Callers check enabled?
  # before computing anything they pass, and pass message's company and
  # upstream as lambdas, so nothing extra is evaluated outside a local copy.
  # Inside one, logging never raises into the sender: a context that can't be
  # read is left out and a line that can't be written is skipped.
  #
  # A sender opens a message at its service boundary, before any recipient
  # filtering. Everything recorded inside carries its message_id:
  # - {event: "message", upstream_recipients}: the recipients as configured,
  #   before DemoOutbound filtered any;
  # - {event: "recipient", recipient, outcome, reason}, once per recipient and
  #   outcome, with outcome captured (written to mail/), suppressed (dropped
  #   by DemoOutbound), skipped (no delivery attempted: notifications off,
  #   transport not configured) or refused (an explicit refusal raised to the
  #   caller).
  # A refused or suppressed message has no capture file; its event is the
  # evidence.
  module MailEvents
    OUTCOMES = %w[captured suppressed skipped refused].freeze
    FILE = "events.jsonl"
    MESSAGE_KEY = :local_deployment_mail_message

    module_function

    def enabled?(env = ENV)
      LocalDeployment.local?(env) && env["LOCAL_MAIL_CAPTURE_DIR"].to_s.start_with?("/")
    end

    # Runs the block inside a message. A message already open on this thread
    # is joined rather than replaced, so nested senders share one id.
    def message(channel:, company: nil, upstream: nil)
      return yield if !enabled? || Thread.current[MESSAGE_KEY]

      company = read(company)
      Thread.current[MESSAGE_KEY] = { message_id: new_id, channel: channel.to_s, company_id: company.respond_to?(:id) ? company.id : company,
                                      recorded: Set.new }
      begin
        upstream!(read(upstream)) unless upstream.nil?
        yield
      ensure
        Thread.current[MESSAGE_KEY] = nil
      end
    end

    def current = Thread.current[MESSAGE_KEY]

    def current_message_id = current&.fetch(:message_id)

    # The recipients as configured, once per message.
    def upstream!(recipients)
      return unless enabled?

      message = current || { message_id: new_id }
      return if message[:upstream_recorded]

      message[:upstream_recorded] = true
      write(event: "message", message_id: message[:message_id], channel: message[:channel], company_id: message[:company_id],
        upstream_recipients: Array(recipients).flatten.compact.map { |email| email.to_s.strip.downcase })
    end

    # One event per recipient and outcome in a message: a sender that checks
    # the same recipient twice (before sending and again at the transport)
    # logs one decision.
    def record(outcome, recipient:, reason: nil, channel: nil, company_id: nil, capture_id: nil)
      return unless enabled?
      raise ArgumentError, "unknown mail outcome #{outcome}" unless OUTCOMES.include?(outcome)

      address = recipient.to_s.strip.downcase.presence
      message = current || { message_id: new_id }
      return if message[:recorded]&.include?([ address, outcome ])

      message[:recorded]&.add([ address, outcome ])
      write(event: "recipient", message_id: message[:message_id], channel: (channel || message[:channel]).presence&.to_s,
        company_id: company_id || message[:company_id], recipient: address, outcome: outcome, reason: reason&.to_s, capture_id: capture_id)
    end

    def new_id = "msg-#{SecureRandom.hex(8)}"

    def read(value)
      value.respond_to?(:call) ? value.call : value
    rescue StandardError
      nil
    end

    def write(event)
      dir = ENV.fetch("LOCAL_MAIL_CAPTURE_DIR")
      FileUtils.mkdir_p(dir, mode: 0o700)
      line = JSON.generate(event.merge(at: Time.now.utc.iso8601(6)).compact)
      File.open(File.join(dir, FILE), File::WRONLY | File::APPEND | File::CREAT, 0o600) do |file|
        file.flock(File::LOCK_EX)
        file.write("#{line}\n")
      end
    rescue SystemCallError, IOError, KeyError => error
      Rails.logger.warn("[LocalDeployment::MailEvents] event not written: #{error.class}") if defined?(Rails)
    end
  end
end
