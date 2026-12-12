# frozen_string_literal: true

# A certified payroll project: the contract a company's covered work is paid
# and reported under (docs/certified-payroll/BUILD_PLAN.md CP-0.3, SPEC.md §4.1).
# Which wage regimes apply is held by certified_payroll_project_regimes (zero,
# one or several layers); the per-line overtime settings below apply to every
# line worked on this project. Archived, never deleted (CertifiedPayrollGuards).
# Written only through CertifiedPayroll::Setup.
class CertifiedPayrollProject < ApplicationRecord
  STATUSES = %w[active completed archived].freeze
  CONTRACTOR_ROLES = %w[prime subcontractor].freeze
  WEIGHTED_OT_FLOOR_MODES = %w[per_classification_wd_floor weekly_weighted_only].freeze
  EXCESS_CASH_FRINGE_OT_TREATMENTS = %w[include_full_cash_rate exclude_up_to_wd_fringe].freeze
  SUBMISSION_CHANNELS = %w[wh347_pdf lcptracker_csv emars_csv custom_csv both_pdf_and_portal govguam_invoice_certification].freeze
  # Pending SR-02 and SR-08 the conservative choice is the default.
  DEFAULT_WEIGHTED_OT_FLOOR_MODE = "per_classification_wd_floor"
  DEFAULT_EXCESS_CASH_FRINGE_OT_TREATMENT = "include_full_cash_rate"
  STRING_LIMITS = {
    code: 40, name: 160, contract_number: 80, subcontract_number: 80, prime_contractor_name: 160,
    contracting_agency_name: 160, project_location: 240
  }.freeze
  OPTIONAL_TEXT = %i[contract_number subcontract_number prime_contractor_name contracting_agency_name project_location].freeze

  belongs_to :company
  belongs_to :timekeeping_site, optional: true
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id
  belongs_to :archived_by, class_name: "User", foreign_key: :archived_by_user_id, optional: true
  has_many :regimes, class_name: "CertifiedPayrollProjectRegime", foreign_key: :project_id,
    inverse_of: :project, dependent: :restrict_with_error

  before_validation :normalize_fields
  before_destroy { throw :abort }

  validates :code, :name, presence: true
  STRING_LIMITS.each { |attribute, limit| validates attribute, length: { maximum: limit }, allow_nil: true }
  validates :status, inclusion: { in: STATUSES }
  validates :contractor_role, inclusion: { in: CONTRACTOR_ROLES }
  validates :weighted_ot_floor_mode, inclusion: { in: WEIGHTED_OT_FLOOR_MODES }
  validates :excess_cash_fringe_ot_treatment, inclusion: { in: EXCESS_CASH_FRINGE_OT_TREATMENTS }
  validates :submission_channel, inclusion: { in: SUBMISSION_CHANNELS }
  validates :cwhssa_applicable, :ccpwr_offsets_fringe, :requires_no_work_reports, inclusion: { in: [ true, false ] }
  validates :next_payroll_sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validate :no_control_characters
  validate :unique_code_per_company
  validate :one_active_project_per_site
  validate :subcontract_details_match_role
  validate :completion_dates_follow_start
  validate :archival_fields_consistent
  validate :site_belongs_to_company

  scope :ordered, -> { order(Arel.sql("CASE status WHEN 'active' THEN 0 WHEN 'completed' THEN 1 ELSE 2 END, lower(code), id")) }

  def archived?
    status == "archived"
  end

  private

  # The database refuses control characters (newlines, tabs, NUL) in code and name; say so here instead.
  def no_control_characters
    %i[code name].each do |attribute|
      errors.add(attribute, "can't contain line breaks or other control characters") if self[attribute].to_s.match?(/[[:cntrl:]]/)
    end
  end

  def normalize_fields
    self.code = code.to_s.strip if code.is_a?(String)
    self.name = name.to_s.strip if name.is_a?(String)
    OPTIONAL_TEXT.each do |attribute|
      value = self[attribute]
      self[attribute] = value.is_a?(String) ? value.strip.presence : value
    end
  end

  def unique_code_per_company
    return if company_id.blank? || code.blank?

    scope = self.class.where(company_id: company_id).where("lower(btrim(code)) = ?", code.downcase)
    scope = scope.where.not(id: id) if persisted?
    errors.add(:code, "is already used by another project for this company") if scope.exists?
  end

  def one_active_project_per_site
    return unless status == "active" && timekeeping_site_id.present? && company_id.present?

    scope = self.class.where(company_id: company_id, timekeeping_site_id: timekeeping_site_id, status: "active")
    scope = scope.where.not(id: id) if persisted?
    errors.add(:timekeeping_site_id, "already belongs to another active project, so a clocked site maps to one project") if scope.exists?
  end

  def subcontract_details_match_role
    return unless contractor_role == "prime"

    errors.add(:subcontract_number, "applies only to a subcontractor") if subcontract_number.present?
    errors.add(:subcontract_completed_on, "applies only to a subcontractor") if subcontract_completed_on.present?
  end

  def completion_dates_follow_start
    return unless starts_on

    errors.add(:subcontract_completed_on, "can't be before the project starts") if subcontract_completed_on && subcontract_completed_on < starts_on
    errors.add(:prime_contract_completed_on, "can't be before the project starts") if prime_contract_completed_on && prime_contract_completed_on < starts_on
  end

  def archival_fields_consistent
    if archived?
      errors.add(:archived_at, "must be present when archived") if archived_at.blank?
      errors.add(:archived_by, "must be present when archived") if archived_by_user_id.blank?
    else
      errors.add(:archived_at, "must be blank unless archived") if archived_at.present?
      errors.add(:archived_by, "must be blank unless archived") if archived_by_user_id.present?
    end
  end

  def site_belongs_to_company
    return if timekeeping_site_id.blank? || company_id.blank?

    errors.add(:timekeeping_site, "isn't one of this company's job sites") unless TimekeepingSite.where(id: timekeeping_site_id, company_id: company_id).exists?
  end
end
