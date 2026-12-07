# frozen_string_literal: true

# One operator-run import of an external workforce app's records (p3.12).
# Identity and manifest are fixed at creation; the database guards the status
# lifecycle (in_progress -> completed -> verified, failed -> in_progress).
class ExternalWorkforceSnapshot < ApplicationRecord
  SOURCE_SYSTEMS = %w[aire].freeze
  STATUSES = %w[in_progress completed failed verified].freeze
  CONTRACT_VERSION = 1

  belongs_to :company
  belongs_to :started_by_user, class_name: "User"
  belongs_to :verified_by_user, class_name: "User", optional: true
  has_many :records, class_name: "ExternalWorkforceSnapshotRecord", foreign_key: :snapshot_id, inverse_of: :snapshot

  validates :source_system, inclusion: { in: SOURCE_SYSTEMS }
  validates :status, inclusion: { in: STATUSES }
  validates :snapshot_key, :bundle_sha256, :manifest_canonical, :manifest_sha256, presence: true

  def manifest
    JSON.parse(manifest_canonical)
  end

  def finished?
    status.in?(%w[completed verified])
  end
end
