# frozen_string_literal: true

module CheckActionReview
  UNSPECIFIED = Object.new.freeze
  BANK_ANSWERS = {
    "requested" => "Lost check — stop payment requested at bank",
    "destroyed_or_never_left" => "Lost check — stop payment not requested because the check was destroyed or never left the office"
  }.freeze

  def self.expected_number(params)
    number = params[:expected_check_number]
    unless params.key?(:expected_check_number) && (number.nil? || number.is_a?(String))
      raise ArgumentError, "Refresh the page and review the check number before trying again"
    end

    number.presence
  end

  def self.reason(params)
    return params[:reason].to_s.strip unless params[:purpose] == "lost_check"

    if expected_number(params).blank?
      raise ArgumentError, "Refresh the page and review the check number before replacing it"
    end

    BANK_ANSWERS.fetch(params[:bank_stop_payment]) do
      raise ArgumentError, "Answer the stop payment question before replacing this check"
    end
  end

  # Call only after the check row is locked and refreshed.
  def self.verify!(check, expected)
    return if expected.equal?(UNSPECIFIED) || expected == check.check_number.presence

    if check.is_a?(PayrollItem) && check.check_number.present? &&
        [ check.reprint_of_check_number, check.replaced_check_number ].compact.include?(expected)
      raise ArgumentError, "This check was already replaced by ##{check.check_number}"
    end

    current = check.check_number.presence
    raise ArgumentError, current ? "The check number changed to ##{current}. Refresh the page and review it again." :
      "This payment no longer has a check number. Refresh the page and review it again."
  end
end
