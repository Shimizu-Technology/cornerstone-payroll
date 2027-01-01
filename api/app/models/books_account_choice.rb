# frozen_string_literal: true

# Which account one part of a payroll entry uses: a category match
# ("category:net_pay") or the answer to one open question ("loan:12").
# Rows are only added, through Books::AccountChoices. The current choice is
# the one nothing has replaced; the others are its history.
class BooksAccountChoice < ApplicationRecord
  belongs_to :company
  belongs_to :account, class_name: "BooksAccount"
  belongs_to :expense_account, class_name: "BooksAccount", optional: true
  belongs_to :replaces_choice, class_name: "BooksAccountChoice", optional: true
  belongs_to :chosen_by, class_name: "User", foreign_key: :chosen_by_user_id

  validates :choice_key, presence: true, length: { maximum: 1000 }

  scope :current, -> { where.not(id: unscoped.where.not(replaces_choice_id: nil).select(:replaces_choice_id)) }

  def readonly?
    persisted?
  end
end
