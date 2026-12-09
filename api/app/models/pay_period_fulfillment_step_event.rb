# frozen_string_literal: true

# Append-only history of one pay run fulfillment step. A database trigger
# refuses UPDATE, DELETE and TRUNCATE; the model refuses them too. Every
# document ever attached as proof stays referenced here, so ClientDocument
# retention keeps it after the proof is replaced.
class PayPeriodFulfillmentStepEvent < ApplicationRecord
  EVENT_TYPES = %w[generated assigned status_changed proof_attached proof_replaced completed reopened cancelled].freeze

  belongs_to :company
  belongs_to :pay_period_fulfillment_step, inverse_of: :events
  belongs_to :actor, class_name: "User", optional: true
  belongs_to :client_document, optional: true

  validates :event_type, inclusion: { in: EVENT_TYPES }
  validates :from_status, :to_status, inclusion: { in: PayPeriodFulfillmentStep::STATUSES }, allow_nil: true
  validates :occurred_at, presence: true
  validate :step_matches_company
  validate :client_document_matches_company

  before_destroy :prevent_mutation

  def readonly?
    persisted?
  end

  private

  def prevent_mutation
    raise ActiveRecord::ReadOnlyRecord, "pay_period_fulfillment_step_events are append-only"
  end

  def step_matches_company
    return unless pay_period_fulfillment_step

    errors.add(:pay_period_fulfillment_step, "must belong to the same company") if pay_period_fulfillment_step.company_id != company_id
  end

  def client_document_matches_company
    return unless client_document

    errors.add(:client_document, "must belong to the same company") if client_document.company_id != company_id
  end
end
