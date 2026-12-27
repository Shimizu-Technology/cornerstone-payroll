# frozen_string_literal: true

class Organization < ApplicationRecord
  STATUSES = %w[active inactive].freeze
  CLIENT_LIMIT_REACHED_MESSAGE = "Client limit reached for this organization"
  DEMO_RECIPIENT_REFUSED_MESSAGE = "This email address can't be used for this organization."

  has_many :companies, dependent: :restrict_with_error
  has_many :demo_organization_email_approvals, dependent: :restrict_with_error
  has_many :employee_placeholder_emails, dependent: :destroy
  has_many :finance_books, dependent: :restrict_with_error
  has_many :users, dependent: :restrict_with_error
  has_many :tax_staff_access_grants, dependent: :restrict_with_error
  has_many :organization_entitlements, dependent: :restrict_with_error
  has_many :organization_module_switches, dependent: :restrict_with_error
  has_many :organization_config_defaults, dependent: :restrict_with_error
  has_many :organization_compliance_clearances, dependent: :restrict_with_error
  has_many :release_notes, dependent: :restrict_with_error
  has_many :release_note_screenshots, dependent: :restrict_with_error
  has_many :release_note_reads, dependent: :restrict_with_error
  has_many :company_entitlements, dependent: :restrict_with_error
  has_many :printer_profiles, dependent: :destroy
  has_many :user_printer_profile_selections, dependent: :destroy
  has_many :invoice_billing_profiles, dependent: :restrict_with_error
  has_many :invoice_recipients, dependent: :restrict_with_error
  has_many :invoices, dependent: :restrict_with_error
  has_many :invoice_chat_sessions, dependent: :restrict_with_error
  has_many :invoice_number_sequences, dependent: :restrict_with_error
  has_many :invoice_artifacts, dependent: :restrict_with_error
  has_many :invoice_events, dependent: :restrict_with_error
  has_many :invoice_payments, dependent: :restrict_with_error
  has_many :invoice_credit_notes, dependent: :restrict_with_error
  has_many :invoice_deliveries, dependent: :restrict_with_error
  has_many :invoice_recurrences, dependent: :restrict_with_error
  has_many :invoice_send_schedules, dependent: :restrict_with_error
  has_many :expense_vendors, dependent: :restrict_with_error
  has_many :expenses, dependent: :restrict_with_error
  has_many :expense_payments, dependent: :restrict_with_error
  has_many :expense_artifacts, dependent: :restrict_with_error
  belongs_to :primary_company, class_name: "Company", optional: true

  before_validation :normalize_slug
  before_validation :normalize_portal_host_label
  before_validation :normalize_support_contact
  after_create :create_default_finance_book!
  after_update_commit :disconnect_cable_users_after_deactivation, if: :saved_change_to_status?

  validates :name, presence: true
  validates :slug, presence: true, uniqueness: true
  validates :portal_host_label,
    uniqueness: { case_sensitive: false },
    format: {
      with: TaxPortalOriginRegistry::HOST_LABEL_PATTERN,
      message: "must be a lowercase DNS label (1-63 letters, digits, or hyphens; cannot start with xn--)"
    },
    exclusion: { in: TenantSubdomainRegistry::RESERVED_SLUGS, message: "is reserved and cannot be used" },
    allow_nil: true
  validates :status, inclusion: { in: STATUSES }
  validates :client_limit, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  # Who the firm's clients call or write to (FirmSupportContact). The address
  # becomes a mailto: link, so it is one plain address: letters, digits and
  # . _ + - before the @, and a plain domain after. Nothing that could add a
  # recipient, subject or body (? & # , ; % =), and no spaces or control
  # characters. The phone uses an employee app help contact's checks.
  FIRM_CONTACT_EMAIL_PATTERN = /\A[a-z0-9._+-]{1,64}@[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/i
  validates :support_email, length: { maximum: 254 },
    format: { with: FIRM_CONTACT_EMAIL_PATTERN, message: "can use only letters, digits and . _ + - before the @, and a name like example.com after it" }, allow_nil: true
  validates :support_phone, length: { maximum: 40 }, allow_nil: true
  validate :support_phone_is_dialable
  validate :primary_company_must_belong_to_organization
  # A demo organization is chosen at creation and stays one (#970); the
  # organizations_demo_immutable trigger refuses the change too.
  validate :demo_unchanged, on: :update
  validate :portal_host_label_immutable_after_client_portal_activation, on: :update

  after_commit do
    TenantSubdomainRegistry.invalidate!
    TaxPortalOriginRegistry.invalidate!
  end

  scope :active, -> { where(status: "active") }

  def unlimited_clients?
    client_limit.nil?
  end

  def active?
    status == "active"
  end

  def portal_host_label_locked?
    return false unless persisted?

    OrganizationModuleSwitch
      .for_organization(self)
      .for_key(OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY)
      .exists?
  end

  def save_company_within_client_limit!(company)
    OrganizationLock.with_lock(self, mode: "FOR NO KEY UPDATE") do
      if company.live_payroll? && company.active? &&
          client_limit.present? && PlatformEntitlements::Capacity.active_live_payroll_client_count(self) >= client_limit
        company.errors.add(:base, CLIENT_LIMIT_REACHED_MESSAGE)
        raise ActiveRecord::RecordInvalid, company
      end

      company.save!
      yield self, company if block_given?
      company
    end
  end

  private

  def create_default_finance_book!
    finance_books.create!(name: name, legal_name: name, kind: "organization", is_default: true)
  end

  def disconnect_cable_users_after_deactivation
    return if active?

    users.where.not(role: User.roles.fetch("super_admin")).find_each do |user|
      PayrollAccess::RevocationDispatcher.call(user)
    end
  end

  def demo_unchanged
    errors.add(:demo, "is set when the organization is created and can't be changed") if will_save_change_to_demo?
  end

  def portal_host_label_immutable_after_client_portal_activation
    return unless will_save_change_to_portal_host_label? && portal_host_label_locked?

    errors.add(:portal_host_label, "cannot be changed once the Tax Client Portal has been activated")
  end

  def normalize_portal_host_label
    return unless will_save_change_to_portal_host_label?

    value = portal_host_label
    self.portal_host_label = value.is_a?(String) ? value.strip.downcase.presence : value
  end

  def normalize_support_contact
    self.support_phone = support_phone.to_s.squish.presence if will_save_change_to_support_phone?
    self.support_email = support_email.to_s.strip.downcase.presence if will_save_change_to_support_email?
  end

  def support_phone_is_dialable
    return if support_phone.nil? || support_phone.length > 40
    return errors.add(:support_phone, "can use only digits, spaces, dashes, dots, brackets and a leading +") unless support_phone.match?(CompanyHelpContact::PHONE_PATTERN)

    errors.add(:support_phone, "needs 7 to 15 digits") unless support_phone.gsub(/\D/, "").length.between?(7, 15)
  end

  def normalize_slug
    self.slug = name.to_s.parameterize if slug.blank? && name.present?
    self.slug = slug.to_s.parameterize if slug.present?
  end

  # A live organization's primary company must be a live client. A demo
  # organization (#970) holds demo companies, so one may be its primary
  # company, for example the target of the Tax service catalog sync (#971).
  def primary_company_must_belong_to_organization
    return if primary_company.blank? || id.blank?
    if primary_company.demo? && !demo?
      errors.add(:primary_company, "must be a live client")
      return
    end
    return if primary_company.organization_id == id

    errors.add(:primary_company, "must belong to this organization")
  end
end
