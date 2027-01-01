# frozen_string_literal: true

module TaxReturns
  module LetterDetails
    AGENCIES = { "guam_drt" => "guam", "irs" => "federal", "ssa" => "federal", "other" => "other", "both" => "both" }.freeze
    LABELS = { "guam_drt" => "DRT", "irs" => "IRS", "ssa" => "Social Security", "other" => "Other agency", "both" => "DRT and IRS" }.freeze
    FIELDS = { "subject" => "What the letter is about", "printed_on" => "Date on the letter", "agency" => "Agency" }.freeze

    module_function

    def read(tax_return)
      saved = tax_return.workflow_events.where(event_type: %w[return_created notice_updated])
        .where("jsonb_typeof(metadata -> 'letter') = 'object'").reorder(id: :desc).pick(:metadata)&.fetch("letter")
      agency = saved&.fetch("agency", nil)
      agency = AGENCIES.key(tax_return.jurisdiction) unless AGENCIES[agency] == tax_return.jurisdiction
      { "agency" => agency || "other", "subject" => saved&.fetch("subject", nil) || tax_return.display_form_type.to_s.sub(/\Ageneral\z/, "Letter to read"),
        "printed_on" => saved&.fetch("printed_on", nil) }
    end

    def version(tax_return)
      "#{tax_return.updated_at.iso8601(6)}:#{tax_return.workflow_events.maximum(:id)}"
    end

    def date?(value)
      value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/) && Date.iso8601(value).year.between?(1990, 2100)
    rescue Date::Error
      false
    end

    def valid?(letter)
      letter && AGENCIES.key?(letter["agency"]) &&
        letter["subject"].is_a?(String) && letter["subject"].squish.length.between?(1, 200) &&
        (letter["printed_on"].blank? || date?(letter["printed_on"]))
    end

    def record!(tax_return, previous:, details:, actor:)
      FIELDS.each do |key, label|
        next if previous[key] == details[key]

        TaxReturnWorkflowEvent.record!(tax_return, actor, "notice_updated", "#{label} changed",
          old_value: label_value(key, previous[key]), new_value: label_value(key, details[key]), metadata: { letter: details })
      end
    end

    def label_value(key, value)
      return "Not entered" if value.blank?
      return LABELS.fetch(value, value) if key == "agency"
      return Date.iso8601(value).strftime("%b %-d, %Y") if key == "printed_on"

      value
    end
  end
end
