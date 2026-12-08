# frozen_string_literal: true

# A kiosk-only worker's "send me my pay stub" request (p3.07, #880). Staff, or
# a time supervisor for the worker's review group, fulfil it by sending a pay
# stub link to the email on file, or dismiss it with a reason. At most one is
# open per worker. No pay amount or email address is stored.
class WorkerStatementRequest < ApplicationRecord
  STATUSES = %w[open fulfilled dismissed].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :resolved_by_user, class_name: "User", optional: true

  scope :open, -> { where(status: "open") }

  validates :status, inclusion: { in: STATUSES }
  validates :source, inclusion: { in: %w[kiosk] }
  validates :scope, inclusion: { in: %w[latest] }
  validates :resolution_reason, length: { maximum: 500 }

  def open?
    status == "open"
  end
end
