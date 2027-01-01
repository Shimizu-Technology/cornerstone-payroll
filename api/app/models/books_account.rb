# frozen_string_literal: true

# An account as the client's own books name it. Written only through
# Books::Accounts. Retired, never deleted (BooksAccountGuards).
class BooksAccount < ApplicationRecord
  TYPES = %w[asset liability equity income expense].freeze

  belongs_to :company
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id
  belongs_to :retired_by, class_name: "User", foreign_key: :retired_by_user_id, optional: true

  normalizes :name, :number, with: ->(value) { value.to_s.strip.presence }

  validates :name, presence: true, length: { maximum: 500 }
  validates :number, length: { maximum: 50 }
  validates :name, :number, format: { without: /[[:cntrl:]]/, message: "can't contain line breaks or tabs" }, allow_nil: true
  validates :account_type, inclusion: { in: TYPES, message: "must be asset, liability, equity, income or expense" }

  scope :active, -> { where(retired_at: nil) }

  def retired?
    retired_at.present?
  end
end
