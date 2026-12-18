# frozen_string_literal: true

class CheckCatchUpPreview < ApplicationRecord
  belongs_to :company
  belongs_to :created_by, class_name: "User"

  attr_readonly :company_id, :created_by_id, :cutoff, :rows, :saved_at
end
