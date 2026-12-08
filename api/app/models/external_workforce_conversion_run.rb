# frozen_string_literal: true

# One snapshot's conversion into native Payroll records (p3.13). It resumes on
# retry: the same row moves back to in_progress and only unconverted records
# are attempted again. A newer snapshot's conversion supersedes it.
class ExternalWorkforceConversionRun < ApplicationRecord
  STATUSES = %w[in_progress completed completed_with_exceptions failed superseded].freeze

  belongs_to :company
  belongs_to :snapshot, class_name: "ExternalWorkforceSnapshot"
  belongs_to :started_by_user, class_name: "User"
  belongs_to :last_attempt_by_user, class_name: "User"
  has_many :items, class_name: "ExternalWorkforceConversionItem", foreign_key: :run_id, inverse_of: :run

  validates :status, inclusion: { in: STATUSES }
  validates :source_system, inclusion: { in: ExternalWorkforceSnapshot::SOURCE_SYSTEMS }

  def finished?
    status.in?(%w[completed completed_with_exceptions])
  end
end
