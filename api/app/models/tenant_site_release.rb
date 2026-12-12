# frozen_string_literal: true

class TenantSiteRelease < ApplicationRecord
  STATUSES = %w[building live failed rolled_back unpublished].freeze

  belongs_to :tenant_site
  belongs_to :organization
  belongs_to :company, optional: true
  belongs_to :published_by, class_name: "User", optional: true

  before_validation :sync_scope_from_site, on: :create

  validates :version_number, numericality: { only_integer: true, greater_than: 0 },
    uniqueness: { scope: :tenant_site_id }
  validates :status, inclusion: { in: STATUSES }
  validates :deploy_id, length: { maximum: 200 }, allow_nil: true
  validates :deploy_url, length: { maximum: 500 }, allow_nil: true
  validates :notes, length: { maximum: 2_000 }, allow_nil: true
  validate :snapshot_is_object
  validate :scope_matches_site
  validate :artifact_immutable, on: :update

  scope :newest_first, -> { order(version_number: :desc, id: :desc) }

  # The snapshot is the release's immutable artifact (#989): what was
  # published, its sha256, and the files' digests never change after creation.
  IMMUTABLE_ATTRIBUTES = %w[tenant_site_id organization_id company_id version_number snapshot published_by_id].freeze

  def artifact_sha256
    snapshot.is_a?(Hash) ? snapshot.dig("artifact", "sha256") : nil
  end

  private

  def artifact_immutable
    changed = changed_attribute_names_to_save & IMMUTABLE_ATTRIBUTES
    errors.add(:base, "A published release's snapshot can't be changed") if changed.any?
  end

  def sync_scope_from_site
    return unless tenant_site

    self.organization_id ||= tenant_site.organization_id
    self.company_id = tenant_site.company_id if company_id.nil? && tenant_site.company_id.present?
  end

  def snapshot_is_object
    errors.add(:snapshot, "must be a JSON object") unless snapshot.is_a?(Hash)
  end

  def scope_matches_site
    return unless tenant_site

    if organization_id != tenant_site.organization_id || company_id != tenant_site.company_id
      errors.add(:base, "release scope must match its tenant site")
    end
  end
end
