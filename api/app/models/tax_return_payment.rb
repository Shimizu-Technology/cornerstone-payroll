# frozen_string_literal: true

# One payment staff recorded on a Tax return (p2.57): how much, when, how, a
# receipt or check number and a note. tax_returns.amount_paid_cents stays the
# whole total; TaxReturns::PaymentLedger is the only writer of both.
#
# What was recorded never changes. A mistake is removed with a reason and
# recorded again, and the removed line stays in the list. TaxBillSharingGuards
# enforces the same in PostgreSQL, and refuses a payment on a return whose
# payments belong to its invoice.
class TaxReturnPayment < ApplicationRecord
  include TaxPracticeRecord

  METHODS = %w[cash check card other].freeze
  REQUEST_KEY = /\A[0-9a-f]{32}\z/
  EARLIEST = Date.new(1990, 1, 1)

  belongs_to :tax_client
  belongs_to :tax_return
  belongs_to :recorded_by, class_name: "User"
  belongs_to :removed_by, class_name: "User", optional: true

  attr_readonly :tax_client_id, :tax_return_id, :amount_cents, :received_on, :payment_method, :reference, :note, :request_key,
    :recorded_by_id

  before_validation :normalize_fields, on: :create

  validates :amount_cents, numericality: { only_integer: true, in: 1..TaxReturn::MAX_CENTS }
  validates :payment_method, inclusion: { in: METHODS }
  validates :reference, length: { maximum: 100 }
  validates :note, length: { maximum: 500 }
  validates :request_key, format: { with: REQUEST_KEY }
  validates :removal_reason, length: { maximum: 500 }
  validate { parent_in_same_organization(:tax_return) }
  validate :received_on_is_a_past_day, on: :create

  scope :active, -> { where(removed_at: nil) }
  scope :newest_first, -> { order(received_on: :desc, id: :desc) }

  def removed?
    removed_at.present?
  end

  private

  def normalize_fields
    self.payment_method = payment_method.to_s.strip.downcase.presence
    self.reference = reference.to_s.squish.presence
    self.note = note.to_s.strip.presence
  end

  def received_on_is_a_past_day
    return if received_on&.between?(EARLIEST, PayrollBusinessClock.today)

    errors.add(:received_on, received_on && received_on > EARLIEST ? "can't be in the future" : "must be a date")
  end
end
