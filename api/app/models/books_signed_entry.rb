# frozen_string_literal: true

# A payroll entry as a person signed it, with its own copy of every line.
# Never changed or deleted (BooksSignedEntryGuards). An event closes it:
# withdrawn now, exported when part C adds the file. Part C must refuse to
# export one whose payroll changed or stopped tying out (Books::SignOff.sign!).
class BooksSignedEntry < ApplicationRecord
  belongs_to :company
  belongs_to :pay_period
  belongs_to :signed_by, class_name: "User", foreign_key: :signed_by_user_id
  has_one :event, class_name: "BooksSignedEntryEvent", foreign_key: :signed_entry_id, inverse_of: :signed_entry

  # Signed or exported, and not withdrawn: the copy that counts.
  scope :standing, -> { where.not(id: BooksSignedEntryEvent.where(event_type: "withdrawn").select(:signed_entry_id)) }

  def readonly?
    persisted?
  end

  def withdrawn?
    event&.event_type == "withdrawn"
  end
end
