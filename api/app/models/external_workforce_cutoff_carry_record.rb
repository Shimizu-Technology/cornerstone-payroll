# frozen_string_literal: true

# What became of one AIRE source record (a calendar period revision or a
# cutoff acknowledgment) when it was carried into native timekeeping (p3.15,
# #888). One row per source record, however many snapshots or runs saw it.
# Carried and skipped rows never change; an unresolved row (an unmapped actor
# or pay period) is retried by later runs.
class ExternalWorkforceCutoffCarryRecord < ApplicationRecord
  RECORD_TYPES = %w[payroll_calendar_period_revision payroll_cutoff_acknowledgement].freeze
  DISPOSITIONS = %w[carried unresolved skipped].freeze
  NATIVE_TYPES = %w[TimekeepingCutoffEvent TimekeepingCutoffAcknowledgement].freeze

  belongs_to :company
  belongs_to :snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :snapshot_record, class_name: "ExternalWorkforceSnapshotRecord"
  # A run's receipt is written after the ledger rows that point at it; the
  # database checks both references at commit.
  belongs_to :first_run, class_name: "ExternalWorkforceCutoffCarryRun", optional: true
  belongs_to :last_run, class_name: "ExternalWorkforceCutoffCarryRun", inverse_of: :records, optional: true
  belongs_to :pay_period, optional: true

  validates :record_type, inclusion: { in: RECORD_TYPES }
  validates :disposition, inclusion: { in: DISPOSITIONS }
  validates :source_id, :payload_sha256, :reason_code, presence: true
  validates :native_type, inclusion: { in: NATIVE_TYPES }, allow_nil: true

  before_destroy { throw(:abort) }

  def carried?
    disposition == "carried"
  end

  def unresolved?
    disposition == "unresolved"
  end
end
