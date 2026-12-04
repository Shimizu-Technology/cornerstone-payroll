# frozen_string_literal: true

module HoursSources
  class Configuration
    PRIMARY_KEYS = (%w[connected_app manual salaried_only] + Company::PAYROLL_INTAKE_SOURCE_TYPES).freeze
    LABELS = {
      "connected_app" => "Connected time tracking (AIRE)",
      "custom_time_tracking" => "Connected time tracking",
      "cornerstone_tax_time_tracking" => "Cornerstone Tax time tracking",
      "manual" => "Manual entry",
      "salaried_only" => "Salaried only",
      "timecard_ocr" => "Timecard import"
    }.freeze

    def self.label(key)
      return if key.blank?

      LABELS[key] || PayrollIntake::Registry.find(key)&.label || "Connected time tracking"
    end

    def self.connection_key(kind)
      case kind
      when "aire_services" then "connected_app"
      when "cornerstone_tax" then "cornerstone_tax_time_tracking"
      else "custom_time_tracking"
      end
    end

    def initialize(company, on: PayrollBusinessClock.today)
      @company = company
      @on = on
    end

    def primary
      configured = @company.primary_hours_source
      available_primary_keys.include?(configured) ? configured : legacy_primary
    end

    def legacy_primary
      saved = saved_primary
      return saved if saved
      return "connected_app" if active_connections.include?("connected_app")

      @company.portal_submittable_intake_descriptor&.key || "manual"
    end

    def available_primary_keys
      (allowed_keys & PRIMARY_KEYS) | [ "salaried_only" ]
    end

    def payload(primary: self.primary)
      {
        primary: source(primary),
        secondary: (allowed_keys - [ primary ]).map { |key| source(key) },
        available_primary_keys: available_primary_keys,
        portal_format: source(@company.portal_submittable_intake_descriptor&.key)
      }
    end

    private

    def source(key)
      { key: key, label: self.class.label(key) } if key
    end

    def allowed_keys
      %w[manual timecard_ocr] | @company.payroll_intake_descriptors.map(&:key) | active_connections
    end

    def active_connections
      @active_connections ||= @company.time_tracking_sources.active.pluck(:source_type).map do |kind|
        self.class.connection_key(kind)
      end.uniq
    end

    def saved_primary
      profile = ClientOperatingProfile.for_date(@company.id, @on)
      return if !profile || profile.reason == ClientOperatingProfiles::LegacyProfileBuilder::BACKFILL_REASON

      if profile.hours_source == "intake_adapter"
        profile.intake_adapter if allowed_keys.include?(profile.intake_adapter)
      elsif available_primary_keys.include?(profile.hours_source)
        profile.hours_source
      end
    end
  end
end
