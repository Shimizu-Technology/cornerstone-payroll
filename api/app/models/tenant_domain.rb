# frozen_string_literal: true

class TenantDomain < ApplicationRecord
  DNS_STATUSES = %w[pending verified failed expired removed].freeze
  SSL_STATUSES = %w[pending active failed removed].freeze
  DEFAULT_CLAIM_TTL = 7.days

  belongs_to :tenant_site
  belongs_to :organization
  belongs_to :company, optional: true

  before_validation :sync_scope_from_site, on: :create
  before_validation :normalize_fields
  after_commit { WebsiteHostRegistry.invalidate_public_hosts! }
  before_validation :assign_claim_defaults, on: :create

  validates :hostname, presence: true, length: { maximum: WebsiteHostRegistry::MAX_HOSTNAME_LENGTH }
  validates :dns_status, inclusion: { in: DNS_STATUSES }
  validates :ssl_status, inclusion: { in: SSL_STATUSES }
  validates :verification_token, presence: true, length: { in: 16..128 }
  validate :hostname_valid
  validate :status_timestamps_consistent
  validate :scope_matches_site

  scope :not_removed, -> { where.not(dns_status: %w[removed expired]) }
  scope :stale_pending, ->(now = Time.current) { where(dns_status: "pending").where("claim_expires_at <= ?", now) }
  scope :active_claims, ->(now = Time.current) do
    where(dns_status: %w[verified failed])
      .or(where(dns_status: "pending").where("claim_expires_at > ?", now))
  end

  # Expires pending claims past their window. A claim whose ownership was
  # already proven is attached on the static host (#989), so it also gets a
  # dangling-DNS warning and WebsiteTeardownJob detaches it there.
  def self.expire_stale_claims!(site:, now: Time.current)
    stale = where(tenant_site_id: site.id).stale_pending(now)
    routed_ids = stale.where.not(verified_at: nil).pluck(:id)
    count = stale.update_all(dns_status: "expired", ssl_status: "removed", updated_at: now)
    if routed_ids.any?
      where(id: routed_ids).update_all(dangling_dns_warning_at: now)
      ActiveRecord.after_all_transactions_commit do
        routed_ids.each { |id| WebsiteTeardownJob.perform_later(site.organization_id, site.company_id, "domain_removed", nil, id) }
      end
    end
    count
  end

  def claim_expired?(now = Time.current)
    dns_status == "pending" && claim_expires_at.present? && claim_expires_at <= now
  end

  private

  def sync_scope_from_site
    return unless tenant_site

    self.organization_id ||= tenant_site.organization_id
    self.company_id = tenant_site.company_id if company_id.nil? && tenant_site.company_id.present?
  end

  def normalize_fields
    self.hostname = WebsiteHostRegistry.normalize_hostname(hostname) if hostname.is_a?(String)
  end

  def assign_claim_defaults
    prefix = ENV.fetch("WEBSITE_DNS_VERIFY_PREFIX", "site-verify").to_s.strip.presence || "site-verify"
    self.verification_token = "#{prefix}-#{SecureRandom.hex(16)}" if verification_token.blank?
    self.claim_expires_at ||= Time.current + DEFAULT_CLAIM_TTL if dns_status == "pending"
  end

  def hostname_valid
    return if hostname.blank?
    return if WebsiteHostRegistry.valid_custom_hostname?(hostname)

    errors.add(:hostname, "must be a valid public custom domain (no punycode, localhost, or platform domains)")
  end

  def status_timestamps_consistent
    errors.add(:claim_expires_at, "must be present for pending domain claims") if dns_status == "pending" && claim_expires_at.nil?
    errors.add(:verified_at, "must be present when dns_status is verified") if dns_status == "verified" && verified_at.nil?
  end

  def scope_matches_site
    return unless tenant_site

    if organization_id != tenant_site.organization_id || company_id != tenant_site.company_id
      errors.add(:base, "domain scope must match its tenant site")
    end
  end
end
