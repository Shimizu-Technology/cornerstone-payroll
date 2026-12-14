# frozen_string_literal: true

# One company's phone clock-in location policy (p3.03, #876). No row means
# "off": the phone clock never asks for a location and records none.
class TimekeepingLocationPolicy < ApplicationRecord
  ENFORCEMENTS = %w[off flag require].freeze
  UNAVAILABLE_ACTIONS = %w[block flag].freeze

  belongs_to :company
  belongs_to :updated_by_user, class_name: "User"

  validates :enforcement, inclusion: { in: ENFORCEMENTS }
  validates :unavailable_action, inclusion: { in: UNAVAILABLE_ACTIONS }
  validates :company_id, uniqueness: true

  def self.effective_for(company)
    find_by(company_id: company.id) || new(company: company, enforcement: "off", unavailable_action: "block")
  end

  def off?
    enforcement == "off"
  end
end
