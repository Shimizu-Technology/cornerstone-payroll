# frozen_string_literal: true

require "uri"

# Organization-scoped product release note ("What's new") authored by the firm
# for its staff or client portal users (with room for employee audience later).
class ReleaseNote < ApplicationRecord
  AUDIENCES = %w[firm_staff client_portal employee].freeze
  ACTIVE_AUDIENCES = %w[firm_staff client_portal].freeze
  STATUSES = %w[draft approved published].freeze
  CATEGORIES = %w[new changed fixed moved summary].freeze

  ALLOWED_MODULE_SWITCH_KEYS = (
    ModuleSwitch::KEYS +
    OrganizationModuleSwitch::KEYS +
    PlatformModuleCatalog::EMPLOYEE_APP_SWITCH_KEYS +
    [ "client_portal_enabled" ]
  ).uniq.freeze
  ALLOWED_PLATFORM_MODULE_KEYS = PlatformModuleCatalog::MODULES.keys.freeze
  ALLOWED_CAPABILITIES = StaffRolePolicy::CAPABILITY_ROLES.keys.map(&:to_s).freeze

  RELATIVE_PATH_REGEX = %r{\A/(?!/)[A-Za-z0-9/_\-.?=&:%~+]+\z}
  EXTERNAL_KEY_REGEX = %r{\A[A-Za-z0-9._:/-]+\z}

  belongs_to :organization
  belongs_to :approved_by, class_name: "User", optional: true
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :updated_by, class_name: "User", optional: true
  belongs_to :published_by, class_name: "User", optional: true
  has_many :release_note_reads, dependent: :delete_all
  has_many :release_note_screenshots, -> { order(position: :asc, id: :asc) }, dependent: :destroy

  before_validation :normalize_fields
  before_validation :default_published_at

  validates :title, presence: true, length: { maximum: 200 }
  validates :what_changed, presence: true
  validates :why, presence: true
  validates :where_label, length: { maximum: 120 }, allow_nil: true
  validates :where_path, length: { maximum: 300 }, allow_nil: true
  validates :who_it_affects, length: { maximum: 200 }, allow_nil: true
  validates :audience, inclusion: { in: AUDIENCES }
  validates :category, inclusion: { in: CATEGORIES }
  validates :status, inclusion: { in: STATUSES }
  validates :released_on, presence: true
  validates :published_at, presence: true, if: :published?
  validates :module_switch_key, inclusion: { in: ALLOWED_MODULE_SWITCH_KEYS }, allow_nil: true
  validates :platform_module_key, inclusion: { in: ALLOWED_PLATFORM_MODULE_KEYS }, allow_nil: true
  validates :required_capability, inclusion: { in: ALLOWED_CAPABILITIES }, allow_nil: true
  validates :external_key, length: { maximum: 120 }, format: { with: EXTERNAL_KEY_REGEX },
    uniqueness: { scope: :organization_id }, allow_nil: true

  validate :where_fields_valid
  validate :approval_requirements_valid
  validate :archived_must_be_draft
  validate :summary_cannot_be_major
  validate :screenshots_must_be_array_of_objects

  scope :active, -> { where(archived_at: nil) }
  scope :published, ->(as_of = Time.current) { active.where(status: "published").where("published_at IS NOT NULL AND published_at <= ?", as_of) }
  scope :for_organization, ->(organization_or_id) do
    where(organization_id: organization_or_id.is_a?(Organization) ? organization_or_id.id : organization_or_id)
  end
  scope :for_audience, ->(audience) { where(audience: audience) }
  scope :regular, -> { where.not(category: "summary") }
  scope :summaries, -> { where(category: "summary") }
  scope :newest_first, -> { order(released_on: :desc, published_at: :desc, id: :desc) }

  def draft?
    status == "draft"
  end

  def approved?
    status == "approved"
  end

  def published?
    status == "published"
  end

  def archived?
    archived_at.present?
  end

  def summary?
    category == "summary"
  end

  def client_portal?
    audience == "client_portal"
  end

  def firm_staff?
    audience == "firm_staff"
  end

  def approved_for_client_portal?
    approved_by_id.present? && approved_at.present?
  end

  # Helper for PR B authoring workflow.
  def approve!(by:, at: Time.current)
    update!(
      approved_by: by,
      approved_at: at,
      status: published? ? "published" : "approved",
      updated_by: by
    )
  end

  # Helper for PR B publishing workflow. Preserves original published_at and
  # published_by if already published.
  def publish!(by: nil, at: Time.current)
    update!(
      status: "published",
      published_at: published_at || at,
      published_by: published_by || by,
      updated_by: by || updated_by
    )
  end

  # Helper for PR B unpublishing workflow. Clears approval so client-facing
  # notes must be explicitly re-approved before going live again.
  def unpublish!(by: nil)
    update!(
      status: "draft",
      published_at: nil,
      published_by: nil,
      approved_by: nil,
      approved_at: nil,
      updated_by: by || updated_by
    )
  end

  def revoke_approval!(by: nil)
    update!(
      status: "draft",
      approved_by: nil,
      approved_at: nil,
      updated_by: by || updated_by
    )
  end

  def archive!(by: nil, at: Time.current)
    update!(
      archived_at: at,
      updated_by: by || updated_by
    )
  end

  # Always advances updated_at and lock_version when attached media changes so
  # any reviewer holding an older version gets a conflict before approving.
  def touch_for_media_change!(by: nil)
    next_updated_at = updated_at ? [ updated_at + Rational(1, 1_000_000), Time.current ].max : Time.current
    update!(
      updated_by: by || updated_by,
      updated_at: next_updated_at
    )
  end

  private

  def normalize_fields
    self.title = title.strip if title.is_a?(String)
    self.what_changed = what_changed.strip if what_changed.is_a?(String)
    self.why = why.strip if why.is_a?(String)
    %i[where_label where_path who_it_affects module_switch_key platform_module_key required_capability external_key].each do |attr|
      value = public_send(attr)
      next unless value.is_a?(String)

      trimmed = value.strip
      public_send(:"#{attr}=", trimmed.presence)
    end
  end

  def default_published_at
    self.published_at ||= Time.current if published?
  end

  def where_fields_valid
    if where_label.present? ^ where_path.present?
      errors.add(:where_path, "must be provided together with where_label")
      return
    end
    return if where_path.blank?

    unless where_path.match?(RELATIVE_PATH_REGEX) && !where_path.gsub(":companyId", "").include?(":")
      errors.add(:where_path, "must be a relative in-app path starting with /")
      return
    end

    parsed = URI.parse(where_path)
    if parsed.scheme.present? || parsed.host.present? || parsed.path.to_s.split("/").include?("..")
      errors.add(:where_path, "must be a relative in-app path without traversal or host")
    end
  rescue URI::InvalidURIError
    errors.add(:where_path, "must be a valid relative in-app path")
  end

  def approval_requirements_valid
    if approved_by_id.present? ^ approved_at.present?
      errors.add(:approved_at, "and approver must both be present when approving a note")
    end

    if approved? && !(approved_by_id.present? && approved_at.present?)
      errors.add(:base, "Approved release notes require an approver and approval timestamp")
    end

    if client_portal? && published? && !(approved_by_id.present? && approved_at.present?)
      errors.add(:base, "Client-portal release notes must be approved before they can be published")
    end

    return unless approved_by.present?

    unless approved_by.staff_member?
      errors.add(:approved_by, "must be a firm staff member")
    end

    if organization_id.present? && !approved_by.super_admin? && approved_by.organization_id != organization_id
      errors.add(:approved_by, "must belong to this organization")
    end
  end

  def summary_cannot_be_major
    return unless summary? && major?

    errors.add(:major, "cannot be set on Earlier changes summary notes")
  end

  def archived_must_be_draft
    return unless archived?

    unless draft? && published_at.nil? && approved_at.nil? && approved_by_id.nil?
      errors.add(:archived_at, "can only be set on unapproved draft release notes")
    end
  end

  def screenshots_must_be_array_of_objects
    unless screenshots.is_a?(Array) && screenshots.all? { |item| item.is_a?(Hash) }
      errors.add(:screenshots, "must be a JSON array of objects")
    end
  end
end
