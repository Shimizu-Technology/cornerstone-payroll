# frozen_string_literal: true

# A craft or trade the company pays and reports under (SPEC.md §4.1 item 4),
# for example "Carpenter (Form Work Only)". One company list shared by every
# project; archived, never deleted (CertifiedPayrollGuards). An optional link
# to a clock-in work category lets native timekeeping map a clocked choice to
# a classification (CP-1.2), so a work category maps to at most one active
# classification. Written only through CertifiedPayroll::Setup.
class CertifiedPayrollClassification < ApplicationRecord
  STATUSES = %w[active archived].freeze
  STRING_LIMITS = { code: 40, name: 160, guam_ccpwr_occupation_key: 80 }.freeze

  belongs_to :company
  belongs_to :timekeeping_work_category, optional: true
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id
  belongs_to :archived_by, class_name: "User", foreign_key: :archived_by_user_id, optional: true

  before_validation :normalize_fields
  before_destroy { throw :abort }

  validates :code, :name, presence: true
  STRING_LIMITS.each { |attribute, limit| validates attribute, length: { maximum: limit }, allow_nil: true }
  validates :status, inclusion: { in: STATUSES }
  validate :no_control_characters
  validate :unique_code_per_company
  validate :unique_active_name_per_company
  validate :one_active_classification_per_category
  validate :category_belongs_to_company
  validate :archival_fields_consistent

  scope :ordered, -> { order(Arel.sql("CASE status WHEN 'active' THEN 0 ELSE 1 END, lower(name), id")) }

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
    self.guam_ccpwr_occupation_key = guam_ccpwr_occupation_key.strip.presence if guam_ccpwr_occupation_key.is_a?(String)
  end

  def unique_code_per_company
    return if company_id.blank? || code.blank?

    scope = self.class.where(company_id: company_id).where("lower(btrim(code)) = ?", code.downcase)
    scope = scope.where.not(id: id) if persisted?
    errors.add(:code, "is already used by another classification for this company") if scope.exists?
  end

  def unique_active_name_per_company
    return unless status == "active" && company_id.present? && name.present?

    scope = self.class.where(company_id: company_id, status: "active").where("lower(btrim(name)) = ?", name.downcase)
    scope = scope.where.not(id: id) if persisted?
    errors.add(:name, "is already used by another active classification") if scope.exists?
  end

  def one_active_classification_per_category
    return unless status == "active" && timekeeping_work_category_id.present? && company_id.present?

    scope = self.class.where(company_id: company_id, timekeeping_work_category_id: timekeeping_work_category_id, status: "active")
    scope = scope.where.not(id: id) if persisted?
    errors.add(:timekeeping_work_category_id, "already maps to another active classification") if scope.exists?
  end

  def category_belongs_to_company
    return if timekeeping_work_category_id.blank? || company_id.blank?

    unless TimekeepingWorkCategory.where(id: timekeeping_work_category_id, company_id: company_id).exists?
      errors.add(:timekeeping_work_category, "isn't one of this company's work categories")
    end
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
end
