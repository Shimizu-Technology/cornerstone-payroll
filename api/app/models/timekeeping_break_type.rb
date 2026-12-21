# frozen_string_literal: true

# A break a company offers on the phone clock, kiosk and staff-assisted entry
# (W-B, plan v3). Each type maps onto one of the three break kinds the break
# rows and their compensation check know (TimekeepingBreak::BREAK_TYPES), so
# a company-named "Lunch" or "Dinner" is an unpaid_meal underneath.
#
# Legal guardrail (29 CFR 785.18, 785.19; DOL Fact Sheet 22): breaks of about
# 5-20 minutes are paid work time. Only a meal can be unpaid, with a minimum
# of at least 30 minutes; a break ended before its minimum is paid
# automatically by TimekeepingBreak.evaluate_compensation. The database
# enforces the same rule (tk_break_types_pay_check).
class TimekeepingBreakType < ApplicationRecord
  KINDS = TimekeepingBreak::BREAK_TYPES
  STATUSES = %w[active archived].freeze
  NAME_MAX = 80
  EXPECTED_MINUTES = 1..180
  MINIMUM_UNPAID_MINUTES = 30..180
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

  def minimum_unpaid_meal_seconds
    unpaid? ? minimum_unpaid_minutes * 60 : nil
  end

  private

  def normalize_name
    self.name = name.to_s.squish if name
  end

  # Mirrors tk_break_types_pay_check, so the API says why in words.
  def pay_rule
    if unpaid?
      errors.add(:paid, "must be false for an unpaid meal") if paid != false
      if !minimum_unpaid_minutes.is_a?(Integer) || !MINIMUM_UNPAID_MINUTES.cover?(minimum_unpaid_minutes)
        errors.add(:minimum_unpaid_minutes, "must be 30 to 180 minutes. Federal rules pay any break shorter than 30 minutes.")
      elsif expected_minutes.is_a?(Integer) && expected_minutes < minimum_unpaid_minutes
        errors.add(:expected_minutes, "can't be shorter than the unpaid minimum")
      end
    else
      errors.add(:paid, "must be true. Rest breaks and on-duty meals are paid work time.") unless paid == true
      errors.add(:minimum_unpaid_minutes, "must be blank for a paid break") unless minimum_unpaid_minutes.nil?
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
