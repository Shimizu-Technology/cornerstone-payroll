# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # AIRE `settings` rows (key/value) that describe the one shared kiosk
      # location -> a native site and the company's location policy. AIRE has
      # no sites table, so the keys below are the whole contract; any other
      # site_, location_ or clock_in_location_ key is reported as unrecognized,
      # not guessed at.
      #
      # Live AIRE names its kiosk location with clock_in_location_* keys; each
      # one is read as its canonical key. When a snapshot carries both names
      # for one setting with different values, that part of the unit is refused.
      class Settings < Base
        SITE_KEYS = %w[site_name site_code site_timezone location_label].freeze
        PIN_KEYS = %w[location_latitude location_longitude location_radius_meters].freeze
        POLICY_KEYS = %w[location_enforcement location_unavailable_action].freeze
        CANONICAL_KEYS = (SITE_KEYS + PIN_KEYS + POLICY_KEYS).freeze
        ALIASES = {
          "clock_in_location_name" => "site_name", "clock_in_location_latitude" => "location_latitude",
          "clock_in_location_longitude" => "location_longitude", "clock_in_location_radius_meters" => "location_radius_meters",
          "clock_in_location_enforced" => "location_enforcement"
        }.freeze
        KNOWN_KEYS = (CANONICAL_KEYS + ALIASES.keys).freeze
        ENFORCED_FOR = { "true" => "require", "false" => "off" }.freeze

        # A location setting that did not convert (a rule blocked by an existing native rule, say)
        # is re-attempted on its own once the lead has converted.
        def self.retryable_child_types = %w[setting]

        # One unit: the planned lead setting plus every other location setting.
        # The site and the location rules are built independently, so one that
        # cannot be made (a name conflict, an unrecognized or incomplete key)
        # leaves its own settings unmatched without undoing the part that can.
        # On a retry the site and rules this unit already made are reused.
        def call(record, children_by_type)
          records = [ record ] + (children_by_type["setting"] || [])
          values, problems = canonical_values(records)
          earlier = records.filter_map { |row| ctx.items[row.id] if ctx.items[row.id]&.done? }

          site_error = policy_error = nil
          site = earlier_target(earlier, "TimekeepingSite") || attempt(-> { build_site(values, problems) }) { |error| site_error = error }
          policy = earlier_target(earlier, "TimekeepingLocationPolicy") || attempt(-> { build_policy(values, problems) }) { |error| policy_error = error }
          unless site || policy
            raise site_error || policy_error ||
              Unmatched.new("location_settings_incomplete", "The AIRE location settings name no site and no location rule to convert.", owner: "source_data")
          end

          pin_ok = site&.location_set_at.present?
          outcomes = records.reject { |row| ctx.items[row.id]&.done? }.map do |row|
            outcome_for(row, site: site, policy: policy, pin_ok: pin_ok, site_error: site_error, policy_error: policy_error, values: values)
          end
          lead = outcomes.find { |outcome| outcome.record.id == record.id }
          others = outcomes.reject { |outcome| outcome.record.id == record.id }
          return result(lead.target, lead.facts, others) unless lead.unmatched

          # The lead itself cannot convert. If something else in the unit did (or already had),
          # the unit still commits and the lead is recorded unmatched with its own reason.
          unless others.any? { |outcome| outcome.unmatched.nil? } || earlier.any?
            raise Unmatched.new(lead.unmatched.code, lead.unmatched.message, owner: lead.unmatched.owner)
          end

          Result.new(target: nil, facts: {}, children: others, unmatched: lead.unmatched)
        end

        # The lead already converted: the site and rules it made are reused, whichever is
        # missing is attempted again, and only the settings that did not convert get an outcome.
        def retry_children(record, parent_item, todo, children_by_type)
          records = [ record ] + (children_by_type["setting"] || [])
          values, problems = canonical_values(records)
          earlier = records.filter_map { |row| ctx.items[row.id] if ctx.items[row.id]&.done? }

          site_error = policy_error = nil
          site = earlier_target(earlier, "TimekeepingSite") || attempt(-> { build_site(values, problems) }) { |error| site_error = error }
          policy = earlier_target(earlier, "TimekeepingLocationPolicy") || attempt(-> { build_policy(values, problems) }) { |error| policy_error = error }
          pin_ok = site&.location_set_at.present?
          todo.map { |row| outcome_for(row, site: site, policy: policy, pin_ok: pin_ok, site_error: site_error, policy_error: policy_error, values: values) }
        end

        private

        def attempt(builder, &on_error)
          builder.call
        rescue Unmatched => error
          on_error.call(error)
          nil
        end

        def earlier_target(items, target_type)
          items.find { |item| item.target_type == target_type }&.target
        end

        # The unit's settings by canonical key, and the canonical keys that cannot be read:
        # { key => :invalid } for a clock_in_location_enforced that is not true or false,
        # { key => :conflict } where the two names for one setting disagree.
        def canonical_values(records)
          raw = records.to_h { |row| [ data(row)["key"].to_s, data(row)["value"] ] }
          values = raw.dup
          problems = {}
          ALIASES.each do |alias_key, canonical|
            next unless raw.key?(alias_key)

            value = alias_value(alias_key, raw[alias_key])
            if value.nil?
              problems[canonical] = :invalid
            elsif raw.key?(canonical) && !same_setting?(canonical, raw[canonical], value)
              problems[canonical] = :conflict
            elsif !raw.key?(canonical)
              values[canonical] = value
            end
          end
          [ values, problems ]
        end

        # The canonical value for an alias, or nil when clock_in_location_enforced is not a boolean.
        def alias_value(alias_key, value)
          return value unless alias_key == "clock_in_location_enforced"
          return ENFORCED_FOR[value.to_s] if value == true || value == false

          ENFORCED_FOR[Parsing.text(value)&.downcase]
        end

        # Pin numbers compare as numbers ("75" and "75.0" are one radius); names and codes compare as text.
        def same_setting?(key, left, right)
          if PIN_KEYS.include?(key)
            left_number = Parsing.decimal(left)
            right_number = Parsing.decimal(right)
            return left_number == right_number if left_number && right_number
          end

          Parsing.text(left) == Parsing.text(right)
        end

        def assert_no_conflict!(problems, keys)
          relevant = problems.slice(*keys)
          return if relevant.empty?

          if relevant.value?(:invalid)
            raise Unmatched.new("location_enforcement_invalid", "AIRE clock_in_location_enforced is not true or false, so no location rules were converted.", owner: "source_data")
          end

          names = relevant.keys.map { |key| "#{key} / #{ALIASES.key(key)}" }.join(", ")
          raise Unmatched.new("location_setting_conflict", "AIRE has two different values for the same location setting (#{names}), so it was not converted. Keep one, then export a new snapshot.",
            owner: "source_data")
        end

        def outcome_for(row, site:, policy:, pin_ok:, site_error:, policy_error:, values:)
          source_key = data(row)["key"].to_s
          key = ALIASES.fetch(source_key, source_key)
          facts = { "key" => source_key }
          facts["canonical_key"] = key if key != source_key
          if KNOWN_KEYS.exclude?(key)
            child_unmatched(row, "unrecognized_location_setting", "AIRE setting #{source_key.inspect} is not a location setting this conversion understands.", owner: "operator")
          elsif POLICY_KEYS.include?(key)
            return child_ok(row, policy, facts) if policy
            return refused(row, policy_error) if policy_error

            child_unmatched(row, "location_policy_not_converted", policy_missing_message(source_key, values), owner: "operator")
          elsif site_error
            refused(row, site_error)
          elsif PIN_KEYS.include?(key) && !pin_ok
            child_unmatched(row, "incomplete_site_location", "The site's location pin needs a latitude, longitude and radius together; #{source_key} was not used.", owner: "source_data")
          elsif site
            child_ok(row, site, facts)
          else
            child_unmatched(row, "site_not_converted", "No site was converted for #{source_key}.", owner: "operator")
          end
        end

        def refused(row, error)
          child_unmatched(row, error.code, error.message, owner: error.owner)
        end

        def policy_missing_message(key, values)
          if Parsing.text(values["location_enforcement"]).nil?
            "AIRE has no location_enforcement (or clock_in_location_enforced) value, so no location rules were created and #{key} was not applied."
          else
            "The company already has location rules, so #{key} was not applied."
          end
        end

        def build_site(values, problems)
          assert_no_conflict!(problems, SITE_KEYS + PIN_KEYS)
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
        rescue ActiveRecord::RecordInvalid => error
          raise unless error.record.is_a?(TimekeepingSite)

          # An out-of-range pin (a latitude of 91, say) refuses the site only; the location rule converts on its own.
          raise Unmatched.new("site_invalid", "The AIRE location settings do not make a valid site: #{error.record.errors.full_messages.to_sentence}.", owner: "source_data")
        end

        def pin_values(values)
          latitude = Parsing.decimal(values["location_latitude"])
          longitude = Parsing.decimal(values["location_longitude"])
          radius = Parsing.decimal(values["location_radius_meters"])
          return unless latitude && longitude && radius && radius.frac.zero?

          { latitude: latitude, longitude: longitude, radius: radius.to_i }
        end

        def build_policy(values, problems)
          assert_no_conflict!(problems, POLICY_KEYS)
          enforcement = Parsing.text(values["location_enforcement"])
          return unless enforcement
          unless TimekeepingLocationPolicy::ENFORCEMENTS.include?(enforcement)
            raise Unmatched.new("location_enforcement_invalid", "AIRE location enforcement #{enforcement.inspect} is not off, flag or require (or clock_in_location_enforced true or false).", owner: "source_data")
          end
          return if TimekeepingLocationPolicy.exists?(company_id: ctx.company.id)

          unavailable = Parsing.text(values["location_unavailable_action"]) || "block"
          unless TimekeepingLocationPolicy::UNAVAILABLE_ACTIONS.include?(unavailable)
            raise Unmatched.new("location_unavailable_action_invalid", "AIRE location_unavailable_action #{unavailable.inspect} is not block or flag.", owner: "source_data")
          end
          TimekeepingLocationPolicy.create!(company_id: ctx.company.id, enforcement: enforcement, unavailable_action: unavailable,
            updated_by_user_id: ctx.actor.id)
        end
      end
    end
  end
end
