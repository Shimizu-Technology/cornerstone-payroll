# frozen_string_literal: true

# When a company's practice choices were last refreshed from Cornerstone Tax,
# and what the last attempt did. One row per company and source.
class TimekeepingPracticeChoiceSync < ApplicationRecord
  STATUSES = %w[succeeded failed].freeze
  # A catalog that hasn't refreshed in this long is flagged as possibly out of
  # date. Staff can still use it; each pick is checked against the stored
  # status and refused if Tax has since retired it.
  STALE_AFTER = 36.hours

  belongs_to :company
  belongs_to :requested_by_user, class_name: "User", optional: true

  validates :status, inclusion: { in: STATUSES }
  validates :source_instance, presence: true

  def self.for(company, source_instance: TimekeepingPracticeChoice::DEFAULT_SOURCE)
    find_by(company_id: company.id, source_instance: source_instance)
  end

  def stale?(now: Time.current)
    last_succeeded_at.nil? || last_succeeded_at < now - STALE_AFTER
  end
end
