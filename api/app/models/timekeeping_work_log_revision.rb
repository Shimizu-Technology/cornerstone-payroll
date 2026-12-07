# frozen_string_literal: true

# One submitted or corrected version of a work log's lines. Append-only.
class TimekeepingWorkLogRevision < ApplicationRecord
  AUTHOR_KINDS = %w[worker reviewer].freeze

  belongs_to :company
  belongs_to :work_log, class_name: "TimekeepingWorkLog"
  belongs_to :author_user, class_name: "User"

  has_many :lines, -> { order(:position) }, class_name: "TimekeepingWorkLine", foreign_key: :revision_id,
    dependent: :restrict_with_error

  validates :author_kind, inclusion: { in: AUTHOR_KINDS }
  validates :revision_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }

  def readonly?
    persisted? || super
  end
end
