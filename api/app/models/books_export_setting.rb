# frozen_string_literal: true

# Which QuickBooks edition a client uses for payroll accounting entry files.
class BooksExportSetting < ApplicationRecord
  EDITIONS = %w[quickbooks_online quickbooks_desktop].freeze
  DEFAULT_EDITION = "quickbooks_online"

  belongs_to :company
  belongs_to :updated_by, class_name: "User", foreign_key: :updated_by_user_id

  validates :edition, inclusion: { in: EDITIONS, message: "must be quickbooks_online or quickbooks_desktop" }
end
