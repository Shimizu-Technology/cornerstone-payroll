# frozen_string_literal: true

require "digest"
require "socket"
require "timeout"

class ClientDocumentScanner
  # Synchronous ClamAV (clamd) TCP INSTREAM fallback adapter (p2.06b).
  #
  # Use when GuardDuty Malware Protection for S3 is unavailable in the chosen
  # region or counsel prefers keeping scan bytes inside the Render private
  # network. Streams verified quarantined bytes to clamd over TCP port 3310
  # using zINSTREAM\0:
  #   - "stream: OK"         -> "clean"
  #   - "stream: ... FOUND"  -> "infected"
  #   - ERROR / size limit / malformed -> "error" (never "clean")
  #   - Socket/timeout error -> ClientDocumentScanner::TransientError (retryable)
  class ClamAvAdapter
    REQUIRED_ENV = %w[UPLOAD_SCAN_CLAMAV_HOST].freeze
    CONFIG_ENV = %w[UPLOAD_SCAN_CLAMAV_HOST UPLOAD_SCAN_CLAMAV_PORT UPLOAD_SCAN_CLAMAV_TIMEOUT].freeze
    DEFAULT_PORT = 3310
    DEFAULT_TIMEOUT_SECONDS = 30
    CHUNK_BYTES = 64.kilobytes
    MAX_RESPONSE_BYTES = 4096
    TRANSIENT_ERRORS = [
      Errno::ECONNREFUSED,
      Errno::ECONNRESET,
      Errno::EHOSTUNREACH,
      Errno::ENETUNREACH,
      Errno::ETIMEDOUT,
      Errno::EPIPE,
      SocketError,
      Timeout::Error,
      IOError
    ].freeze

    def self.configured_any?(env: ENV)
      CONFIG_ENV.any? { |name| env[name].to_s.strip.present? }
    end

    def self.configuration_failure(env: ENV)
      return "Remote malware scanning is disabled in staging" if StagingOutboundPolicy.staging?(env)
      return "Remote malware scanning is disabled for DEPLOYMENT_ENV=local" if LocalDeployment.local?(env)

      host = env["UPLOAD_SCAN_CLAMAV_HOST"].to_s.strip
      return "ClamAV malware scanner isn't configured: UPLOAD_SCAN_CLAMAV_HOST" if host.empty?

      port = parse_positive_int(env["UPLOAD_SCAN_CLAMAV_PORT"], DEFAULT_PORT)
      return "Invalid UPLOAD_SCAN_CLAMAV_PORT" unless port&.between?(1, 65_535)

      timeout = parse_positive_int(env["UPLOAD_SCAN_CLAMAV_TIMEOUT"], DEFAULT_TIMEOUT_SECONDS)
      return "Invalid UPLOAD_SCAN_CLAMAV_TIMEOUT" unless timeout&.between?(1, 300)

      nil
    end

    def self.parse_positive_int(value, default)
      raw = value.to_s.strip
      return default if raw.empty?

      Integer(raw, 10)
    rescue ArgumentError
      nil
    end

    def initialize(env: ENV, socket_factory: nil)
      @env = env
      @socket_factory = socket_factory
    end

    def engine_name
      "clamav"
    end

    def initial_status
      "pending"
    end

    def allowed?(document:, purpose:)
      document.upload_scan_status == "clean"
    end

    def configuration_failure
      self.class.configuration_failure(env: @env)
    end

    def scan(document:, storage:, **_options)
      failure = configuration_failure
      raise TaxDocumentScanner::Unavailable, failure if failure

      source_key = Array(document.scan_storage_keys).first
      raise ArgumentError, "Document has no scan storage key" if source_key.blank?

      bytes = storage.download(source_key)
      raise TaxDocumentStorage::StorageError, "Quarantined file is missing" if bytes.nil?

      if document.respond_to?(:checksum_sha256) && document.checksum_sha256.present? &&
          Digest::SHA256.hexdigest(bytes) != document.checksum_sha256.to_s
        raise TaxDocumentStorage::ChecksumMismatch, "Quarantined file changed after upload"
      end

      reply = stream_to_clamd(bytes)
      parse_reply(reply)
    rescue *TRANSIENT_ERRORS => error
      raise ClientDocumentScanner::TransientError, "ClamAV scan transport error (#{error.class.name})"
    end

    private

    def stream_to_clamd(bytes)
      timeout = self.class.parse_positive_int(@env["UPLOAD_SCAN_CLAMAV_TIMEOUT"], DEFAULT_TIMEOUT_SECONDS)
      Timeout.timeout(timeout) do
        socket = open_socket(timeout)
        begin
          socket.write("zINSTREAM\0")
          offset = 0
          while offset < bytes.bytesize
            chunk = bytes.byteslice(offset, CHUNK_BYTES)
            socket.write([ chunk.bytesize ].pack("N"))
            socket.write(chunk)
            offset += chunk.bytesize
          end
          socket.write([ 0 ].pack("N"))
          socket.flush if socket.respond_to?(:flush)
          read_reply(socket)
        ensure
          socket&.close
        end
      end
    end

    def open_socket(timeout)
      host = @env.fetch("UPLOAD_SCAN_CLAMAV_HOST").to_s.strip
      port = self.class.parse_positive_int(@env["UPLOAD_SCAN_CLAMAV_PORT"], DEFAULT_PORT)
      return @socket_factory.call(host, port, timeout) if @socket_factory

      Socket.tcp(host, port, connect_timeout: [ timeout, 10 ].min)
    end

    def read_reply(socket)
      raw = socket.read(MAX_RESPONSE_BYTES + 1).to_s
      return "" if raw.bytesize > MAX_RESPONSE_BYTES

      raw.delete_suffix("\0").strip
    end

    def parse_reply(reply)
      return "clean" if reply.match?(/\Astream:\s+OK\z/)
      return "infected" if reply.match?(/\Astream:\s+.+\s+FOUND\z/)

      "error"
    end
  end
end
