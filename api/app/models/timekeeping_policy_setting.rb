# frozen_string_literal: true

# A company's timekeeping policy (p1.08 B5, defaults-policy-research-memo 3).
# Companies without a row read the defaults through
# Timekeeping::PolicySettings.for. The 30-minute meal floor and the meal
# relief question still apply when a company chooses a longer minimum.
class TimekeepingPolicySetting < ApplicationRecord
  LONG_BREAK_PAY_POLICIES = %w[paid_until_reviewed unpaid_until_reviewed].freeze
  # unpaid_until_reviewed waits for the long-break correction follow-up
  # (memo 2.3, 2.4): the kiosk meal question past the limit and five
  # ShiftReview changes. The database allows it; the model never does.
  ENABLED_LONG_BREAK_PAY_POLICIES = %w[paid_until_reviewed].freeze
  UNPAID_UNTIL_REVIEWED_UNAVAILABLE =
    "Unpaid until reviewed isn't available yet. It needs the long-break correction update (the kiosk meal question " \
    "for long breaks and the manager's correction of a long unpaid meal) before it can be turned on. " \
    "Long breaks stay paid until a manager reviews them."
  MEAL_PAY_REPORTING_MODES = %w[separate combined].freeze
  BOUNDS = {
    "rest_break_minutes" => 1..60,
    "minimum_unpaid_meal_minutes" => 30..180,
    "long_meal_threshold_minutes" => 60..180,
    "long_rest_threshold_minutes" => 20..60,
    "stale_shift_hours" => 13..24,
    "stale_shift_post_schedule_hours" => 1..8,
    "unscheduled_long_shift_hours" => 8..23,
    "late_delivery_review_seconds" => 60..600
  }.freeze
  DEFAULTS = {
    "rest_break_minutes" => 15,
    "minimum_unpaid_meal_minutes" => 30,
    "long_break_pay_policy" => "paid_until_reviewed",
    "long_meal_threshold_minutes" => 90,
    "long_rest_threshold_minutes" => 30,
    "stale_shift_hours" => 14,
    "stale_shift_post_schedule_hours" => 3,
    "unscheduled_long_shift_hours" => 12,
    "late_delivery_review_seconds" => 120,
    "meal_pay_reporting_mode" => "separate",
    # Off: a lunch of at least its minimum counts as unpaid with no question
    # (company policy), and the worker can still report working through it.
    "meal_relief_question" => false
  }.freeze
  SETTING_FIELDS = DEFAULTS.keys.freeze
  # Not in SETTING_FIELDS on purpose: only Timekeeping::CutoffMode changes it,
  # for organization admins with a fresh step-up.
  TIME_CUTOFF_OFF = "off"
  TIME_CUTOFF_MODES = [ TIME_CUTOFF_OFF, "remind", "lock" ].freeze
  WORDING_NOTE_MAX = 500

  belongs_to :company
  belongs_to :updated_by_user, class_name: "User", optional: true
  belongs_to :kiosk_wording_approved_by_user, class_name: "User", optional: true

  validates :long_break_pay_policy, inclusion: { in: LONG_BREAK_PAY_POLICIES }
  validates :time_cutoff_mode, inclusion: { in: TIME_CUTOFF_MODES }
  validates :meal_pay_reporting_mode, inclusion: { in: MEAL_PAY_REPORTING_MODES }
  validates :meal_relief_question, inclusion: { in: [ true, false ] }
  BOUNDS.each do |field, range|
    validates field, numericality: { only_integer: true, in: range }
  end
  validates :rest_break_minutes, comparison: { less_than_or_equal_to: :long_rest_threshold_minutes },
    if: -> { rest_break_minutes && long_rest_threshold_minutes }
  validates :minimum_unpaid_meal_minutes, comparison: { less_than_or_equal_to: :long_meal_threshold_minutes },
    if: -> { minimum_unpaid_meal_minutes && long_meal_threshold_minutes }
  validates :kiosk_wording_approval_note, length: { maximum: WORDING_NOTE_MAX }
  validates :version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validate :long_break_pay_policy_enabled, if: -> { new_record? || will_save_change_to_long_break_pay_policy? }
  validate :unscheduled_below_stale
  validate :wording_approval_complete

  # An approval is on record, for whichever wording revision it names.
  # Whether it covers the current wording is Timekeeping::PolicySettings'
  # question.
  def kiosk_wording_approved?
    kiosk_wording_approved_at.present?
  end

  private

  def long_break_pay_policy_enabled
    return unless LONG_BREAK_PAY_POLICIES.include?(long_break_pay_policy)
    return if ENABLED_LONG_BREAK_PAY_POLICIES.include?(long_break_pay_policy)

    errors.add(:long_break_pay_policy, UNPAID_UNTIL_REVIEWED_UNAVAILABLE)
  end

  # At or above the stale-shift limit the worker is already asked, so the
  # manager-only review would never fire (memo 3.3).
  def unscheduled_below_stale
    return unless unscheduled_long_shift_hours.is_a?(Integer) && stale_shift_hours.is_a?(Integer)
    return if unscheduled_long_shift_hours < stale_shift_hours

    errors.add(:unscheduled_long_shift_hours, "must be less than the stale-shift hours")
  end

  # When, who and which wording revision are recorded together or not at all.
  def wording_approval_complete
    parts = [ kiosk_wording_approved_at, kiosk_wording_approved_by_user_id, kiosk_wording_approved_revision ]
    return if parts.all?(&:nil?)

    if parts.any?(&:nil?)
      errors.add(:kiosk_wording_approved_at, "needs who approved, when and which wording revision")
    elsif kiosk_wording_approved_revision.strip.empty?
      errors.add(:kiosk_wording_approved_revision, "can't be blank")
    end
  end
end
