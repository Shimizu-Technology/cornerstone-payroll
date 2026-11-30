# frozen_string_literal: true

class NewHireReportSubmission < ApplicationRecord
  CHANNELS = %w[mail fax electronic other].freeze

  belongs_to :company
  belongs_to :recorded_by, class_name: "User"

  validates :submitted_on, presence: true
  validates :channel, inclusion: { in: CHANNELS }
  validates :submitted_by_name, presence: true, length: { maximum: 160 }
  validates :reference, length: { maximum: 160 }
end
