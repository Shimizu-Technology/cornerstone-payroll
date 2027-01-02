# frozen_string_literal: true

# One recorded download of a QuickBooks file (CSV, ZIP of CSVs, or IIF).
# Never changed or deleted (BooksExportGuards).
class BooksExportBatch < ApplicationRecord
  belongs_to :company
  belongs_to :downloaded_by, class_name: "User", foreign_key: :downloaded_by_user_id
  has_many :batch_entries, class_name: "BooksExportBatchEntry", foreign_key: :export_batch_id, inverse_of: :export_batch

  validates :edition, inclusion: { in: BooksExportSetting::EDITIONS }
  validates :filename, presence: true, length: { maximum: 255 }
  validates :file_fingerprint, format: { with: /\A[0-9a-f]{64}\z/ }

  def readonly?
    persisted?
  end
end
