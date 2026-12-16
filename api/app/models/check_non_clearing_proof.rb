# frozen_string_literal: true

# Positive proof that a legacy AIRE paper check cannot clear, recorded before
# its replacement is released or its payroll obligation is released by a
# whole-payroll void while the prior timekeeping service is detached (p5.04,
# #901). A bare recovered check is never enough: remote deposit capture may
# already be in flight, so every kind is a bank's confirmation (or, for a
# Positive Pay void, the bank's void plus the payer's destruction).
#
# Append-only. The database checks the paired columns and, on insert, the
# instrument itself (db/migrate/support/check_non_clearing_proof_guards.rb);
# updates, deletes and truncation are refused. A stop payment is renewed by a
# new row naming its prior proof, never by changing one.
class CheckNonClearingProof < ApplicationRecord
  SOURCE_SYSTEM = "aire"
  REISSUE = "detached_check_reissue"
  WHOLE_PAYROLL_VOID = "detached_whole_payroll_void"
  RENEWAL = "stop_payment_renewal"
  OPERATION_KINDS = [ REISSUE, WHOLE_PAYROLL_VOID, RENEWAL ].freeze
  RETIREMENT_KINDS = [ REISSUE, WHOLE_PAYROLL_VOID ].freeze
  # proof_kind => the pending-presentment dispositions it may carry.
  PROOF_DISPOSITIONS = {
    "bank_stop_payment_confirmed" => %w[
      none_confirmed_by_bank presentment_blocked_by_stop_payment presentment_returned_unpaid_and_blocked
    ],
    "bank_dishonored_and_stop_placed" => %w[presentment_returned_unpaid_and_blocked],
    "bank_stale_dated_non_honorable" => %w[none_confirmed_by_bank presentment_rejected_stale_dated],
    "payer_destroyed_and_bank_positive_pay_voided" => %w[none_confirmed_by_bank presentment_blocked_by_positive_pay_void]
  }.freeze
  PROOF_KINDS = PROOF_DISPOSITIONS.keys.freeze
  STOP_PAYMENT_KINDS = %w[bank_stop_payment_confirmed bank_dishonored_and_stop_placed].freeze
  STALE_DATED = "bank_stale_dated_non_honorable"
  DESTRUCTION = "payer_destroyed_and_bank_positive_pay_voided"
  STALE_AFTER_DAYS = 180
  REFERENCE_LIMIT = 255
  IDEMPOTENCY_KEY_LIMIT = 100
  REASON_MINIMUM = 10

  belongs_to :company
  belongs_to :pay_period
  belongs_to :payroll_item
  belongs_to :external_workforce_snapshot
  belongs_to :confirmed_by_user, class_name: "User"
  belongs_to :prior_proof, class_name: "CheckNonClearingProof", optional: true

  validates :source_system, inclusion: { in: [ SOURCE_SYSTEM ] }
  validates :operation_kind, inclusion: { in: OPERATION_KINDS }
  validates :proof_kind, inclusion: { in: PROOF_KINDS }
  validates :original_check_number, :normalized_check_number, :confirmed_on, :reason, :idempotency_key, presence: true
  validates :evidence_reference, presence: true, length: { maximum: REFERENCE_LIMIT }
  validates :destruction_attestation_reference, length: { maximum: REFERENCE_LIMIT }
  validates :idempotency_key, length: { maximum: IDEMPOTENCY_KEY_LIMIT }
  validates :request_digest, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :original_amount_cents, numericality: { only_integer: true, greater_than: 0 }
  validate :paired_columns
  validate :normalized_identity
  validate :result_payload_shape

  before_create :require_check_write_lock
  before_update :refuse_change
  before_destroy :refuse_change

  scope :retirements, -> { where(operation_kind: RETIREMENT_KINDS) }

  # Proof retiring this paycheck's instrument with the check number's identity.
  def self.retiring(item, check_number)
    identity = CheckNumberIdentity.normalize(check_number)
    return none unless identity

    retirements.where(company_id: item.company_id, payroll_item_id: item.id, normalized_check_number: identity)
  end

  # The latest stop-payment expiry in this proof's renewal chain: its own and
  # every renewal appended after it for the same instrument.
  def effective_stop_payment_expires_on
    renewals = self.class.where(company_id: company_id, payroll_item_id: payroll_item_id,
      normalized_check_number: normalized_check_number, original_amount_cents: original_amount_cents, operation_kind: RENEWAL)
      .where("id > ?", id)
    [ stop_payment_expires_on, *renewals.pluck(:stop_payment_expires_on) ].compact.max
  end

  # Whether this proof still blocks presentment on the given Guam business
  # date. A stop payment that has lapsed no longer proves anything.
  def active_on?(date)
    return true unless STOP_PAYMENT_KINDS.include?(proof_kind)

    (expires = effective_stop_payment_expires_on).present? && expires >= date
  end

  def readonly?
    persisted? || super
  end

  private

  def paired_columns
    unless PROOF_DISPOSITIONS.fetch(proof_kind, []).include?(pending_presentment_disposition)
      errors.add(:pending_presentment_disposition, "does not match the proof kind")
    end
    if proof_kind == DESTRUCTION
      errors.add(:destruction_attestation_reference, "is required for a Positive Pay void") if destruction_attestation_reference.to_s.strip.empty?
    elsif !destruction_attestation_reference.nil?
      errors.add(:destruction_attestation_reference, "is recorded only for a Positive Pay void")
    end
    errors.add(:stop_payment_expires_on, "is required for a stop payment") if STOP_PAYMENT_KINDS.include?(proof_kind) && stop_payment_expires_on.nil?
    if stop_payment_expires_on && confirmed_on && stop_payment_expires_on < confirmed_on
      errors.add(:stop_payment_expires_on, "cannot be before the confirmation date")
    end
    errors.add(:reason, "must be at least #{REASON_MINIMUM} characters") if reason.to_s.strip.length < REASON_MINIMUM
    errors.add(:prior_proof, "is required only for a stop-payment renewal") unless (operation_kind == RENEWAL) == prior_proof_id.present?
    unless (operation_kind == REISSUE) == replacement_check_number.to_s.strip.present?
      errors.add(:replacement_check_number, "is recorded only for a reissue")
    end
  end

  def normalized_identity
    return if normalized_check_number.present? && normalized_check_number == CheckNumberIdentity.normalize(original_check_number)

    errors.add(:normalized_check_number, "must be the identity of the original check number")
  end

  def result_payload_shape
    return if result_payload.is_a?(Hash) && result_payload.present? && result_payload.key?("final_disposition")

    errors.add(:result_payload, "must record the final disposition")
  end

  # Proof is a check-row write: it is inserted only under the paycheck's
  # CheckWriteLock (organization, company, pay period).
  def require_check_write_lock
    CheckWriteLock.require_held!(company_id: company_id, pay_period_id: pay_period_id)
  end

  def refuse_change
    errors.add(:base, "Check non-clearing proof is append-only")
    raise ActiveRecord::RecordInvalid, self
  end
end
