# frozen_string_literal: true

class StorageBackupRun < ApplicationRecord
  STATUSES = %w[succeeded partial failed skipped].freeze

  validates :started_at, :finished_at, presence: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :scanned_count, :copied_count, :skipped_count, :failed_count, :bytes_copied, :duration_ms,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  scope :recent, -> { order(finished_at: :desc, id: :desc) }
  scope :good, -> { where(status: "succeeded", failed_count: 0, truncated: false) }

  def self.last_good
    good.recent.first
  end
end
