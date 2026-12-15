# frozen_string_literal: true

# A kiosk countdown the server knows about (spec 8.1 M8, 8.10): the notice
# sent when it starts, or the commit or failure report when no notice
# arrived. Nothing on a timecard changes. Its outcome is written once.
class TimekeepingKioskActionIntent < ApplicationRecord
  ACTION_KINDS = %w[clock_in clock_out break_start break_end break_end_clock_out].freeze
  CREATED_BY = %w[notice commit failure_report].freeze
  OUTCOMES = %w[committed canceled dropped refused unresolved].freeze
  CANCEL_REASONS = %w[canceled slept closed_mid_count].freeze
  # Unresolved, dropped, or refused with nobody at the tablet: the worker
  # didn't see it fail, so it's listed for the manager and told at sign-in.
  PROBLEM_SQL = "(outcome IN ('unresolved', 'dropped') OR (outcome = 'refused' AND outcome_attended = false))"

  belongs_to :company
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice"
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession"
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :clock_action, class_name: "TimekeepingClockAction", optional: true
  has_one :review, class_name: "TimekeepingKioskActionIntentReview", foreign_key: :intent_id, inverse_of: :intent,
    dependent: :restrict_with_error
  has_one :leaving_report, class_name: "TimekeepingKioskLeavingReport", foreign_key: :intent_id, inverse_of: :intent,
    dependent: :restrict_with_error

  scope :problems, -> { where(PROBLEM_SQL) }
  scope :open_outcome, -> { where(outcome: nil) }
  scope :reviewed, -> { where(review_exists) }
  scope :unreviewed, -> { where.not(review_exists) }

  validates :action_kind, inclusion: { in: ACTION_KINDS }
  validates :created_by, inclusion: { in: CREATED_BY }
  validates :outcome, inclusion: { in: OUTCOMES }, allow_nil: true
  validates :action_key, :received_at, :commit_due_at, :grant_expires_at, presence: true

  def self.review_exists
    TimekeepingKioskActionIntentReview
      .where("timekeeping_kiosk_action_intent_reviews.company_id = timekeeping_kiosk_action_intents.company_id")
      .where("timekeeping_kiosk_action_intent_reviews.intent_id = timekeeping_kiosk_action_intents.id")
      .arel.exists
  end

  def problem?
    %w[unresolved dropped].include?(outcome) || (outcome == "refused" && outcome_attended == false)
  end
end
