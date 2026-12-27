# frozen_string_literal: true

# The tax number step of a W-9 signed in the employee app (piece 3b): every
# rule W9PayloadBuilder has for the number, in the order it checks them, each
# with a plain reason. It reads the same rules (W9Digital's TIN types,
# W9Digital.allowed_tin_types, W9TinFingerprint.tin_problem), so the step and
# the final check can't disagree; a spec walks both over one table.
#
# Nothing is stored, logged or returned about the number itself: a problem
# names the rule that failed, never the digits.
module W9TinCheck
  Problem = Data.define(:code, :message)

  REASONS = {
    "classification_missing" => "Go back to the first step and choose a tax classification on line 3a. It decides which kinds of number you can use.",
    "tin_type_missing" => "Choose which kind of number you have.",
    "tin_type_not_for_business" => "The tax classification you chose on line 3a is a business, so it needs an EIN. If you're waiting for one, choose Applied For.",
    "applied_for_with_number" => "You chose Applied For, so leave the number blank. If you have your number now, choose its kind instead.",
    "tin_blank" => "Enter your number. If you've applied for one and are waiting, choose Applied For.",
    "not_nine_digits" => "Enter all 9 digits. Use numbers only; dashes and spaces are fine.",
    "ssn_area_zero" => "A Social Security number never starts with 000. Check the first three digits.",
    "ssn_area_666" => "A Social Security number never starts with 666. Check the first three digits.",
    "ssn_area_nine" => "A Social Security number never starts with 9. A number that starts with 9 may be an ITIN: if so, choose ITIN.",
    "ssn_group_zero" => "The 4th and 5th digits of a Social Security number are never 00. Check them.",
    "ssn_serial_zero" => "The last four digits of a Social Security number are never 0000. Check them.",
    "ssn_looks_like_itin" => "This number has the shape of an ITIN, not a Social Security number. If it's an ITIN, choose ITIN.",
    "itin_first_digit" => "An ITIN always starts with 9. A number that doesn't may be a Social Security number: if so, choose Social Security number.",
    "itin_group" => "The 4th and 5th digits of an ITIN are 50 to 65, 70 to 88, 90 to 92, or 94 to 99. Check them.",
    "itin_serial_zero" => "The last four digits of an ITIN are never 0000. Check them.",
    "ein_prefix_zero" => "An EIN never starts with 00. Check the first two digits.",
    "ein_suffix_zero" => "The last seven digits of an EIN are never all zeros. Check them."
  }.freeze

  # The fields a W9PayloadBuilder::Invalid names when the number is the problem.
  FIELDS = %i[tin tin_type].freeze

  module_function

  # The first problem, or nil when W9PayloadBuilder would accept this number.
  def problem(tin_type:, tin:, classification:, demo: false)
    code = problem_code(tin_type.to_s.strip.downcase, tin.to_s.strip, classification.to_s.strip, demo)
    code && Problem.new(code: "w9_#{code}", message: REASONS.fetch(code))
  end

  def problem_code(tin_type, tin, classification, demo)
    return "classification_missing" unless W9Digital::TAX_CLASSIFICATIONS.include?(classification)
    return "tin_type_missing" unless W9Digital::TIN_TYPES.include?(tin_type)
    return "tin_type_not_for_business" unless W9Digital.allowed_tin_types(classification).include?(tin_type)

    if tin_type == "applied_for"
      return tin.present? ? "applied_for_with_number" : nil
    end
    return "tin_blank" if tin.blank?

    W9TinFingerprint.tin_problem(tin_type, tin, demo: demo)&.to_s
  end
  private_class_method :problem_code
end
