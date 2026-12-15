# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "uri"

module Timekeeping
  # Finds site pins through a fixed server-side provider. Nominatim remains the
  # default; Google Places is inert unless explicitly selected and keyed. The
  # browser never receives provider credentials or calls either provider.
  module PlaceSearch
    class Error < StandardError
      attr_reader :code

      def initialize(code, message)
        @code = code
        super(message)
      end
    end

    NOMINATIM_ENDPOINT = URI("https://nominatim.openstreetmap.org/search").freeze
    GOOGLE_ENDPOINT = URI("https://places.googleapis.com/v1/places:searchText").freeze
    PROVIDER_ENV = "PLACE_SEARCH_PROVIDER"
    GOOGLE_KEY_ENV = "GOOGLE_MAPS_API_KEY"
    GUAM_CENTER = { latitude: 13.4443, longitude: 144.7937 }.freeze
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
    FALLBACK_GUIDANCE = "Drag the pin on the map or enter the latitude and longitude."
    SEARCH_FAILURE = "Place search did not answer. Try again, or #{FALLBACK_GUIDANCE}"

    module_function

    def provider
      configured_provider = ENV[PROVIDER_ENV].to_s.strip.downcase.presence || "nominatim"
      case configured_provider
      when "nominatim" then :nominatim
      when "google" then ENV[GOOGLE_KEY_ENV].to_s.strip.present? ? :google : nil
      end
    end

    def enabled?
      provider.present?
    end

    def search(query)
      text = query.to_s.squish
      if text.length < MIN_QUERY_LENGTH || text.length > MAX_QUERY_LENGTH
        raise Error.new("invalid_query", "Search for a place or address of #{MIN_QUERY_LENGTH} to #{MAX_QUERY_LENGTH} characters.")
      end
      selected_provider = provider
      unless selected_provider
        raise Error.new("place_search_unavailable", "Place search is off. #{FALLBACK_GUIDANCE}")
      end
      StagingOutboundPolicy.block!("Place search")

      Rails.cache.fetch(cache_key(selected_provider, text), expires_in: CACHE_TTL) do
        reserve_request!
        selected_provider == :google ? fetch_google(text) : fetch_nominatim(text)
      end
    end

    def fetch_nominatim(text)
      uri = NOMINATIM_ENDPOINT.dup
      uri.query = URI.encode_www_form(q: text, format: "jsonv2", limit: RESULT_LIMIT, addressdetails: 0)
      request = Net::HTTP::Get.new(uri)
      request["Accept"] = "application/json"
      request["User-Agent"] = USER_AGENT
      response = request_http(uri, request)
      check_response!(response)
      parse_nominatim(response.body)
    rescue Timeout::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError, IOError
      raise Error.new("place_search_failed", SEARCH_FAILURE)
    end

    def fetch_google(text)
      request = Net::HTTP::Post.new(GOOGLE_ENDPOINT)
      request["Content-Type"] = "application/json"
      request["Accept"] = "application/json"
      request["X-Goog-Api-Key"] = ENV.fetch(GOOGLE_KEY_ENV).to_s.strip
      request["X-Goog-FieldMask"] = "places.displayName,places.formattedAddress,places.location"
      payload = { textQuery: text, pageSize: RESULT_LIMIT }
      payload[:locationBias] = { circle: { center: GUAM_CENTER, radius: 50_000.0 } } unless query_specifies_region?(text)
      request.body = JSON.generate(payload)

      response = request_http(GOOGLE_ENDPOINT, request)
      check_response!(response)
      parse_google(response.body)
    rescue Timeout::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError, IOError
      raise Error.new("place_search_failed", SEARCH_FAILURE)
    end

    def request_http(uri, request)
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) do |http|
        http.request(request)
      end
    end

    def check_response!(response)
      return if response.is_a?(Net::HTTPSuccess) && response.body.to_s.bytesize <= MAX_BODY_BYTES

      raise Error.new("place_search_failed", SEARCH_FAILURE)
    end

    def parse_nominatim(body)
      payload = JSON.parse(body)
      raise Error.new("place_search_failed", "Place search returned an unexpected answer. #{FALLBACK_GUIDANCE}") unless payload.is_a?(Array)

      payload.first(RESULT_LIMIT).filter_map do |row|
        next unless row.is_a?(Hash)

        place_result(row["display_name"], row["lat"], row["lon"])
      end
    rescue JSON::ParserError
      raise Error.new("place_search_failed", "Place search returned an unexpected answer. #{FALLBACK_GUIDANCE}")
    end

    def parse_google(body)
      payload = JSON.parse(body)
      raise Error.new("place_search_failed", "Place search returned an unexpected answer. #{FALLBACK_GUIDANCE}") unless payload.is_a?(Hash)

      places = payload["places"]
      raise Error.new("place_search_failed", "Place search returned an unexpected answer. #{FALLBACK_GUIDANCE}") unless places.nil? || places.is_a?(Array)

      Array(places).first(RESULT_LIMIT).filter_map do |row|
        next unless row.is_a?(Hash)

        label = row["formattedAddress"].presence
        display_name = row["displayName"]
        label ||= display_name["text"] if display_name.is_a?(Hash)
        location = row["location"]
        next unless location.is_a?(Hash)

        place_result(label, location["latitude"], location["longitude"])
      end
    rescue JSON::ParserError
      raise Error.new("place_search_failed", "Place search returned an unexpected answer. #{FALLBACK_GUIDANCE}")
    end

    def place_result(label_value, latitude_value, longitude_value)
      latitude = Float(latitude_value.to_s, exception: false)
      longitude = Float(longitude_value.to_s, exception: false)
      label = label_value.to_s.squish.first(255)
      return unless latitude&.between?(-90, 90) && longitude&.between?(-180, 180) && label.present?

      { label: label, latitude: latitude.round(6), longitude: longitude.round(6) }
    end

    # A qualified place name should be resolved as entered. Unqualified local
    # business/address searches default to Guam to reduce ambiguous results.
    def query_specifies_region?(text)
      text.match?(/,|\b(?:Guam|United States|USA|Canada|Mexico|Japan|Philippines|Australia|New Zealand|Hawaii|California|Texas|New York|Florida|Washington|Oregon|Nevada|Arizona|Colorado|Illinois|Massachusetts)\b/i)
    end

    # One shared per-second spacing gate and per-minute budget across every
    # administrator and provider. Cached answers bypass outbound limits.
    def reserve_request!
      if Rails.cache.write(SPACING_CACHE_KEY, 1, expires_in: SPACING_INTERVAL, unless_exist: true) == false
        raise Error.new("place_search_rate_limited", "Place search is busy. Wait a moment, or #{FALLBACK_GUIDANCE}")
      end

      window = Time.current.to_i / 60
      key = "timekeeping:place_search:rate:#{window}"
      count = Rails.cache.increment(key, 1, expires_in: 2.minutes)
      if count.nil? && Rails.cache.write(key, 1, expires_in: 2.minutes, unless_exist: true)
        count = 1
      end
      return if count.nil? || count <= RATE_LIMIT_PER_MINUTE

      raise Error.new("place_search_rate_limited", "Place search is busy. Wait a minute, or #{FALLBACK_GUIDANCE}")
    end

    def cache_key(selected_provider, text)
      "timekeeping:place_search:v2:#{selected_provider}:#{Digest::SHA256.hexdigest(text.downcase)}"
    end
  end
end
