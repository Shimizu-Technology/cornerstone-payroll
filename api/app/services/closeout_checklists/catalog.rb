# frozen_string_literal: true

module CloseoutChecklists
  # Fixed vocabulary for pay-period close-out checklists: the four core
  # fulfillment steps (owned by the fulfillment step generator), their
  # platform defaults, and the shape of firm custom item templates.
  module Catalog
    CORE_STEP_KEYS = %w[prep_tax_checks drop_tax_checks prep_payroll_checks deliver_payroll_checks].freeze
    CORE_STEP_ATTRIBUTES = %w[enabled due_offset_days_from_payday proof_required].freeze
    PLATFORM_CORE_STEP_DEFAULTS = {
      "prep_tax_checks" => { "enabled" => true, "due_offset_days_from_payday" => 0, "proof_required" => false },
      "drop_tax_checks" => { "enabled" => true, "due_offset_days_from_payday" => 1, "proof_required" => true },
      "prep_payroll_checks" => { "enabled" => true, "due_offset_days_from_payday" => 0, "proof_required" => false },
      "deliver_payroll_checks" => { "enabled" => true, "due_offset_days_from_payday" => 0, "proof_required" => true }
    }.transform_values(&:freeze).freeze

    # Read-only status hints evaluated when a checklist is read. A hint never
    # completes an item and never blocks manual completion.
    AUTO_CHECK_SIGNALS = %w[none eftps_recorded guam_withholding_recorded].freeze
    CATEGORIES = %w[
      tax_remittance benefits_remittance garnishment_remittance filing client_communication other
    ].freeze
    TEMPLATE_ATTRIBUTES = %w[item_key label category default_enabled auto_check_signal proof_required].freeze
    ITEM_KEY_FORMAT = /\A[a-z][a-z0-9_]{0,63}\z/
    # Company items use their own key namespace so a firm template added
    # later never shares a key with one.
    COMPANY_ITEM_KEY_PREFIX = "company_"
    LABEL_MAX_LENGTH = 120
    MAX_TEMPLATES = 50
    DUE_OFFSET_RANGE = (-7..14)

    class << self
      def core_step_default_errors(value)
        return [ "must be a JSON object" ] unless value.is_a?(Hash)

        value.flat_map do |step_key, attributes|
          next [ "has an unknown step #{step_key.to_s.inspect}" ] unless CORE_STEP_KEYS.include?(step_key)
          next [ "#{step_key} must be a JSON object" ] unless attributes.is_a?(Hash)

          attributes.flat_map do |name, setting|
            case name
            when "enabled", "proof_required"
              boolean?(setting) ? [] : [ "#{step_key}.#{name} must be true or false" ]
            when "due_offset_days_from_payday"
              due_offset?(setting) ? [] : [ "#{step_key}.due_offset_days_from_payday must be a whole number from -7 to 14" ]
            else
              [ "#{step_key} has an unknown setting #{name.to_s.inspect}" ]
            end
          end
        end
      end

      def template_errors(value)
        return [ "must be a JSON array" ] unless value.is_a?(Array)
        return [ "can have at most #{MAX_TEMPLATES} items" ] if value.size > MAX_TEMPLATES

        errors = value.each_with_index.flat_map { |template, index| single_template_errors(template, index) }
        keys = value.filter_map { |template| template["item_key"] if template.is_a?(Hash) }
        duplicates = keys.tally.select { |_key, count| count > 1 }.keys
        errors << "repeat item keys #{duplicates.join(', ')}" if duplicates.any?
        errors
      end

      def boolean?(value)
        value == true || value == false
      end

      def company_item_key?(item_key)
        item_key.to_s.start_with?(COMPANY_ITEM_KEY_PREFIX)
      end

      def due_offset?(value)
        value.is_a?(Integer) && DUE_OFFSET_RANGE.cover?(value)
      end

      private

      def single_template_errors(template, index)
        return [ "item #{index + 1} must be a JSON object" ] unless template.is_a?(Hash)

        label = "item #{index + 1}"
        errors = (template.keys - TEMPLATE_ATTRIBUTES).map { |name| "#{label} has an unknown setting #{name.to_s.inspect}" }
        item_key = template["item_key"]
        if !item_key.is_a?(String) || !item_key.match?(ITEM_KEY_FORMAT)
          errors << "#{label} needs an item key of lowercase letters, digits and underscores"
        elsif company_item_key?(item_key)
          errors << "#{label} item key can't start with #{COMPANY_ITEM_KEY_PREFIX}, which is kept for company items"
        end
        unless template["label"].is_a?(String) && template["label"].strip.length.between?(1, LABEL_MAX_LENGTH)
          errors << "#{label} needs a name of 1 to #{LABEL_MAX_LENGTH} characters"
        end
        errors << "#{label} has an unknown category" unless CATEGORIES.include?(template["category"])
        errors << "#{label} has an unknown status hint" unless AUTO_CHECK_SIGNALS.include?(template["auto_check_signal"])
        %w[default_enabled proof_required].each do |name|
          errors << "#{label} #{name} must be true or false" unless boolean?(template[name])
        end
        errors
      end
    end
  end
end
