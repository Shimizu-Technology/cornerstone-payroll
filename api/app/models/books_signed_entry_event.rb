# frozen_string_literal: true

# What happened to a signed entry. One per entry, never changed or deleted.
class BooksSignedEntryEvent < ApplicationRecord
  belongs_to :company
  belongs_to :signed_entry, class_name: "BooksSignedEntry", inverse_of: :event
  belongs_to :recorded_by, class_name: "User", foreign_key: :recorded_by_user_id

  def readonly?
    persisted?
  end
end
