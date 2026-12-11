# frozen_string_literal: true

class TenantSitePage < ApplicationRecord
  PAGE_KEYS = WebsitePageSchema::PAGE_KEYS
  SLUG_PATTERN = /\A(?:\/|[a-z0-9]+(?:-[a-z0-9]+)*)\z/

  belongs_to :tenant_site
  belongs_to :organization
  belongs_to :company, optional: true

  before_validation :sync_scope_from_site, on: :create
  before_validation :normalize_fields

  validates :page_key, inclusion: { in: PAGE_KEYS }, uniqueness: { scope: :tenant_site_id }
  validates :title, presence: true, length: { maximum: 200 }
  validates :slug, presence: true, length: { maximum: 100 }, format: { with: SLUG_PATTERN },
    uniqueness: { scope: :tenant_site_id }
  validates :seo_title, length: { maximum: 200 }, allow_nil: true
  validates :seo_description, length: { maximum: 500 }, allow_nil: true
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :text_fields_safe
  validate :sections_match_schema
  validate :scope_matches_site

  scope :ordered, -> { order(:position, :id) }

  private

  def sync_scope_from_site
    return unless tenant_site

    self.organization_id ||= tenant_site.organization_id
    self.company_id = tenant_site.company_id if company_id.nil? && tenant_site.company_id.present?
  end

  def normalize_fields
    self.title = title.strip if title.is_a?(String)
    self.slug = slug.strip.downcase if slug.is_a?(String)
    self.seo_title = seo_title.strip.presence if seo_title.is_a?(String)
    self.seo_description = seo_description.strip.presence if seo_description.is_a?(String)
    self.sections = [] if sections.nil?
  end

  def text_fields_safe
    { title: title, seo_title: seo_title, seo_description: seo_description }.each do |attr, value|
      next if value.blank?

      errors.add(attr, "cannot contain raw HTML or script content") if WebsitePageSchema.unsafe_text?(value)
    end
  end

  def sections_match_schema
    WebsitePageSchema.validate_sections(
      sections,
      template_key: tenant_site&.template_key,
      page_key: page_key
    ).each do |message|
      errors.add(:sections, message)
    end
  end

  def scope_matches_site
    return unless tenant_site

    if organization_id != tenant_site.organization_id || company_id != tenant_site.company_id
      errors.add(:base, "page scope must match its tenant site")
    end
  end
end
