# frozen_string_literal: true

# A legal or retention hold on retained workforce evidence (p5.01, #897). The
# whole company, one snapshot, one worker (optionally within dates) or a range
# of work dates. While active, nothing it covers can be cleared to expire. The
# database refuses deleting a hold and changing anything but its one release.
class ExternalWorkforceEvidenceHold < ApplicationRecord
  SCOPE_KINDS = %w[company snapshot employee date_range].freeze
  REASON_LENGTH = (10..2000)

  belongs_to :company
  belongs_to :snapshot, class_name: "ExternalWorkforceSnapshot", optional: true
  belongs_to :employee, optional: true
  belongs_to :placed_by_user, class_name: "User"
  belongs_to :released_by_user, class_name: "User", optional: true

  validates :source_system, inclusion: { in: ExternalWorkforceSnapshot::SOURCE_SYSTEMS }
  validates :scope_kind, inclusion: { in: SCOPE_KINDS }
  validates :placed_at, presence: true
  validate :reason_length

  scope :active, -> { where(released_at: nil) }

  def active?
    released_at.nil?
  end

  def readonly?
    persisted? && released_at_in_database.present?
  end

  private

  def reason_length
    errors.add(:reason, "must be 10 to 2000 characters") unless REASON_LENGTH.cover?(reason.to_s.strip.length)
  end
end
