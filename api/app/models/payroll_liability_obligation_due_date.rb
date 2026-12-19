# frozen_string_literal: true

class PayrollLiabilityObligationDueDate < ApplicationRecord
  AUDIT_RECORD_TYPE = "payroll_liability_obligation_due_dates"
  AUDIT_UPDATE_ACTION = "#{AUDIT_RECORD_TYPE}#updated"

  belongs_to :company
  belongs_to :pay_period
  belongs_to :updated_by, class_name: "User", optional: true

  validates :authority, :due_date, presence: true
  validates :authority, uniqueness: { scope: :pay_period_id }
  validate :company_context_matches
  validate :updated_by_context_matches

  def self.draft_drt_ids(company:, records:)
    drt = PayrollLiabilityPostingService::GUAM_DRT
    drt_dates = records.select { |record| record.authority == drt }.index_by(&:id)
    return Set.new if drt_dates.empty?

    # Only the latest due-date change supplies provenance. A later manual edit
    # can return to the same date with independent staff evidence.
    latest = AuditLog.where(company_id: company.id, record_type: AUDIT_RECORD_TYPE,
      action: AUDIT_UPDATE_ACTION, record_id: drt_dates.keys)
      .order(:record_id, created_at: :desc, id: :desc)
      .pluck(Arel.sql("DISTINCT ON (record_id) record_id"), :metadata)
    latest.filter_map do |record_id, metadata|
      if metadata.dig("accepted_tax_deposit_date", "draft") == true &&
          metadata.dig("after_values", "due_date") == drt_dates.fetch(record_id).due_date.iso8601
        record_id
      end
    end.to_set
  end

  private

  def company_context_matches
    return if company.blank? || pay_period.blank? || company_id == pay_period.company_id

    errors.add(:company, "must match the pay period company")
  end

  def updated_by_context_matches
    return if company.blank? || updated_by.blank? || updated_by.organization_id == company.organization_id

    errors.add(:updated_by, "must belong to the due date company's organization")
  end
end
