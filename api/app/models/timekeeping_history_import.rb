# frozen_string_literal: true

# One authorized read-only export of Cornerstone Tax staff time, applied in
# checksummed chunks (Timekeeping::StaffTimeHistory::Importer). next_chunk is
# the durable cursor: an interrupted import resumes there, and a chunk already
# in applied_chunks with the same checksum changes nothing when sent again.
class TimekeepingHistoryImport < ApplicationRecord
  STATUSES = %w[in_progress completed stopped].freeze

  belongs_to :company
  belongs_to :started_by_user, class_name: "User"
  belongs_to :stopped_by_user, class_name: "User", optional: true

  validates :status, inclusion: { in: STATUSES }
  validates :export_id, :manifest_checksum, :range_start, :range_end, :chunk_count, presence: true

  scope :recent_first, -> { order(created_at: :desc, id: :desc) }

  def completed?
    status == "completed"
  end

  def in_progress?
    status == "in_progress"
  end

  def chunk_checksum(index)
    Array(manifest["chunk_checksums"])[index]
  end

  def chunk_applied?(index)
    applied_chunks.key?(index.to_s)
  end
end
