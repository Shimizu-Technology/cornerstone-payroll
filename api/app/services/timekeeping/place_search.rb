# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "uri"

module Timekeeping
  # Finds a place for a site pin (p3.03, #876) through OpenStreetMap's
  # Nominatim, the same lookup AIRE uses for its clock-in pin. The browser
  # never calls the provider: the host is fixed here (no caller-supplied URL,
  # so no SSRF), requests time out quickly, results are cached, and a shared
  # per-minute budget keeps us inside Nominatim's usage policy. Staging and
  # PLACE_SEARCH_PROVIDER=off refuse before any request, and administrators
  # can always type coordinates instead.
  module PlaceSearch
    class Error < StandardError
      attr_reader :code

      def initialize(code, message)
        @code = code
        super(message)
      end
    end

    ENDPOINT = URI("https://nominatim.openstreetmap.org/search").freeze
    PROVIDER_ENV = "PLACE_SEARCH_PROVIDER"
    MIN_QUERY_LENGTH = 3
    MAX_QUERY_LENGTH = 200
    RESULT_LIMIT = 5
    OPEN_TIMEOUT = 4
    READ_TIMEOUT = 6
    MAX_BODY_BYTES = 200_000
    CACHE_TTL = 12.hours
    SPACING_INTERVAL = 1.second
    SPACING_CACHE_KEY = "timekeeping:place_search:spacing"
    RATE_LIMIT_PER_MINUTE = 20
    USER_AGENT = "CornerstonePayroll/1.0 (site location setup; https://shimizu-technology.com)"

    module_function

    def enabled?
      ENV.fetch(PROVIDER_ENV, "nominatim").to_s.strip.downcase == "nominatim"
    end

    def search(query)
      text = query.to_s.squish
      if text.length < MIN_QUERY_LENGTH || text.length > MAX_QUERY_LENGTH
        raise Error.new("invalid_query", "Search for a place or address of #{MIN_QUERY_LENGTH} to #{MAX_QUERY_LENGTH} characters.")
      end
      raise Error.new("place_search_unavailable", "Place search is off. Enter the latitude and longitude instead.") unless enabled?
      StagingOutboundPolicy.block!("Place search")

      Rails.cache.fetch(cache_key(text), expires_in: CACHE_TTL) do
        reserve_request!
        fetch(text)
      end
    end

    def fetch(text)
      uri = ENDPOINT.dup
      uri.query = URI.encode_www_form(q: text, format: "jsonv2", limit: RESULT_LIMIT, addressdetails: 0)
      request = Net::HTTP::Get.new(uri)
      request["Accept"] = "application/json"
      request["User-Agent"] = USER_AGENT

      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) do |http|
        http.request(request)
      end
      unless response.is_a?(Net::HTTPSuccess) && response.body.to_s.bytesize <= MAX_BODY_BYTES
        raise Error.new("place_search_failed", "Place search did not answer. Try again, or enter the latitude and longitude.")
      end

      parse(response.body)
    rescue Timeout::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError, IOError
      raise Error.new("place_search_failed", "Place search did not answer. Try again, or enter the latitude and longitude.")
    end

    def parse(body)
      payload = JSON.parse(body)
      raise Error.new("place_search_failed", "Place search returned an unexpected answer.") unless payload.is_a?(Array)

      payload.first(RESULT_LIMIT).filter_map do |row|
        next unless row.is_a?(Hash)

        latitude = Float(row["lat"].to_s, exception: false)
        longitude = Float(row["lon"].to_s, exception: false)
        label = row["display_name"].to_s.squish.first(255)
        next unless latitude&.between?(-90, 90) && longitude&.between?(-180, 180) && label.present?

        { label: label, latitude: latitude.round(6), longitude: longitude.round(6) }
      end
    rescue JSON::ParserError
      raise Error.new("place_search_failed", "Place search returned an unexpected answer.")
    end

    # One shared per-second spacing gate and per-minute budget across every
    # administrator so outbound requests stay inside Nominatim's public usage
    # policy. A cache store without state (NullStore in unit tests) leaves
    # requests alone.
    def reserve_request!
      if Rails.cache.write(SPACING_CACHE_KEY, 1, expires_in: SPACING_INTERVAL, unless_exist: true) == false
        raise Error.new("place_search_rate_limited", "Place search is busy. Wait a moment, or enter the latitude and longitude.")
      end

      window = Time.current.to_i / 60
      key = "timekeeping:place_search:rate:#{window}"
      count = Rails.cache.increment(key, 1, expires_in: 2.minutes)
      if count.nil? && Rails.cache.write(key, 1, expires_in: 2.minutes, unless_exist: true)
        count = 1
      end
      return if count.nil? || count <= RATE_LIMIT_PER_MINUTE

      raise Error.new("place_search_rate_limited", "Place search is busy. Wait a minute, or enter the latitude and longitude.")
    end

    def cache_key(text)
      "timekeeping:place_search:v1:#{Digest::SHA256.hexdigest(text.downcase)}"
    end
  end
end
