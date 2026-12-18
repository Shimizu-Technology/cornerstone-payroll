# frozen_string_literal: true

# What a page sends back for the standalone checks it acts on
# (ReviewedCheckState): the number it showed and the saved version.
module ReviewedCheckStateHelpers
  # Member routes: expected_check_number and expected_version.
  def reviewed_check_params(check)
    check = check.reload
    { expected_check_number: check.check_number.to_s, expected_version: check.review_version }
  end

  # A check-number worksheet row for a standalone check: the number the
  # worksheet showed and its saved version, beside the proposed number.
  def reviewed_worksheet_row(check)
    check = check.reload
    { expected_check_number: check.check_number.to_s, expected_version: check.review_version }
  end

  # Batch routes: { reviewed: [{ id, check_number, version }] }.
  def reviewed_check_entries(*checks)
    { reviewed: checks.flatten.map { |check| check.reload && { id: check.id, check_number: check.check_number.to_s, version: check.review_version } } }
  end
end

RSpec.configure do |config|
  config.include ReviewedCheckStateHelpers
end
