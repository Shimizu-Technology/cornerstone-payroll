# frozen_string_literal: true

require "net/http"

module TaxWorkHours
  # GET /api/v1/payroll/work_hours, signed per the Work Hours v1 contract.
  # Tax returns one range (at most 62 days after start) per request and does
  # not paginate, so callers ask for one calendar month at a time.
  class Client
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 30
    WRITE_TIMEOUT = 5
    # All attempts and waits between them, so a slow Tax can't hold a request
    # or job for attempts x read timeout.
    TOTAL_DEADLINE = 100
    MAX_RESPONSE_BYTES = 5.megabytes
    ATTEMPTS = 3
    RETRY_STATUSES = [ 429, 500, 502, 504 ].freeze
    NETWORK_ERRORS = [ Timeout::Error, Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH, Errno::ENETUNREACH,
                       SocketError, EOFError, OpenSSL::SSL::SSLError, Net::OpenTimeout, Net::ReadTimeout ].freeze
    APPROVAL_STATES = WorkHourRow::APPROVAL_STATES

    def initialize(configuration: Configuration.current, sleeper: ->(seconds) { sleep(seconds) }, clock: -> { Time.now },
                   monotonic: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @configuration = configuration
      @sleeper = sleeper
      @clock = clock
      @monotonic = monotonic
    end

    def fetch(start_date:, end_date:)
      get_signed(path: Signer::PATH, query: { start: start_date.iso8601, end: end_date.iso8601 })
    end

    private

    # What a failure says it was about; the work choices feed overrides this.
    def error_subject
      :hours
    end

    def error(code, detail = nil)
      Error.new(code, detail, subject: error_subject)
    end

    # One signed GET with the shared retry and error handling. Subclasses for
    # other Tax feeds pass their own path and query.
    def get_signed(path:, query:)
      raise error("not_connected", @configuration.url_problem) unless @configuration.connected?

      deadline = @monotonic.call + self.class::TOTAL_DEADLINE
      (1..ATTEMPTS).each do |attempt|
        response, body = begin
          perform(path, query, deadline)
        rescue *NETWORK_ERRORS => e
          raise error("network", e.class.name.demodulize) if attempt == ATTEMPTS

          wait_before_retry!(attempt, deadline, e.class.name.demodulize)
          next
        end
        status = response.code.to_i
        if RETRY_STATUSES.include?(status) && attempt < ATTEMPTS
          wait_before_retry!(attempt, deadline, "HTTP #{status}")
          next
        end
        return handle(status, body)
      end
    end

    def wait_before_retry!(attempt, deadline, reason)
      pause = backoff(attempt)
      raise error("network", "#{reason}, out of time") if @monotonic.call + pause >= deadline

      @sleeper.call(pause)
    end

    # Returns [response, body]. The body is read in pieces and refused past
    # MAX_RESPONSE_BYTES, so a runaway answer can't fill memory.
    def perform(feed_path, query, deadline)
      remaining = deadline - @monotonic.call
      raise error("network", "out of time") if remaining <= 0

      base = @configuration.uri
      path = "#{base.path.to_s.chomp('/')}#{feed_path}"
      request_uri, headers = Signer.signed(secret: @configuration.secret, path: path, query: query, now: @clock.call)
      http = Net::HTTP.new(base.host, base.port)
      http.use_ssl = base.scheme == "https"
      http.open_timeout = [ OPEN_TIMEOUT, remaining ].min
      http.read_timeout = [ self.class::READ_TIMEOUT, remaining ].min
      http.write_timeout = [ WRITE_TIMEOUT, remaining ].min
      # Net::HTTP quietly repeats an idempotent GET once; the attempts here are the only retries.
      http.max_retries = 0
      request = Net::HTTP::Get.new(request_uri, headers.merge("Accept" => "application/json"))
      body = String.new
      response = http.request(request) do |streamed|
        declared = streamed["Content-Length"].presence&.to_i
        raise error("bad_response", "answer too large") if declared && declared > MAX_RESPONSE_BYTES

        streamed.read_body do |chunk|
          remaining_for_body = deadline - @monotonic.call
          raise error("network", "out of time") if remaining_for_body <= 0

          body << chunk
          raise error("bad_response", "answer too large") if body.bytesize > MAX_RESPONSE_BYTES

          http.read_timeout = [ self.class::READ_TIMEOUT, remaining_for_body ].min
        end
      end
      [ response, body.force_encoding(Encoding::UTF_8) ]
    end

    def backoff(attempt)
      0.5 * (2**(attempt - 1))
    end

    def handle(status, body)
      case status
      when 200 then parse(body)
      when 401 then raise error("unauthorized")
      when 503 then raise error("tax_not_configured")
      when 400, 422 then raise error("invalid_request", "HTTP #{status}")
      when 500..599 then raise error("server_error", "HTTP #{status}")
      else raise error("bad_response", "HTTP #{status}")
      end
    end

    def parse(body)
      payload = JSON.parse(body.to_s)
      raise error("bad_response", "not a JSON object") unless payload.is_a?(Hash)
      raise error("bad_response", "schema #{payload['schema_version'].inspect}") unless payload["schema_version"].to_s.start_with?("1.")
      raise error("bad_response", "rows missing") unless payload["rows"].is_a?(Array)

      payload["rows"].each_with_index { |row, index| validate_row!(row, index) }
      payload
    rescue JSON::ParserError
      raise error("bad_response", "not JSON")
    end

    def validate_row!(row, index)
      valid = row.is_a?(Hash) && row["tax_user_id"].is_a?(Integer) && iso_date?(row["work_date"]) &&
        row["hours"].is_a?(Numeric) && row["hours"] >= 0 && APPROVAL_STATES.include?(row["approval_state"]) &&
        (row["client_id"].nil? || row["client_id"].is_a?(Integer)) && row["client_name"].is_a?(String) &&
        [ true, false ].include?(row["unassigned"])
      raise error("bad_response", "row #{index + 1} is incomplete") unless valid
    end

    def iso_date?(value)
      value.is_a?(String) && Date.iso8601(value)
    rescue Date::Error
      false
    end
  end
end
