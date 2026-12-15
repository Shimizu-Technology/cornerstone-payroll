# frozen_string_literal: true

# Append-only manifest for one conversion/reconciliation run of historical
# statements, batches, receipts, exclusions, late corrections, and open
# obligations from an ExternalWorkforceSnapshot (p3.14, #887).
# Conversion never grants payment authority (enforced by database check).
class ExternalWorkforceStatementImport < ApplicationRecord
  STATUSES = %w[completed completed_with_mismatches failed].freeze

  belongs_to :company
  belongs_to :external_workforce_snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :converted_by_user, class_name: "User"

  validates :source_system, inclusion: { in: ExternalWorkforceSnapshot::SOURCE_SYSTEMS }
  validates :status, inclusion: { in: STATUSES }
  validates :payment_authority, inclusion: { in: [ false ] }
  validates :started_at, :completed_at, presence: true

  def readonly?
    persisted?
  end
end
