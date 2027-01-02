# frozen_string_literal: true

# One stable, short, unique per-client journal number for a signed entry.
# Never changed or removed (BooksExportGuards), so QuickBooks Online can warn
# on a duplicate journal number (when enabled) and staff can match exported
# files back to Cornerstone.
class BooksJournalNumber < ApplicationRecord
  MAX_LENGTH = 11
  FORMAT = /\A[A-Z]{2,3}-[0-9]{4,7}\z/

  belongs_to :company
  belongs_to :signed_entry, class_name: "BooksSignedEntry"

  validates :sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :journal_number, format: { with: FORMAT }, length: { maximum: MAX_LENGTH }

  def self.format_sequence(sequence_number)
    format("PR-%04d", sequence_number)
  end

  def readonly?
    persisted?
  end
end
