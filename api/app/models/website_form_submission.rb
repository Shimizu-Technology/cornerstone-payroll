# frozen_string_literal: true

class WebsiteFormSubmission < ApplicationRecord
  FORM_KINDS = WebsitePageSchema::FORM_KINDS
  STATUSES = %w[new in_progress resolved spam].freeze

  belongs_to :tenant_site
  belongs_to :organization
  belongs_to :company, optional: true

  before_validation :sync_scope_from_site, on: :create
  before_validation :assign_defaults, on: :create

  validates :reference_uuid, presence: true, format: { with: TenantScope::UUID }, uniqueness: true
  validates :form_kind, inclusion: { in: FORM_KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :submitter_name, length: { maximum: 200 }, allow_nil: true
  validates :submitter_email, length: { maximum: 320 }, allow_nil: true
  validates :submitter_phone, length: { maximum: 40 }, allow_nil: true
  validates :source_hostname, length: { maximum: 255 }, allow_nil: true
  validates :submitted_at, presence: true
  validate :payload_is_object
  validate :scope_matches_site

  scope :newest_first, -> { order(submitted_at: :desc, id: :desc) }

  def purge!(now: Time.current)
    update!(
      submitter_name: nil,
      submitter_email: nil,
      submitter_phone: nil,
      payload: {},
      purged_at: purged_at || now
    )
  end

  private

  def sync_scope_from_site
    return unless tenant_site

    self.organization_id ||= tenant_site.organization_id
    self.company_id = tenant_site.company_id if company_id.nil? && tenant_site.company_id.present?
  end

  def assign_defaults
    self.reference_uuid ||= SecureRandom.uuid
    self.submitted_at ||= Time.current
    self.payload = {} if payload.nil?
  end

  def payload_is_object
    errors.add(:payload, "must be a JSON object") unless payload.is_a?(Hash)
  end

  def scope_matches_site
    return unless tenant_site

    if organization_id != tenant_site.organization_id || company_id != tenant_site.company_id
      errors.add(:base, "submission scope must match its tenant site")
    end
  end
end
