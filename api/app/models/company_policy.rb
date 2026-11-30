# frozen_string_literal: true

class CompanyPolicy < ApplicationRecord
  OWNER_PARTIES = %w[client cornerstone].freeze
  STATUSES = %w[active archived].freeze

  belongs_to :company
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :archived_by, class_name: "User", optional: true
  has_many :versions, class_name: "CompanyPolicyVersion", dependent: :restrict_with_error
  has_many :acknowledgments, through: :versions

  before_validation :normalize_fields
  before_destroy :prevent_delete

  validates :title, presence: true, length: { maximum: 200 }
  validates :owner_party, inclusion: { in: OWNER_PARTIES }
  validates :status, inclusion: { in: STATUSES }
  validates :ack_due_days, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 365 }
  validate :unique_title_per_company
  validate :validate_audience_rule
  validate :archived_consistency

  scope :active, -> { where(status: "active") }

  def active?
    status == "active"
  end

  def archived?
    status == "archived"
  end

  def latest_version
    if versions.loaded?
      versions.max_by(&:version_number)
    else
      versions.order(version_number: :desc).first
    end
  end

  # Only acknowledgments at or after the latest version requiring re-sign
  # (at or before +version+) carry forward to satisfy +version+.
  def satisfying_version_ids_for(version)
    return [] unless version

    ordered = if versions.loaded?
      versions.select { |v| v.version_number <= version.version_number }.sort_by(&:version_number)
    else
      versions.where("version_number <= ?", version.version_number).order(:version_number).to_a
    end
    return [ version.id ] if ordered.empty?

    baseline = ordered.reverse.find(&:requires_reacknowledgment?) || ordered.first
    ordered.select { |v| v.version_number >= baseline.version_number }.map(&:id)
  end

  private

  def normalize_fields
    self.title = title.to_s.strip if title.is_a?(String)
  end

  def unique_title_per_company
    return if company_id.blank? || title.blank?

    scope = self.class.where(company_id: company_id).where("lower(btrim(title)) = ?", title.downcase)
    scope = scope.where.not(id: id) if persisted?
    errors.add(:title, "is already used by another policy for this company") if scope.exists?
  end

  def validate_audience_rule
    return unless company

    self.audience_rule = HrAudienceRule.normalize!(audience_rule, company: company, allow_assigned_only: false)
  rescue HrAudienceRule::Invalid => error
    errors.add(:audience_rule, error.message)
  end

  def archived_consistency
    if archived? && archived_at.nil?
      errors.add(:archived_at, "must be set when archived")
    elsif !archived? && archived_at.present?
      errors.add(:archived_at, "must be blank when active")
    end
  end

  def prevent_delete
    errors.add(:base, "Policies are retained and must be archived instead of deleted")
    throw :abort
  end
end
