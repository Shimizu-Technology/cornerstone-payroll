# frozen_string_literal: true

class EmployeeWithholdingLetter < ApplicationRecord
  AGENCIES = %w[irs drt].freeze
  TYPES = %w[lock_in modification release].freeze
  FILING_STATUSES = %w[single married married_separate head_of_household].freeze
  MONEY_FIELDS = %i[w4_dependent_credit w4_step4a_other_income w4_step4b_deductions additional_withholding].freeze
  ADJUSTMENT_FIELDS = [ :w4_step2_multiple_jobs, *MONEY_FIELDS ].freeze
  REFERENCE_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9 .\/_-]{0,59}\z/

  belongs_to :company
  belongs_to :employee
  belongs_to :recorded_by, class_name: "User"
  belongs_to :corrects_letter, class_name: name, optional: true

  validates :agency, inclusion: { in: AGENCIES }
  validates :letter_type, inclusion: { in: TYPES }
  validates :letter_date, :received_on, :effective_on, presence: true
  validates :filing_status, inclusion: { in: FILING_STATUSES }, unless: :release?
  validate do
    errors.add(:reference, "must be a short agency reference without a Social Security number") if
      !REFERENCE_PATTERN.match?(reference.to_s) || reference.to_s.count("0-9") >= 9
  end

  before_update { throw :abort }
  before_destroy { throw :abort }

  def release?
    letter_type == "release"
  end

  def election_values
    EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.merge(
      withholding_exempt: false, exempt_tax_year: nil, nonresident_alien: false,
      filing_status: filing_status || "single"
    ).merge(adjustments.to_h.symbolize_keys.slice(*ADJUSTMENT_FIELDS))
  end
end
