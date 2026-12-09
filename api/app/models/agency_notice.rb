# frozen_string_literal: true

class AgencyNotice < ApplicationRecord
  SWITCH_KEY = ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY
  AGENCIES = %w[irs ssa guam_drt guam_dol other].freeze
  EASTERN_TIME_AGENCIES = %w[irs ssa].freeze
  AGENCY_LABELS = {
    "irs" => "IRS",
    "ssa" => "SSA",
    "guam_drt" => "Guam DRT",
    "guam_dol" => "Guam DOL",
    "other" => "Other agency"
  }.freeze
  STATUSES = %w[open in_progress response_sent resolved closed_no_action].freeze
  ACTIVE_STATUSES = %w[open in_progress response_sent].freeze
  RESPONSE_PENDING_STATUSES = %w[open in_progress].freeze
  CLOSED_STATUSES = %w[resolved closed_no_action].freeze
  DISPOSITIONS = %w[
    resolved_no_balance
    amended_filing_submitted
    payment_submitted
    penalty_abated
    routed_to_tax
    duplicate_or_no_action
    other
  ].freeze
  DUE_SOON_DAYS = 7

  attr_accessor :revalidate_assignee

  belongs_to :company
  belongs_to :assigned_to, class_name: "User", optional: true
  belongs_to :created_by, class_name: "User"
  belongs_to :resolved_by, class_name: "User", optional: true
  belongs_to :linked_filing_record, class_name: "PayrollFilingRecord", optional: true
  belongs_to :linked_w2c_batch, class_name: "W2cCorrectionBatch", optional: true, inverse_of: :agency_notices
  belongs_to :linked_form_941x, class_name: "Form941xCorrection", optional: true, inverse_of: :agency_notices
  has_many :events,
           -> { order(:occurred_at, :id) },
           class_name: "AgencyNoticeEvent",
           dependent: :restrict_with_error,
           inverse_of: :agency_notice
  has_many :notice_documents,
           -> { order(:created_at, :id) },
           class_name: "AgencyNoticeDocument",
           dependent: :restrict_with_error,
           inverse_of: :agency_notice
  has_many :client_documents, through: :notice_documents

  before_validation :normalize_fields

  validates :agency, inclusion: { in: AGENCIES }
  validates :notice_code, presence: true, length: { maximum: 100 }
  validates :title, presence: true, length: { maximum: 255 }
  validates :tax_year, numericality: { only_integer: true, greater_than_or_equal_to: 2000, less_than_or_equal_to: 2100 }, allow_nil: true
  validates :quarter, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 4 }, allow_nil: true
  validates :notice_date, :received_on, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :disposition, inclusion: { in: DISPOSITIONS }, allow_nil: true
  validates :receipt_reference, length: { maximum: 255 }, allow_nil: true

  validate :company_eligible_for_notices
  validate :quarter_requires_tax_year
  validate :date_consistency
  validate :resolution_fields_present_when_closed
  validate :assignee_must_be_eligible_staff
  validate :linked_filing_record_belongs_to_company
  validate :linked_w2c_batch_belongs_to_company
  validate :linked_form_941x_belongs_to_company

  scope :active_status, -> { where(status: ACTIVE_STATUSES) }
  scope :closed_status, -> { where(status: CLOSED_STATUSES) }
  scope :overdue, ->(today = PayrollBusinessClock.today) { where(status: RESPONSE_PENDING_STATUSES).where("agency_notices.response_due_on < ?", today) }

  def active?
    ACTIVE_STATUSES.include?(status)
  end

  def closed?
    CLOSED_STATUSES.include?(status)
  end

  def overdue?(today = PayrollBusinessClock.today)
    RESPONSE_PENDING_STATUSES.include?(status) && response_due_on.present? && response_due_on < today
  end

  def due_soon?(today = PayrollBusinessClock.today)
    RESPONSE_PENDING_STATUSES.include?(status) && response_due_on.present? && response_due_on >= today && response_due_on <= today + DUE_SOON_DAYS
  end

  def eastern_time_cutoff_warning?
    EASTERN_TIME_AGENCIES.include?(agency)
  end

  def routing_warning?
    AgencyNotices::RoutingCue.routing_warning?(notice_code: notice_code, title: title)
  end

  def routing_warning_message
    AgencyNotices::RoutingCue.warning_message_for(notice_code: notice_code, title: title)
  end

  def agency_label
    AGENCY_LABELS.fetch(agency, agency)
  end

  private

  def normalize_fields
    self.notice_code = notice_code.is_a?(String) ? notice_code.strip : notice_code
    self.title = title.is_a?(String) ? title.strip : title
    self.disposition = disposition.is_a?(String) ? disposition.strip.presence : disposition
    self.resolution_summary = resolution_summary.is_a?(String) ? resolution_summary.strip.presence : resolution_summary
    self.receipt_reference = receipt_reference.is_a?(String) ? receipt_reference.strip.presence : receipt_reference
  end

  def company_eligible_for_notices
    return unless company

    if company.practice_copy? || company.legacy_demo?
      errors.add(:company, "is not eligible for agency notices")
    end
  end

  def quarter_requires_tax_year
    return if quarter.nil? || tax_year.present?

    errors.add(:tax_year, "is required when quarter is specified")
  end

  def date_consistency
    return unless notice_date && received_on

    if received_on < notice_date
      errors.add(:received_on, "cannot be earlier than the notice date")
    end

    if (new_record? || will_save_change_to_received_on?) && received_on > PayrollBusinessClock.today
      errors.add(:received_on, "cannot be in the future")
    end
  end

  def resolution_fields_present_when_closed
    return unless closed?

    errors.add(:disposition, "is required when resolving or closing a notice") if disposition.blank?
    errors.add(:resolved_by, "is required when resolving or closing a notice") if resolved_by_id.blank?
    errors.add(:resolved_at, "is required when resolving or closing a notice") if resolved_at.blank?
  end

  def assignee_must_be_eligible_staff
    return if assigned_to_id.blank?
    return unless new_record? || will_save_change_to_assigned_to_id? || revalidate_assignee
    return unless company

    unless CompanyStaffAccess.active_staff_for_company?(
      user_id: assigned_to_id,
      company: company,
      capability: :payroll_operations
    )
      errors.add(:assigned_to_id, "must be an active staff member with payroll operations access to this company")
    end
  end

  def linked_filing_record_belongs_to_company
    return if linked_filing_record_id.blank?

    if linked_filing_record.nil? || linked_filing_record.company_id != company_id
      errors.add(:linked_filing_record_id, "must belong to the same company")
    end
  end

  def linked_w2c_batch_belongs_to_company
    return if linked_w2c_batch_id.blank?

    if linked_w2c_batch.nil? || linked_w2c_batch.company_id != company_id
      errors.add(:linked_w2c_batch_id, "must belong to the same company")
    end
  end

  def linked_form_941x_belongs_to_company
    return if linked_form_941x_id.blank?

    if linked_form_941x.nil? || linked_form_941x.company_id != company_id
      errors.add(:linked_form_941x_id, "must belong to the same company")
    end
  end
end
