# frozen_string_literal: true

# One bulk W-4 invite (onboarding spec v6 §4): at most 50 people, on-file
# addresses only, one running batch per company. OnboardingForms::Batch writes
# it; OnboardingFormBatchJob works through its sends.
class OnboardingFormBatch < ApplicationRecord
  MAX_SIZE = 50
  STATUSES = %w[running finished cancelled].freeze
  # MVP-1 sends W-4 batches only; 'w9' is allowed now so MVP-2 needs no migration.
  FORM_KINDS = %w[w4 w9].freeze

  belongs_to :company
  belongs_to :started_by, class_name: "User"
  belongs_to :cancelled_by, class_name: "User", optional: true
  has_many :sends, class_name: "OnboardingFormSend", inverse_of: :batch, dependent: :restrict_with_error

  validates :status, inclusion: { in: STATUSES }
  validates :form_kind, inclusion: { in: FORM_KINDS }
  validates :selected_count, numericality: { only_integer: true, in: 1..MAX_SIZE }

  def running? = status == "running"
  def cancelled? = status == "cancelled"
end
