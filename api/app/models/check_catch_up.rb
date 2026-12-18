# frozen_string_literal: true

class CheckCatchUp < ApplicationRecord
  belongs_to :company
  belongs_to :preview, class_name: "CheckCatchUpPreview"
  belongs_to :non_employee_check
  belongs_to :pay_period, optional: true
  belongs_to :recorded_by, class_name: "User"
  belongs_to :reversed_by, class_name: "User", optional: true

  attr_readonly :company_id, :preview_id, :non_employee_check_id, :pay_period_id, :recorded_by_id,
    :confirmed_by, :note, :original_date, :assumed_date, :created_allocation_ids, :recorded_digest, :created_at

  scope :current, -> { where(reversed_at: nil) }
end
