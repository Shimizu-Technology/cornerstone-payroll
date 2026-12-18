# frozen_string_literal: true

class CheckCatchUp < ApplicationRecord
  belongs_to :company
  belongs_to :preview, class_name: "CheckCatchUpPreview"
  belongs_to :non_employee_check
  belongs_to :pay_period, optional: true
  belongs_to :recorded_by, class_name: "User"
  belongs_to :reversed_by, class_name: "User", optional: true

  scope :current, -> { where(reversed_at: nil) }
end
