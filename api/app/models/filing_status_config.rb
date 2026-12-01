# frozen_string_literal: true

# Stores standard deduction for a specific filing status within a tax year.
class FilingStatusConfig < ApplicationRecord
  FILING_STATUSES = %w[single married head_of_household].freeze
  ALIASES = {
    "married_separate" => "single",
    "single_or_married_filing_separately" => "single",
    "married_filing_jointly" => "married"
  }.freeze

  belongs_to :annual_tax_config
  before_save :lock_annual_config
  before_destroy :lock_annual_config, prepend: true
  after_save :invalidate_annual_verification, if: :saved_changes?
  after_destroy :invalidate_annual_verification

  def invalidate_annual_verification
    config = annual_tax_config
    config.with_lock { config.invalidate_verification! } unless config.destroyed?
  end

  has_many :tax_brackets, -> { where(schedule_type: "standard").order(:bracket_order) },
           inverse_of: :filing_status_config, dependent: :destroy
  has_many :step2_tax_brackets, -> { where(schedule_type: "step2").order(:bracket_order) },
           class_name: "TaxBracket", inverse_of: :filing_status_config, dependent: :destroy

  def withholding_brackets(schedule)
    { "standard" => tax_brackets, "step2" => step2_tax_brackets }.fetch(schedule)
  end

  def replace_schedule!(schedule, rows)
    association = withholding_brackets(schedule)
    association.destroy_all
    rows.each_with_index do |row, index|
      association.create!(row.slice(*TaxBracket::WORKSHEET_FIELDS).merge(
        bracket_order: TaxBracket::SCHEDULE_OFFSETS.fetch(schedule) + index + 1
      ))
    end
  end

  validates :filing_status, presence: true, inclusion: { in: FILING_STATUSES }
  validates :filing_status, uniqueness: { scope: :annual_tax_config_id }
  validates :standard_deduction, presence: true, numericality: { greater_than_or_equal_to: 0 }

  def self.normalize(value)
    normalized = value.to_s.strip
    ALIASES.fetch(normalized, normalized)
  end

  # Calculate per-period standard deduction
  def standard_deduction_per_period(periods_per_year)
    (standard_deduction / periods_per_year).round(2)
  end

  # Get all brackets for this filing status
  def brackets_array
    tax_brackets.map do |b|
      {
        min_income: b.min_income,
        max_income: b.max_income,
        rate: b.rate
      }
    end
  end

  private

  def lock_annual_config
    AnnualTaxConfig.lock.find(annual_tax_config_id)
  end
end
