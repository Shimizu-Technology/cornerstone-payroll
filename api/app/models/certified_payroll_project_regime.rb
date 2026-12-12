# frozen_string_literal: true

# One wage or compliance regime layered on a certified payroll project
# (SPEC.md §4.1 item 2). A project holds zero, one or several; rate resolution
# treats each active regime as its own set of floors. regime_key and project
# never change after creation (add a new layer instead); effective_on and
# ends_on bound when the layer applies, and one regime can't apply twice on the
# same date. Written only through CertifiedPayroll::Setup.
class CertifiedPayrollProjectRegime < ApplicationRecord
  belongs_to :company
  belongs_to :project, class_name: "CertifiedPayrollProject", inverse_of: :regimes
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id

  validates :regime_key, inclusion: { in: CertifiedPayrollRuleSet::REGIME_KEYS }
  validates :effective_on, presence: true
  validates :paid_holidays_per_year_required, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 366 }
  validate :ends_on_follows_effective_on
  validate :project_belongs_to_company
  validate :layer_does_not_overlap

  scope :ordered, -> { order(:effective_on, :regime_key, :id) }

  # The paid-holiday requirement a new layer starts with, read from the rule
  # library (10 for govguam_5gca_5801 per 5 GCA § 5802, none elsewhere). A layer
  # that began before the library's first version for the regime uses the
  # version in effect today. A date inside or after the library with no version
  # covering it (a gap) raises Rules::NotFound rather than save an inapplicable
  # default.
  def self.default_paid_holidays(regime_key, on:)
    rules = begin
      CertifiedPayroll::Rules.for(regime_key, on: on)
    rescue CertifiedPayroll::Rules::NotFound
      earliest = CertifiedPayrollRuleSet.for_regime(regime_key).minimum(:effective_from)
      raise unless earliest && on.to_date < earliest

      CertifiedPayroll::Rules.for(regime_key, on: Date.current)
    end
    rules["paid_holidays_per_year"].to_i
  end

  private

  def ends_on_follows_effective_on
    return unless effective_on && ends_on

    errors.add(:ends_on, "can't be before the layer starts") if ends_on < effective_on
  end

  def project_belongs_to_company
    return if project_id.blank? || company_id.blank?

    errors.add(:project, "isn't one of this company's projects") unless CertifiedPayrollProject.where(id: project_id, company_id: company_id).exists?
  end

  def layer_does_not_overlap
    return if project_id.blank? || regime_key.blank? || effective_on.blank?
    return if ends_on && ends_on < effective_on

    scope = self.class.where(project_id: project_id, regime_key: regime_key)
    scope = scope.where.not(id: id) if persisted?
    clash = scope.where("daterange(effective_on, ends_on, '[]') && daterange(?, ?, '[]')", effective_on, ends_on).exists?
    errors.add(:effective_on, "overlaps another layer of the same regime on this project") if clash
  end
end
