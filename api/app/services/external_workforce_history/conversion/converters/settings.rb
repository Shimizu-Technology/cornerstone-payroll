# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # AIRE `settings` rows (key/value) that describe the one shared kiosk
      # location -> a native site and the company's location policy. AIRE has
      # no sites table, so the keys below are the whole contract; any other
      # site_ or location_ key is reported as unrecognized, not guessed at.
      class Settings < Base
        SITE_KEYS = %w[site_name site_code site_timezone location_label].freeze
        PIN_KEYS = %w[location_latitude location_longitude location_radius_meters].freeze
        POLICY_KEYS = %w[location_enforcement location_unavailable_action].freeze
        KNOWN_KEYS = (SITE_KEYS + PIN_KEYS + POLICY_KEYS).freeze

        def call(record, children_by_type)
          records = [ record ] + (children_by_type["setting"] || [])
          values = {}
          by_key = {}
          records.each do |row|
            key = data(row)["key"].to_s
            values[key] = data(row)["value"]
            by_key[key] = row
          end

          site = build_site(values)
          policy = build_policy(values)
          unless site || policy
            raise Unmatched.new("location_settings_incomplete", "The AIRE location settings name no site and no location rule to convert.", owner: "source_data")
          end

          pin_ok = site&.location_set_at.present?
          children = records.map do |row|
            key = data(row)["key"].to_s
            outcome = if KNOWN_KEYS.exclude?(key)
              child_unmatched(row, "unrecognized_location_setting", "AIRE setting #{key.inspect} is not a location setting this conversion understands.", owner: "operator")
            elsif PIN_KEYS.include?(key) && !pin_ok
              child_unmatched(row, "incomplete_site_location", "The site's location pin needs a latitude, longitude and radius together; #{key} was not used.", owner: "source_data")
            elsif POLICY_KEYS.include?(key)
              policy ? child_ok(row, policy, { "key" => key }) : child_unmatched(row, "location_policy_not_converted", "The company already has location rules, so #{key} was not applied.", owner: "operator")
            elsif site
              child_ok(row, site, { "key" => key })
            else
              child_unmatched(row, "site_not_converted", "No site was converted for #{key}.", owner: "operator")
            end
            outcome
          end
          lead = children.find { |child| child.record.id == record.id }
          raise Unmatched.new(lead.unmatched.code, lead.unmatched.message, owner: lead.unmatched.owner) if lead.unmatched

          result(lead.target, lead.facts, children.reject { |child| child.record.id == record.id })
        end

        private

        def build_site(values)
          name = Parsing.text(values["site_name"], 120)
          pin = pin_values(values)
          name ||= "Main site (AIRE kiosk location)" if pin
          return unless name

          code = Parsing.text(values["site_code"], 40)
          timezone = Parsing.text(values["site_timezone"], 64) || Parsing::ZONE_NAME
          active = TimekeepingSite.where(company_id: ctx.company.id, status: "active")
          if active.where("lower(btrim(name)) = ?", name.downcase).exists? || (code && active.where("lower(btrim(code)) = ?", code.downcase).exists?)
            raise Unmatched.new("native_name_conflict", "An active site named \"#{name}\" (or with that code) already exists. Rename or archive it, then run the conversion again.")
          end

          attributes = { company_id: ctx.company.id, name: name, code: code, timezone: timezone, status: "active", created_by_user_id: ctx.actor.id }
          if pin
            attributes.merge!(latitude: pin[:latitude], longitude: pin[:longitude], geofence_radius_meters: pin[:radius],
              location_label: Parsing.text(values["location_label"], 120) || "Location from AIRE",
              location_set_at: ctx.now, location_set_by_user_id: ctx.actor.id)
          end
          TimekeepingSite.create!(attributes)
        end

        def pin_values(values)
          latitude = Parsing.decimal(values["location_latitude"])
          longitude = Parsing.decimal(values["location_longitude"])
          radius = Parsing.decimal(values["location_radius_meters"])
          return unless latitude && longitude && radius && radius.frac.zero?

          { latitude: latitude, longitude: longitude, radius: radius.to_i }
        end

        def build_policy(values)
          enforcement = Parsing.text(values["location_enforcement"])
          return unless enforcement
          unless TimekeepingLocationPolicy::ENFORCEMENTS.include?(enforcement)
            raise Unmatched.new("location_enforcement_invalid", "AIRE location_enforcement #{enforcement.inspect} is not off, flag or require.", owner: "source_data")
          end
          return if TimekeepingLocationPolicy.exists?(company_id: ctx.company.id)

          unavailable = Parsing.text(values["location_unavailable_action"]) || "block"
          TimekeepingLocationPolicy.create!(company_id: ctx.company.id, enforcement: enforcement, unavailable_action: unavailable,
            updated_by_user_id: ctx.actor.id)
        end
      end
    end
  end
end
