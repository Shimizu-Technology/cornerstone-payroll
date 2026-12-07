# frozen_string_literal: true

# The operator-set cutoff for one pay period (p3.06, #879). There is no row
# until an operator first locks, moves or resets it; until then the pay
# schedule's policy cutoff applies. notice_version counts operator changes,
# so each change is a new notice that workers and managers acknowledge again.
class TimekeepingCutoff < ApplicationRecord
  SOURCES = %w[policy override].freeze

  belongs_to :company
  belongs_to :pay_period
  has_many :events, class_name: "TimekeepingCutoffEvent", inverse_of: :timekeeping_cutoff

  validates :cutoff_source, inclusion: { in: SOURCES }
  validates :override_cutoff_at, presence: true, if: :override?
  validates :override_cutoff_at, absence: true, unless: :override?
  validates :notice_version, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :pay_period_belongs_to_company

  before_destroy { throw(:abort) }

  def override?
    cutoff_source == "override"
  end

  private

  def pay_period_belongs_to_company
    errors.add(:pay_period, "must belong to the same company") if pay_period && pay_period.company_id != company_id
  end
end
