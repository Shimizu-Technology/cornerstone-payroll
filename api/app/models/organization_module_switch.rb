# frozen_string_literal: true

class OrganizationModuleSwitch < ApplicationRecord
  FIRM_OPS_KEY = "org.firm_ops.enabled"
  TAX_STAFF_SHARED_LOGIN_KEY = "org.tax_staff_shared_login"
  # Tax Practice operational switches (#970).
  TAX_PRACTICE_WORKSPACE_KEY = "org.tax_practice.workspace"
  TAX_PRACTICE_CLIENT_PORTAL_KEY = "org.tax_practice.client_portal"
  TAX_PRACTICE_PUBLIC_INTAKE_KEY = "org.tax_practice.public_intake"
  # Payroll's profitability, work hours and practice timekeeping read the
  # native Tax Practice records instead of the legacy Tax app (p4.05, #997).
  # Off everywhere until the p4.08 cutover; TaxPracticeNativeMaster reads it.
  TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY = "org.tax_practice.native_clock_master"
  TAX_PRACTICE_KEYS = [
    TAX_PRACTICE_WORKSPACE_KEY, TAX_PRACTICE_CLIENT_PORTAL_KEY, TAX_PRACTICE_PUBLIC_INTAKE_KEY, TAX_PRACTICE_NATIVE_CLOCK_MASTER_KEY
  ].freeze
  WEBSITE_PUBLISHING_KEY = "org.website.publishing"
  KEYS = [ FIRM_OPS_KEY, TAX_STAFF_SHARED_LOGIN_KEY, *TAX_PRACTICE_KEYS, WEBSITE_PUBLISHING_KEY ].freeze
  REASON_MAX_LENGTH = 500
  CLOSING_ATTRIBUTES = %w[turned_off_at turned_off_by_id off_reason updated_at].freeze

  belongs_to :organization
  belongs_to :turned_on_by, class_name: "User", optional: true
  belongs_to :turned_off_by, class_name: "User", optional: true

  validates :key, inclusion: { in: KEYS }
  validates :turned_on_at, presence: true
  validates :off_reason, presence: true, length: { maximum: REASON_MAX_LENGTH }, if: -> { turned_off_at.present? }
  validate :checks_must_be_object
  validate :close_fields_consistent
  validate :history_unchanged, on: :update

  before_destroy :prevent_destroy
  after_commit { TaxPortalOriginRegistry.invalidate! if key == TAX_PRACTICE_CLIENT_PORTAL_KEY }
  # Public form and public tax intake origins (#988, #987) follow these switches.
  after_commit do
    WebsiteHostRegistry.invalidate_public_hosts! if [ WEBSITE_PUBLISHING_KEY, TAX_PRACTICE_PUBLIC_INTAKE_KEY ].include?(key)
  end
  after_commit :enqueue_website_teardown, if: :website_publishing_closed?

  scope :open, -> { where(turned_off_at: nil) }
  scope :for_key, ->(key) { where(key: key) }
  scope :for_organization, ->(organization_or_id) do
    where(organization_id: organization_or_id.is_a?(Organization) ? organization_or_id.id : organization_or_id)
  end

  def open?
    turned_off_at.nil?
  end

  private

  def website_publishing_closed?
    key == WEBSITE_PUBLISHING_KEY && saved_change_to_turned_off_at? && turned_off_at.present?
  end

  # Turning Website publishing off, directly or through a plan downgrade,
  # unpublishes the organization's site and removes its custom-domain
  # routing (#989).
  def enqueue_website_teardown
    trigger = off_reason.to_s.start_with?(PlatformEntitlements::DowngradeCascade::OFF_REASON_PREFIX) ? "entitlement_revoked" : "org_publishing_off"
    WebsiteTeardownJob.perform_later(organization_id, nil, trigger, turned_off_by_id)
  rescue StandardError => error
    PayrollTelemetry.log(:error, "website_teardown_enqueue_failed", organization_id: organization_id, error_class: error.class.name)
  end

  def checks_must_be_object
    return if checks.is_a?(Hash)

    errors.add(:checks, "must be a JSON object")
  end

  def close_fields_consistent
    if turned_off_at.nil?
      errors.add(:turned_off_by, "must be blank while the switch is open") if turned_off_by_id.present?
      errors.add(:off_reason, "must be blank while the switch is open") if off_reason.present?
      return
    end

    if turned_on_at.present? && turned_off_at < turned_on_at
      errors.add(:turned_off_at, "must be on or after turned_on_at")
    end

    trimmed = off_reason.is_a?(String) ? off_reason.strip : nil
    if trimmed.blank? || trimmed.length > REASON_MAX_LENGTH
      errors.add(:off_reason, "must be between 1 and #{REASON_MAX_LENGTH} characters")
    end
  end

  def history_unchanged
    if turned_off_at_in_database.present?
      errors.add(:base, "Closed organization module switches cannot be modified") if has_changes_to_save?
      return
    end

    changed = changed_attribute_names_to_save - CLOSING_ATTRIBUTES
    errors.add(:base, "Organization module switch history cannot be modified") if changed.any?
  end

  def prevent_destroy
    errors.add(:base, "Organization module switch history must be retained")
    throw :abort
  end
end
