# frozen_string_literal: true

class TenantSite < ApplicationRecord
  TEMPLATES = WebsitePageSchema::TEMPLATES
  STATUSES = %w[draft published unpublished].freeze
  BRANDING_KEYS = %w[
    layout_style social_links display_name tagline logo_media_asset_id logo_url primary_color accent_color contact_email contact_phone address business_hours
  ].freeze
  SCHEMA_TYPES = %w[LocalBusiness Organization EducationalOrganization SportsActivityLocation TouristAttraction AccountingService].freeze
  CARDS = %w[summary summary_large_image].freeze
  ANALYTICS = {
    "plausible" => WebsiteHostRegistry::BASE_DOMAIN_PATTERN,
    "cloudflare_web_analytics" => /\A[0-9a-f]{32}\z/,
    "ga4" => /\AG-[A-Z0-9]{6,14}\z/
  }.freeze

  def self.analytics_valid?(provider, id)
    return true if [ provider, id ].all? { |item| item.nil? || (item.is_a?(String) && item.blank?) }

    return false unless id.is_a?(String)
    return false if provider == "plausible" && id.length > WebsiteHostRegistry::MAX_HOSTNAME_LENGTH

    ANALYTICS[provider]&.match?(id)
  end

  def self.favicon_url?(url)
    WebsitePageSchema.valid_https_url?(url) && !url.match?(%r{r2\.cloudflarestorage\.com|\.r2\.dev|/api/v1/}i)
  end

  SEO_KEYS = %w[favicon_media_asset_id favicon_url schema_type twitter_card analytics_provider analytics_id title_template default_description og_image_media_asset_id og_image_url robots_index].freeze

  belongs_to :organization
  belongs_to :company, optional: true
  belongs_to :published_release, class_name: "TenantSiteRelease", optional: true

  has_many :media_assets, class_name: "TenantSiteMediaAsset", dependent: :restrict_with_error
  has_many :pages, class_name: "TenantSitePage", dependent: :restrict_with_error
  has_many :releases, class_name: "TenantSiteRelease", dependent: :restrict_with_error
  has_many :domains, class_name: "TenantDomain", dependent: :restrict_with_error
  has_many :form_submissions, class_name: "WebsiteFormSubmission", dependent: :restrict_with_error

  before_validation :normalize_fields
  after_commit { WebsiteHostRegistry.invalidate_public_hosts! }

  validates :template_key, inclusion: { in: TEMPLATES }
  validates :status, inclusion: { in: STATUSES }
  validates :site_host_label, presence: true, uniqueness: { case_sensitive: false }
  validate :site_host_label_valid
  validate :site_host_label_immutable_after_publish, on: :update
  validate :site_host_label_fixed_while_publishing, on: :update
  validate :existing_pages_compatible_with_template, on: :update, if: :will_save_change_to_template_key?
  validate :scope_immutable, on: :update
  validate :company_scope_consistent
  validate :published_requires_first_published_at
  validate do
    errors.add(:base, "Choose photos from this site") unless TenantSiteMediaAsset.resolve(self, [ branding, seo_metadata ])
  end
  validate :branding_valid
  validate :notification_settings_valid
  validate :seo_metadata_valid

  scope :for_organization, ->(org) { where(organization_id: org.is_a?(Organization) ? org.id : org) }
  scope :org_scoped, -> { where(company_id: nil) }
  scope :for_company, ->(company) { where(company_id: company.is_a?(Company) ? company.id : company) }

  def org_scoped?
    company_id.nil?
  end

  def company_scoped?
    company_id.present?
  end

  def site_host_label_locked?
    first_published_at.present?
  end

  def default_host(env: ENV)
    WebsiteHostRegistry.default_host(site_host_label, env: env)
  end

  private

  def normalize_fields
    self.site_host_label = WebsiteHostRegistry.normalize_label(site_host_label) if site_host_label.is_a?(String)
    self.branding = {} if branding.nil?
    self.seo_metadata = {} if seo_metadata.nil?
    return unless seo_metadata.is_a?(Hash) && seo_metadata["favicon_url"].is_a?(String)

    seo_metadata["favicon_url"] = seo_metadata["favicon_url"].strip
    seo_metadata.delete("favicon_url") if seo_metadata["favicon_url"].empty?
  end

  def site_host_label_valid
    return if site_host_label.blank?
    return if WebsiteHostRegistry.valid_label?(site_host_label)

    errors.add(:site_host_label, "must be a lowercase DNS label (1-63 chars), cannot start with xn--, and cannot use a reserved name")
  end

  def site_host_label_immutable_after_publish
    return unless first_published_at_in_database.present? && will_save_change_to_site_host_label?

    errors.add(:site_host_label, "cannot be changed after the site has been published")
  end

  # A release being built targets <site_host_label>.sites.<domain> (#989), so
  # the label can't change until that publish finishes.
  def site_host_label_fixed_while_publishing
    return unless will_save_change_to_site_host_label? && releases.where(status: "building").exists?

    errors.add(:site_host_label, "can't be changed while a publish is in progress")
  end

  def existing_pages_compatible_with_template
    return unless TEMPLATES.include?(template_key)

    pages.find_each do |page|
      section_errors = WebsitePageSchema.validate_sections(
        page.sections,
        template_key: template_key,
        page_key: page.page_key
      )
      next if section_errors.empty?

      errors.add(:template_key, "is incompatible with page #{page.page_key}: #{section_errors.first}")
    end
  end

  def scope_immutable
    errors.add(:organization_id, "cannot be changed") if will_save_change_to_organization_id?
    errors.add(:company_id, "cannot be changed") if will_save_change_to_company_id?
  end

  def company_scope_consistent
    return unless company_id.present?

    target_company = company
    if target_company.nil?
      errors.add(:company, "must exist")
    elsif target_company.organization_id != organization_id
      errors.add(:company, "must belong to the site's organization")
    elsif target_company.practice_copy?
      errors.add(:company, "practice copies cannot have a Website")
    end
  end

  def published_requires_first_published_at
    if status == "published" && first_published_at.nil?
      errors.add(:first_published_at, "must be present when status is published")
    end
    if persisted? && first_published_at_in_database.present? && first_published_at.nil?
      errors.add(:first_published_at, "cannot be cleared once set")
    end
  end

  def notification_settings_valid
    settings = notification_settings
    unless settings.is_a?(Hash) && (settings.keys - %w[alert_emails include_details_in_email]).empty?
      return errors.add(:notification_settings, "contains unsupported settings")
    end

    emails = settings.fetch("alert_emails", [])
    unless emails.is_a?(Array) && emails.size <= 5 &&
        emails.all? { |e| e.is_a?(String) && WebsitePageSchema.valid_application_url?("mailto:#{e.strip}") } &&
        emails.map { |e| e.strip.downcase }.uniq.size == emails.size
      errors.add(:notification_settings, "choose up to five distinct email addresses")
    end
    details = settings.fetch("include_details_in_email", false)
    unless details == false || (details == true && template_key == "employer_business")
      errors.add(:notification_settings, "message details are available only for business websites")
    end
  end

  def branding_valid
    unless branding.is_a?(Hash)
      errors.add(:branding, "must be an object")
      return
    end

    raw = branding.stringify_keys
    links = raw.fetch("social_links", [])
    unless links.is_a?(Array) && links.size <= 8 && links.all? { |link| WebsitePageSchema.social_link?(link) }
      errors.add(:branding, "choose up to eight valid social links")
    end
    style = raw["layout_style"]
    unless style.nil? || style == "standard" || (style == "training_and_tours" && template_key == "employer_business")
      errors.add(:branding, "choose a layout available for this template")
    end
    unknown = raw.keys - BRANDING_KEYS
    errors.add(:branding, "contains unsupported keys: #{unknown.sort.join(', ')}") if unknown.any?

    %w[primary_color accent_color].each do |key|
      next if raw[key].blank?
      unless raw[key].is_a?(String) && WebsitePageSchema::HEX_COLOR_PATTERN.match?(raw[key])
        errors.add(:branding, "#{key} must be a 6-digit hex color")
      end
    end

    if raw["logo_url"].present? && !WebsitePageSchema.valid_https_url?(raw["logo_url"])
      errors.add(:branding, "logo_url must be an https:// URL")
    end

    %w[display_name tagline contact_email contact_phone address business_hours].each do |key|
      next unless raw.key?(key) && !raw[key].nil?

      max = %w[address business_hours].include?(key) ? 500 : 200
      WebsitePageSchema.validate_text_field(raw[key], field_name: key, max_length: max).each do |msg|
        errors.add(:branding, msg)
      end
    end
  end

  def seo_metadata_valid
    unless seo_metadata.is_a?(Hash)
      errors.add(:seo_metadata, "must be an object")
      return
    end

    raw = seo_metadata.stringify_keys
    unless self.class.analytics_valid?(raw["analytics_provider"], raw["analytics_id"])
      errors.add(:seo_metadata, "choose a supported analytics provider and matching ID")
    end
    if !raw["favicon_url"].nil? && raw["favicon_url"] != "" && !self.class.favicon_url?(raw["favicon_url"])
      errors.add(:seo_metadata, "choose a public HTTPS favicon URL")
    end
    { "schema_type" => SCHEMA_TYPES, "twitter_card" => CARDS }.each do |key, choices|
      errors.add(:seo_metadata, "unsupported #{key}") unless raw[key].nil? || choices.include?(raw[key])
    end
    unknown = raw.keys - SEO_KEYS
    errors.add(:seo_metadata, "contains unsupported keys: #{unknown.sort.join(', ')}") if unknown.any?

    if raw["og_image_url"].present? && !WebsitePageSchema.valid_https_url?(raw["og_image_url"])
      errors.add(:seo_metadata, "og_image_url must be an https:// URL")
    end

    if raw.key?("robots_index") && !raw["robots_index"].nil? && ![ true, false ].include?(raw["robots_index"])
      errors.add(:seo_metadata, "robots_index must be a boolean")
    end

    { "title_template" => 200, "default_description" => 500 }.each do |key, max|
      next unless raw.key?(key) && !raw[key].nil?

      WebsitePageSchema.validate_text_field(raw[key], field_name: key, max_length: max).each do |msg|
        errors.add(:seo_metadata, msg)
      end
    end
  end
end
