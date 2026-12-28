# frozen_string_literal: true

# A break a company offers on the phone clock, kiosk and staff-assisted entry
# (W-B, plan v3). Each type maps onto one of the three break kinds the break
# rows and their compensation check know (TimekeepingBreak::BREAK_TYPES), so
# a company-named "Lunch" or "Dinner" is an unpaid_meal underneath.
#
# Only a meal (unpaid_meal) can be unpaid; rest breaks and on-duty meals are
# always paid. A completed lunch the worker was relieved for is unpaid
# whatever its length (TimekeepingBreak.evaluate_compensation). The database
# enforces the same rule (tk_break_types_pay_check).
#
# minimum_unpaid_minutes is a legacy column: until Dec 26, 2026 a lunch type
# had an unpaid minimum of 30 to 180 minutes. Nothing reads it now. It is
# written as 0 for a lunch and blank for a paid break, so code from before
# that day, still running during a deploy, can start a break of a new type.
class TimekeepingBreakType < ApplicationRecord
  KINDS = TimekeepingBreak::BREAK_TYPES
  STATUSES = %w[active archived].freeze
  NAME_MAX = 80
  EXPECTED_MINUTES = 1..180
  MAX_ACTIVE = 10
  BUILT_IN_NAMES = {
    "unpaid_meal" => "Lunch",
    "paid_rest" => "Short break",
    "on_duty_meal" => "On-duty meal"
  }.freeze

  belongs_to :company
  belongs_to :created_by_user, class_name: "User"
  belongs_to :updated_by_user, class_name: "User", optional: true
  belongs_to :archived_by_user, class_name: "User", optional: true

  scope :active, -> { where(status: "active") }
  scope :ordered, -> { order(:sort_order, :id) }

  before_validation :normalize_name
  before_validation :set_legacy_minimum

  validates :name, presence: true, length: { maximum: NAME_MAX }
  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :built_in_key, inclusion: { in: KINDS }, allow_nil: true
  validates :expected_minutes, numericality: { only_integer: true, in: EXPECTED_MINUTES }
  validates :sort_order, numericality: { only_integer: true, in: 0..1000 }
  validate :pay_rule
  validate :built_in_matches_kind
  validate :archival_fields

  def active?
    status == "active"
  end

  def unpaid?
    kind == "unpaid_meal"
  end

  private

  def normalize_name
    self.name = name.to_s.squish if name
  end

  def set_legacy_minimum
    self.minimum_unpaid_minutes = unpaid? ? 0 : nil
  end

  # Mirrors tk_break_types_pay_check, so the API says why in words.
  def pay_rule
    if unpaid?
      errors.add(:paid, "must be false for an unpaid meal") if paid != false
    else
      errors.add(:paid, "must be true. Rest breaks and on-duty meals are paid work time.") unless paid == true
    end
  end

  def built_in_matches_kind
    errors.add(:built_in_key, "must match the break kind") if built_in_key && built_in_key != kind
  end

  def archival_fields
    if active?
      errors.add(:archived_at, "must be blank while active") if archived_at
    elsif archived_at.nil? || archived_by_user_id.nil?
      errors.add(:archived_at, "needs who archived it and when")
    end
  end
end
