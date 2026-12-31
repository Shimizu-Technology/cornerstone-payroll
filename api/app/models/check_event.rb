# frozen_string_literal: true

class CheckEvent < ApplicationRecord
  include CompanyFromParent
  belongs_to :payroll_item
  inherit_company_from :payroll_item
  belongs_to :user, optional: true
  has_many :aire_payroll_entry_acknowledgements, dependent: :restrict_with_error

  # `replaced` covers the "void + cut new check at corrected amount" flow used
  # when the original check was uncashed (operator has it in hand or it was
  # never given out). The void of the old check # is logged separately as a
  # `voided` event for backwards compatibility with existing reports.
  VALID_EVENT_TYPES = %w[assigned prepared printed delivered voided reprinted batch_downloaded replaced renumbered number_released].freeze
  DELIVERY_EVIDENCE_TYPES = %w[hand_delivery mail courier other].freeze
  PRINTED_OR_ISSUED = %w[printed issued delivered].freeze
  REPRINTED_OR_REPLACED = %w[reprinted replaced].freeze

  validates :event_type, inclusion: { in: VALID_EVENT_TYPES }
  validates :check_number, presence: true
  validates :effective_on, presence: true
  validates :evidence_type, inclusion: { in: DELIVERY_EVIDENCE_TYPES }, allow_nil: true
  validate :financial_source_payment_ready
  validate :effective_date_is_not_in_the_future
  validate :user_belongs_to_payroll_organization

  validate :valid_number_release, if: -> { event_type == "number_released" }

  before_validation :default_effective_on
  before_create :guard_pending_payment_resolution
  before_update :prevent_mutation

  def guard_pending_payment_resolution
    return unless event_type.in?(%w[voided replaced renumbered delivered])

    PayrollItem.where(id: payroll_item_id).lock.pluck(:id)
    return unless (message = TimeTracking::PaymentCancellationBridge.resolution_blocker_for(payroll_item))

    errors.add(:base, message)
    raise ActiveRecord::RecordInvalid, self
  end
  before_destroy :prevent_mutation

  scope :for_check,   ->(number) { where(check_number: number) }
  scope :assignments, -> { where(event_type: "assigned") }
  scope :prints,      -> { where(event_type: "printed") }
  scope :deliveries,  -> { where(event_type: "delivered") }
  scope :voids,       -> { where(event_type: "voided") }
  scope :reprints,    -> { where(event_type: "reprinted") }
  scope :replacements, -> { where(event_type: "replaced") }
  scope :renumberings, -> { where(event_type: "renumbered") }

  after_create :record_aire_entry_lifecycle
  after_create_commit :dispatch_aire_entry_lifecycle
  after_create_commit :dispatch_aire_manual_allocations

  # Existing delivery proof does not authorize another instrument operation.
  def historical_delivery_evidence_valid?
    persisted? && event_type == "delivered" && check_number.present? && effective_on.present? && effective_on <= PayrollBusinessClock.today &&
      (evidence_type.nil? || DELIVERY_EVIDENCE_TYPES.include?(evidence_type)) && payroll_item &&
      (user.nil? || user.organization_id == payroll_item.company.organization_id)
  end

  private

  def valid_number_release
    return errors.add(:payroll_item, "is required") unless payroll_item

    CheckWriteLock.require_held!(company_id: payroll_item.company_id, pay_period_id: payroll_item.pay_period_id)
    if user.nil? || !(payroll_item.pay_period.voided? || payroll_item.payroll_reversed_at.present?) || payroll_item.check_number.present?
      errors.add(:base, "A number can be released only from a retired paycheck with no current number and a recorded confirmer")
    end
    if payroll_item.check_events.where(event_type: PRINTED_OR_ISSUED + REPRINTED_OR_REPLACED).exists?
      errors.add(:base, "A paycheck that was printed, issued, reprinted, or replaced keeps its number")
    end
    return errors.add(:details, "must describe the release") unless details.is_a?(Hash)

    void_id = details["void_event_id"].to_s
    voids = payroll_item.check_events.where(event_type: "voided", check_number:)
    unless void_id.match?(/\A[1-9]\d*\z/) && voids.where("check_events.id::text = ?", void_id).exists?
      errors.add(:base, "A release must name the void event for this check number")
    end
    if CheckNumberReleaseHistory.releases.where(payroll_item_id:).where("details ->> 'void_event_id' = ?", void_id).exists?
      errors.add(:base, "This void event already has a number release")
    end
    unless details["confirmation"] == CheckNumberReleaseHistory::CONFIRMATION && details["reviewed"].is_a?(Hash)
      errors.add(:base, "Record the confirmation and what was reviewed")
    end
  end

  def financial_source_payment_ready
    return unless event_type.in?(%w[prepared printed delivered reprinted batch_downloaded]) && payroll_item
    payroll_item.ensure_financial_source_payment_ready!
  rescue ArgumentError => e
    errors.add(:base, e.message)
  end

  def default_effective_on
    self.effective_on ||= PayrollBusinessClock.today
  end

  def prevent_mutation
    errors.add(:base, "Check event history is append-only")
    raise ActiveRecord::RecordInvalid, self
  end

  def effective_date_is_not_in_the_future
    errors.add(:effective_on, "cannot be in the future") if effective_on.present? && effective_on > PayrollBusinessClock.today
  end

  def user_belongs_to_payroll_organization
    return if user.blank? || payroll_item.blank?
    return if user.organization_id == payroll_item.company.organization_id

    errors.add(:user, "must belong to the payroll company's organization")
  end

  def record_aire_entry_lifecycle
    if payment_cancellation?
      TimeTracking::PaymentCancellationBridge.record_manual_intents!(self)
    end
    status = aire_entry_lifecycle_status
    return unless status

    @aire_entry_acknowledgement_ids = AirePayrollEntryAcknowledgement
      .record_for_check_event!(check_event: self, status: status)
      .map(&:id)
  end

  def dispatch_aire_entry_lifecycle
    return if @aire_entry_acknowledgement_ids.blank?

    AirePayrollEntryAcknowledgement.dispatch_pending!(ids: @aire_entry_acknowledgement_ids)
  end

  def dispatch_aire_manual_allocations
    return unless event_type == "delivered" || payment_cancellation? || (event_type == "voided" && payroll_item.voided?)

    payroll_item.time_tracking_manual_allocations.where.not(status: "voided").find_each do |allocation|
      AireManualAllocationSyncJob.perform_later(allocation.id)
    end
  end

  def payment_cancellation?
    event_type == "voided" && details["payment_delivery_change"] == true && details["original_check_cancelled"] == true
  end

  public :payment_cancellation?

  def aire_entry_lifecycle_status
    return "payment_prepared" if %w[prepared printed].include?(event_type)
    return "payment_issued" if event_type == "delivered"
    if event_type == "voided" && details["payment_delivery_change"] == true && details["original_check_cancelled"] == true
      # Cancel only this physical payment. The payroll item and the earlier
      # committed-payroll acknowledgement remain valid and payable.
      return "payment_cancelled"
    end
    return nil if event_type == "voided" && details["payroll_obligation_retained"] == true
    return "payment_voided" if event_type == "voided" && payroll_item.voided?
    return "payment_issued" if event_type == "voided" && payroll_item.check_status == "delivered"
    "payment_prepared" if event_type == "voided" && %w[prepared printed].include?(payroll_item.check_status)
  end
end
