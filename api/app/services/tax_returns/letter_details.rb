# frozen_string_literal: true

module TaxReturns
  module LetterDetails
    AGENCIES = { "guam_drt" => "guam", "irs" => "federal", "ssa" => "federal", "other" => "other", "both" => "both" }.freeze
    LABELS = { "guam_drt" => "DRT", "irs" => "IRS", "ssa" => "Social Security", "other" => "Other agency", "both" => "DRT and IRS" }.freeze
    FIELDS = { "letter_subject" => "What the letter is about", "letter_printed_on" => "Date on the letter", "letter_agency" => "Agency" }.freeze
    DATE_MESSAGE = "Enter a date with a year from 1990 to 2100."

    module_function

    def read(tax_return)
      { "agency" => tax_return.letter_agency || AGENCIES.key(tax_return.jurisdiction) || "other",
        "subject" => tax_return.display_form_type, "printed_on" => tax_return.letter_printed_on&.iso8601 }
    end

    def date?(value)
      value = value.iso8601 if value.is_a?(Date)
      value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/) && Date.iso8601(value).year.between?(1990, 2100)
    rescue Date::Error
      false
    end

    def attributes(letter)
      letter.to_h.transform_keys { |key| "letter_#{key}" }.slice(*FIELDS.keys)
    end

    def record_history(tax_return, actor:, changes:)
      FIELDS.filter_map do |field, label|
        next unless changes.key?(field)

        previous, current = changes.fetch(field)
        TaxReturnWorkflowEvent.record!(tax_return, actor, "notice_updated", "#{label} changed",
          old_value: label_value(field, previous), new_value: label_value(field, current), metadata: { changed_fields: [ field ] })
      end
    end

    def label_value(key, value)
      return "Not entered" if value.blank?
      return LABELS.fetch(value, value) if key == "letter_agency"
      return value.strftime("%b %-d, %Y") if key == "letter_printed_on"

      value
    end
  end
end
