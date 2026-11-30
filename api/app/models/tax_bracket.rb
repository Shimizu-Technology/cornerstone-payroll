# frozen_string_literal: true

# Stores a single tax bracket within a filing status config.
# There are typically 7 brackets per filing status (10%, 12%, 22%, 24%, 32%, 35%, 37%).
class TaxBracket < ApplicationRecord
  SCHEDULE_OFFSETS = { "standard" => 0, "step2" => 1000 }.freeze
  WORKSHEET_FIELDS = %w[min_income max_income base_tax rate excess_threshold].freeze

  belongs_to :filing_status_config
  before_save :lock_annual_config
  before_destroy :lock_annual_config
  after_save :invalidate_annual_verification, if: :saved_changes?
  after_destroy :invalidate_annual_verification

  def invalidate_annual_verification
    config = filing_status_config.annual_tax_config
    config.with_lock { config.invalidate_verification! } unless config.destroyed?
  end


  validates :schedule_type, inclusion: { in: SCHEDULE_OFFSETS.keys }
  validate :order_within_schedule
  validates :bracket_order, presence: true,
            numericality: { only_integer: true, greater_than: 0 }
  validates :bracket_order, uniqueness: { scope: :filing_status_config_id }
  validates :min_income, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :max_income, numericality: { greater_than: 0, allow_nil: true }
  validates :rate, presence: true, numericality: { greater_than_or_equal_to: 0, less_than: 1 }

  validates :base_tax, :excess_threshold, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  def schedule_order
    bracket_order - SCHEDULE_OFFSETS.fetch(schedule_type)
  end

  # Calculate per-period thresholds
  def min_income_per_period(periods_per_year)
    (min_income / periods_per_year).round(2)
  end

  def max_income_per_period(periods_per_year)
    return nil if max_income.nil?
    (max_income / periods_per_year).round(2)
  end

  private

  def lock_annual_config
    AnnualTaxConfig.lock.find(filing_status_config.annual_tax_config_id)
  end

  def order_within_schedule
    return unless bracket_order && SCHEDULE_OFFSETS.key?(schedule_type)

    errors.add(:bracket_order, "is outside the schedule's storage range") unless schedule_order.between?(1, 1000)
  end
end
