# frozen_string_literal: true

# One company's phone clock-in location policy (p3.03, #876). No row means
# "off": the phone clock never asks for a location and records none.
class TimekeepingLocationPolicy < ApplicationRecord
  ENFORCEMENTS = %w[off flag require].freeze
  UNAVAILABLE_ACTIONS = %w[block flag].freeze
  # How far the phone's reported accuracy may widen a site's radius.
  DEFAULT_ACCURACY_ALLOWANCE_METERS = 100
  MAX_ACCURACY_ALLOWANCE_METERS = 250

  belongs_to :company
  belongs_to :updated_by_user, class_name: "User"

  validates :enforcement, inclusion: { in: ENFORCEMENTS }
  validates :unavailable_action, inclusion: { in: UNAVAILABLE_ACTIONS }
  validates :company_id, uniqueness: true
  validates :accuracy_allowance_meters,
    numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_ACCURACY_ALLOWANCE_METERS }

  def self.effective_for(company)
    find_by(company_id: company.id) || new(company: company, enforcement: "off", unavailable_action: "block",
      accuracy_allowance_meters: DEFAULT_ACCURACY_ALLOWANCE_METERS)
  end

  def off?
    enforcement == "off"
  end
end
