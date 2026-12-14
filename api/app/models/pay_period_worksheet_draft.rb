# frozen_string_literal: true

# B-06: the autosaved, uncalculated hours worksheet for one uncommitted pay
# run. PayPeriodWorksheetDrafts owns every write, under the pay-run lock, and
# manages lock_version itself so a missing draft (nil) and a version mismatch
# are both answered with the same conflict payload.
class PayPeriodWorksheetDraft < ApplicationRecord
  include CompanyFromParent

  self.lock_optimistically = false

  belongs_to :company
  belongs_to :pay_period, inverse_of: :worksheet_draft
  belongs_to :updated_by, class_name: "User", optional: true
  inherit_company_from :pay_period

  validate :payload_is_object
  validate :same_company_as_pay_period

  def employees
    payload.to_h.fetch("employees", {}).to_h
  end

  def additional_employee_ids
    Array(payload.to_h["additional_employee_ids"])
  end

  def pending_edits?
    employees.any? || additional_employee_ids.any?
  end

  private

  def payload_is_object
    errors.add(:payload, "must be an object") unless payload.is_a?(Hash)
  end

  def same_company_as_pay_period
    return if pay_period.nil? || company_id.nil? || pay_period.company_id == company_id

    errors.add(:pay_period, "must belong to the same company")
  end
end
