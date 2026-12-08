# frozen_string_literal: true

# A relationship between two converted (or unmatched) source records, such as a
# leave request and the schedules covering its dates (p3.13). Append-only.
class ExternalWorkforceConversionLink < ApplicationRecord
  belongs_to :company
  belongs_to :run, class_name: "ExternalWorkforceConversionRun"
  belongs_to :from_item, class_name: "ExternalWorkforceConversionItem"
  belongs_to :to_item, class_name: "ExternalWorkforceConversionItem"

  def readonly?
    persisted?
  end
end
