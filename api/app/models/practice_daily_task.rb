# frozen_string_literal: true

# A Daily Task Board entry (#977): a practice task for one ChST date, with
# a priority, status, board position, optional due date and assignee, and an
# optional link to a tax client, service type or tax return of the same
# organization (a return must be the linked client's). completed_at follows
# the status. copied_from_id records copy-to-date, so copying a task to the
# same date twice adds it once.
class PracticeDailyTask < ApplicationRecord
  include TaxPracticeRecord

  STATUSES = %w[
    not_started in_progress in_review pending_info ready_to_file ready_for_signature filed_with_drt filed_with_irs completed other
  ].freeze
  DONE_STATUSES = %w[completed filed_with_drt filed_with_irs].freeze
  PRIORITIES = %w[low normal high urgent].freeze
  MAX_POSITION = 100_000
  # Tasks one organization can hold on one date; every way of adding one
  # (create, a move, bulk create, copy-to-date, import) refuses past it.
  MAX_PER_DATE = 1_000
  DATES = Date.new(2000, 1, 1)..Date.new(2100, 12, 31)

  belongs_to :tax_client, optional: true
  belongs_to :practice_service_type, optional: true
  belongs_to :tax_return, optional: true
  belongs_to :assigned_to, class_name: "User", optional: true
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :completed_by, class_name: "User", optional: true
  belongs_to :copied_from, class_name: "PracticeDailyTask", optional: true

  attr_readonly :legacy_source_id, :copied_from_id, :created_by_id

  before_validation :normalize_fields
  before_validation :apply_status_timestamps

  validates :title, presence: true, length: { maximum: 300 }
  validates :description, length: { maximum: 5_000 }
  validates :task_date, presence: true
  validates :priority, inclusion: { in: PRIORITIES }
  validates :status, inclusion: { in: STATUSES }
  validates :position, numericality: { only_integer: true, in: 0..MAX_POSITION }
  validates :legacy_source_id, length: { maximum: 200 }
  validate :dates_in_range
  validate :references_in_organization
  validate :return_belongs_to_client
  validate :staff_hold_tax_grants

  scope :ordered, -> { order(:position, :id) }
  scope :open, -> { where.not(status: DONE_STATUSES) }

  def done?
    DONE_STATUSES.include?(status)
  end

  private

  def normalize_fields
    self.title = title.to_s.squish.presence
    self.description = description.to_s.strip.presence
    self.tax_client_id ||= tax_return&.tax_client_id if tax_return_id.present? && tax_return&.organization_id == organization_id
  end

  def apply_status_timestamps
    return unless will_save_change_to_status? || new_record?

    if done?
      self.completed_at ||= Time.current
    else
      self.completed_at = nil
      self.completed_by_id = nil
    end
  end

  def dates_in_range
    errors.add(:task_date, "must be a date from 2000 to 2100") if task_date && !DATES.cover?(task_date)
    errors.add(:due_on, "must be a date from 2000 to 2100") if due_on && !DATES.cover?(due_on)
  end

  # A record in another organization is invisible in the Tax staff scope, so
  # it reads as missing; the composite foreign keys refuse it in SQL too.
  def references_in_organization
    { tax_client_id: :tax_client, practice_service_type_id: :practice_service_type, tax_return_id: :tax_return }
      .each do |column, association|
        next if self[column].blank?

        record = public_send(association)
        next if record && record.organization_id == organization_id

        errors.add(column, "must be a record in this organization")
      end
  end

  def return_belongs_to_client
    return unless tax_return && tax_client_id.present? && tax_return.tax_client_id != tax_client_id

    errors.add(:tax_return_id, "must belong to the linked tax client")
  end

  def staff_hold_tax_grants
    %i[assigned_to_id completed_by_id].each do |column|
      next unless will_save_change_to_attribute?(column) && self[column].present?
      next if TaxStaffAccessGrant.lookup_active(user_id: self[column], organization_id: organization_id)

      errors.add(column, "must hold an active Tax staff grant in this organization")
    end
  end
end
