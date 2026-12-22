# frozen_string_literal: true

module Timekeeping
  # Evaluates one phone clock-in location reading against a company's site
  # pins (p3.03, #876). The phone reads its location once, at the punch, and
  # only when the company's policy asks for it. The evidence kept is the
  # result, distance, radius and accuracy, never the raw coordinates
  # (docs/GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md, item 25).
  module Geofence
    EARTH_RADIUS_METERS = 6_371_008.8
    # Phone accuracy widens the fence a little, so an honest reading at the
    # edge of the site is not refused. Capped so a vague reading can't pass:
    # by the company's policy (accuracy_allowance_meters, 0 to 250 m), or by
    # this default when a policy doesn't say.
    MAX_ACCURACY_ALLOWANCE_METERS = TimekeepingLocationPolicy::DEFAULT_ACCURACY_ALLOWANCE_METERS
    # A reading vaguer than this can't place someone at a site at all.
    MAX_USABLE_ACCURACY_METERS = 500
    # Cell-tower and IP readings can claim tens or hundreds of kilometers.
    # They are real (if useless) readings: they flow through as "unavailable,
    # low_accuracy" instead of failing validation. The cap is half the
    # Earth's circumference, the largest meaningful accuracy radius.
    MAX_REPORTED_ACCURACY_METERS = 20_050_000

    READING_STATUSES = %w[captured refused unavailable].freeze
    UNAVAILABLE_REASONS = %w[timeout position_unavailable unsupported].freeze
    RESULTS = %w[inside outside refused unavailable no_site_pin].freeze
    DECISIONS = %w[allowed allowed_flagged blocked].freeze

    Reading = Data.define(:status, :latitude, :longitude, :accuracy_meters, :reason)

    Evaluation = Data.define(
      :result, :decision, :reason, :site, :distance_meters, :accuracy_meters, :enforcement, :unavailable_action
    ) do
      def blocked?
        decision == "blocked"
      end

      def flagged?
        decision == "allowed_flagged"
      end

      def evidence(evaluated_at:)
        {
          "result" => result,
          "decision" => decision,
          "reason" => reason,
          "enforcement" => enforcement,
          "unavailable_action" => unavailable_action,
          "site_id" => site&.id&.to_s,
          "site_name" => site&.name,
          "radius_meters" => site&.geofence_radius_meters,
          "distance_meters" => distance_meters&.round,
          "accuracy_meters" => accuracy_meters&.round,
          "evaluated_at" => evaluated_at.utc.iso8601
        }
      end
    end

    class InvalidReading < StandardError; end

    module_function

    # Returns nil when the phone sent nothing. Raises InvalidReading for a
    # malformed reading so a bad client can't be mistaken for "unavailable".
    def parse_reading!(raw)
      return nil if raw.nil?

      raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
      raise InvalidReading, "Location must be an object." unless raw.is_a?(Hash)

      raw = raw.stringify_keys
      status = raw["status"]
      raise InvalidReading, "Location status must be captured, refused or unavailable." unless READING_STATUSES.include?(status)

      case status
      when "captured"
        latitude = coordinate!(raw["latitude"], -90, 90, "latitude")
        longitude = coordinate!(raw["longitude"], -180, 180, "longitude")
        accuracy = coordinate!(raw["accuracy_meters"], 0, MAX_REPORTED_ACCURACY_METERS, "accuracy_meters")
        Reading.new(status: status, latitude: latitude, longitude: longitude, accuracy_meters: accuracy, reason: nil)
      when "unavailable"
        reason = UNAVAILABLE_REASONS.include?(raw["reason"]) ? raw["reason"] : "position_unavailable"
        Reading.new(status: status, latitude: nil, longitude: nil, accuracy_meters: nil, reason: reason)
      else
        Reading.new(status: status, latitude: nil, longitude: nil, accuracy_meters: nil, reason: nil)
      end
    end

    # sites: the chosen site, or every active site when the worker made no
    # site choice. Sites without a pin are not checked.
    def evaluate(policy:, sites:, reading:)
      pinned = Array(sites).select(&:location_pinned?)
      base = { enforcement: policy.enforcement, unavailable_action: policy.unavailable_action }
      if pinned.empty?
        return Evaluation.new(result: "no_site_pin", decision: "allowed", reason: nil, site: nil,
          distance_meters: nil, accuracy_meters: nil, **base)
      end

      result, reason, site, distance, accuracy = locate(pinned, reading, allowance_cap: allowance_cap_for(policy))
      Evaluation.new(result: result, decision: decide(policy, result), reason: reason, site: site,
        distance_meters: distance, accuracy_meters: accuracy, **base)
    end

    def distance_meters(lat1, lon1, lat2, lon2)
      d_lat = radians(lat2 - lat1)
      d_lon = radians(lon2 - lon1)
      a = Math.sin(d_lat / 2)**2 + Math.cos(radians(lat1)) * Math.cos(radians(lat2)) * Math.sin(d_lon / 2)**2
      a = a.clamp(0.0, 1.0)
      EARTH_RADIUS_METERS * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a))
    end

    def allowance_cap_for(policy)
      cap = policy.respond_to?(:accuracy_allowance_meters) ? policy.accuracy_allowance_meters : nil
      cap.is_a?(Integer) ? cap.clamp(0, TimekeepingLocationPolicy::MAX_ACCURACY_ALLOWANCE_METERS) : MAX_ACCURACY_ALLOWANCE_METERS
    end

    def locate(pinned, reading, allowance_cap: MAX_ACCURACY_ALLOWANCE_METERS)
      return [ "unavailable", "not_sent", nil, nil, nil ] if reading.nil?
      return [ "refused", nil, nil, nil, nil ] if reading.status == "refused"
      return [ "unavailable", reading.reason, nil, nil, nil ] if reading.status == "unavailable"
      if reading.accuracy_meters > MAX_USABLE_ACCURACY_METERS
        return [ "unavailable", "low_accuracy", nil, nil, reading.accuracy_meters ]
      end

      allowance = [ reading.accuracy_meters, allowance_cap ].min
      measured = pinned.map do |site|
        [ site, distance_meters(reading.latitude, reading.longitude, site.latitude.to_f, site.longitude.to_f) ]
      end
      inside = measured.select { |site, distance| distance <= site.geofence_radius_meters + allowance }
      site, distance = (inside.presence || measured).min_by { |candidate, d| [ d, candidate.id ] }
      [ inside.any? ? "inside" : "outside", nil, site, distance, reading.accuracy_meters ]
    end

    def decide(policy, result)
      return "allowed" if result == "inside"
      return "allowed_flagged" unless policy.enforcement == "require"
      return "blocked" if result == "outside"

      policy.unavailable_action == "block" ? "blocked" : "allowed_flagged"
    end

    def coordinate!(raw, min, max, name)
      value = case raw
      when Integer, Float then raw.to_f
      when String then Float(raw.strip, exception: false) if raw.strip.match?(/\A-?\d{1,8}(\.\d{1,12})?\z/)
      end
      unless value&.finite? && value.between?(min, max)
        raise InvalidReading, "Location #{name} must be a number between #{min} and #{max}."
      end

      value
    end

    def radians(degrees)
      degrees * Math::PI / 180
    end
  end
end
