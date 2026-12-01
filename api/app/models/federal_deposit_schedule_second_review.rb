# frozen_string_literal: true

class FederalDepositScheduleSecondReview < ApplicationRecord
  belongs_to :company
  belongs_to :determination, class_name: "FederalDepositScheduleDetermination"
  belongs_to :reviewer, class_name: "User"

  def readonly?
    persisted?
  end
end
