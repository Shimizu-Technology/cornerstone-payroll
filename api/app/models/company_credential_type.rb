# frozen_string_literal: true

class CompanyCredentialType < ApplicationRecord
  CATEGORIES = %w[health_certificate license certification permit other].freeze
  OWNER_PARTIES = %w[client cornerstone].freeze
  STATUSES = %w[active archived].freeze
  DEFAULT_REMINDER_DAYS = [ 30, 7, 0 ].freeze

  belongs_to :company
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :archived_by, class_name: "User", optional: true
  has_many :employee_credentials, dependent: :restrict_with_error

  before_validation :normalize_fields
  before_destroy :prevent_delete

  validates :name, presence: true, length: { maximum: 160 }
  validates :category, inclusion: { in: CATEGORIES }
  validates :owner_party, inclusion: { in: OWNER_PARTIES }
  validates :status, inclusion: { in: STATUSES }
  validates :renewal_note, length: { maximum: 1000 }, allow_blank: true
  validate :unique_name_per_company
  validate :validate_applies_to
  validate :validate_reminder_days
  validate :archived_consistency

  scope :active, -> { where(status: "active") }

  def active?
    status == "active"
  end

  def archived?
    status == "archived"
  end

  private

  def normalize_fields
    self.name = name.to_s.strip if name.is_a?(String)
    self.renewal_note = renewal_note.is_a?(String) ? renewal_note.strip.presence : renewal_note
  end

  def unique_name_per_company
    return if company_id.blank? || name.blank?

    scope = self.class.where(company_id: company_id).where("lower(btrim(name)) = ?", name.downcase)
    scope = scope.where.not(id: id) if persisted?
    errors.add(:name, "is already used by another credential type for this company") if scope.exists?
  end

  def validate_applies_to
    return unless company

    self.applies_to = HrAudienceRule.normalize!(applies_to, company: company, allow_assigned_only: true)
  rescue HrAudienceRule::Invalid => error
    errors.add(:applies_to, error.message)
  end

  def validate_reminder_days
    unless reminder_days.is_a?(Array) && reminder_days.any? && reminder_days.size <= 10
      return errors.add(:reminder_days, "must include between 1 and 10 reminder intervals")
    end

    parsed = reminder_days.map do |value|
      raise ArgumentError unless value.is_a?(Integer) || value.to_s.match?(/\A\d+\z/)

      int = Integer(value.to_s, 10)
      raise ArgumentError unless int.between?(0, 365)

      int
    end
    self.reminder_days = parsed.uniq.sort.reverse
  rescue ArgumentError
    errors.add(:reminder_days, "must be whole numbers between 0 and 365 days")
  end

  def archived_consistency
    if archived? && archived_at.nil?
      errors.add(:archived_at, "must be set when archived")
    elsif !archived? && archived_at.present?
      errors.add(:archived_at, "must be blank when active")
    end
  end

  def prevent_delete
    errors.add(:base, "Credential types are retained and must be archived instead of deleted")
    throw :abort
  end
end
