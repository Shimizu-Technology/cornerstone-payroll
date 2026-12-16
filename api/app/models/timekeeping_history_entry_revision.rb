# frozen_string_literal: true

# One revision of a Cornerstone Tax time entry as Tax recorded it, with its
# splits, review states and the Tax ids it was attributed to. Append-only
# (database trigger): a later correction is a new revision, and every earlier
# revision stays as evidence. A held revision changed locked or exported time
# without an authorized correction; it is kept but not used until someone
# accepts it (TimekeepingHistoryReconciliationItem).
class TimekeepingHistoryEntryRevision < ApplicationRecord
  ACCEPTANCES = %w[accepted held].freeze

  belongs_to :company
  belongs_to :import, class_name: "TimekeepingHistoryImport"

  validates :acceptance, inclusion: { in: ACCEPTANCES }

  def readonly?
    persisted? || super
  end

  def held?
    acceptance == "held"
  end

  def duration_only?
    clock_in_at.nil?
  end
end
