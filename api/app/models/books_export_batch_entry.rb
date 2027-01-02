# frozen_string_literal: true

# One signed entry included in a recorded QuickBooks download, with its
# per-entry outcome (downloaded, imported, refused, never_arrived when a person
# says the file never reached them, or not_sent when the server aborted before
# any file was sent).
class BooksExportBatchEntry < ApplicationRecord
  IMPORT_STATUSES = %w[downloaded imported refused never_arrived not_sent].freeze
  STAFF_IMPORT_STATUSES = %w[downloaded imported refused].freeze
  NEVER_ARRIVED_CORRECTION_STATUSES = %w[imported refused].freeze

  scope :sent, -> { where.not(import_status: "not_sent") }

  belongs_to :company
  belongs_to :export_batch, class_name: "BooksExportBatch", inverse_of: :batch_entries
  belongs_to :signed_entry, class_name: "BooksSignedEntry"
  belongs_to :import_status_updated_by, class_name: "User", foreign_key: :import_status_updated_by_user_id, optional: true

  validates :import_status, inclusion: { in: IMPORT_STATUSES }
  validates :import_note, length: { maximum: 500 }, allow_nil: true
end
