# frozen_string_literal: true

require "digest"
require "zlib"

# Editable, versioned Tax compliance templates (p4.01):
# - 4 IRS §7216 Rev. Proc. 2013-14 consent templates (2 Use, 2 Disclosure)
# - 1 non-§7216 public personal tax intake submission & security notice
# - 1 written auxiliary-services contractor notice (26 CFR §301.7216-2(d)(2))
#
# Draft rows can be edited or deleted. Once published (active) or superseded,
# all legal terms are immutable in both Ruby and PostgreSQL
# (TaxComplianceTemplateGuards); the only permitted update on an active row is
# transitioning status to superseded with superseded_at.
class TaxComplianceTemplate < ApplicationRecord
  include TaxPracticeRecord

  DEFAULT_VERSION = "2026.12.1"
  TEMPLATE_KINDS = {
    "payroll_entity_link" => "use",
    "advisory_cross_service" => "use",
    "third_party_disclosure" => "disclosure",
    "portal_third_party_access" => "disclosure",
    "public_intake_notice" => nil,
    "auxiliary_contractor_notice" => nil
  }.freeze
  TEMPLATE_KEYS = TEMPLATE_KINDS.keys.freeze
  CONSENT_KEYS = TEMPLATE_KINDS.select { |_, kind| kind.present? }.keys.freeze
  STATUSES = %w[draft active superseded].freeze
  SHA256 = /\A[0-9a-f]{64}\z/
  DEFAULT_EXPIRY_DAYS = 365
  MAX_EXPIRY_DAYS = 1_095
  MAX_BODY_LENGTH = 50_000
  IMMUTABLE_ON_PUBLISHED = %w[
    template_key consent_kind version title body_text body_sha256
    default_expiry_days change_note supersedes_id effective_at published_by_id
  ].freeze

  def self.canonical_body(text)
    text.to_s.encode(Encoding::UTF_8).gsub("\r\n", "\n").gsub("\r", "\n").strip
  end

  def self.canonical_sha256(text)
    Digest::SHA256.hexdigest(canonical_body(text))
  end

  RAW_DEFAULTS = {
    "payroll_entity_link" => {
      title: "Consent to Use of Tax Return Information — Payroll & Tax Account Linking",
      default_expiry_days: DEFAULT_EXPIRY_DAYS,
      body_text: <<~TEXT.strip
        CONSENT TO USE OF TAX RETURN INFORMATION — PAYROLL & TAX ACCOUNT LINKING

        Federal law requires this consent form be provided to you. Unless authorized by law, {{firm_name}} cannot use your tax return information for purposes other than the preparation and filing of your tax return without your consent.

        You are not required to complete this form to engage our tax return preparation services. If we obtain your signature on this form by conditioning our tax return preparation services on your consent, your consent will not be valid. Your consent is valid for the amount of time that you specify. If you do not specify the duration of your consent, your consent is valid for one year from the date of signature.

        Purpose and Scope of Authorized Use
        You are authorizing {{firm_name}} to use tax return information from your tax practice client profile ({{tax_scope}}; specifically: business legal name, trade name, entity/tax-status metadata, return filing status, responsible officer contact details, and engagement records needed to link and reconcile your business tax account with your payroll company profile) solely within {{firm_name}}'s integrated payroll and accounting platform to coordinate payroll and tax workflows, prevent duplicate data entry, and support firm-level engagement tracking for your linked business entity.

        This consent authorizes internal use by {{firm_name}} only. It does not cover individual Social Security numbers, personal income amounts, or bank account details from individual income tax returns, does not authorize disclosure of your tax return information to any unrelated third party, and does not authorize use by external AI tools.

        Duration of Consent
        {{duration_text}}
        (If no duration is specified above, this consent expires one (1) year from the date signed below. You may revoke this consent in writing or through the Tax Client Portal at any time; revocation applies prospectively.)

        Taxpayer Authorization
        [ ] I affirmatively consent to the use of my tax return information described above.

        I, {{taxpayer_name}}, authorize {{firm_name}} to use my tax return information as described above for the purpose of linking and coordinating my tax practice client account with my payroll company profile.

        Taxpayer Name: {{taxpayer_name}}
        Signature: {{signature_block}}
        Date: {{signed_date}}

        If you believe your tax return information has been disclosed or used improperly in a manner unauthorized by law or without your permission, you may contact the Treasury Inspector General for Tax Administration (TIGTA) by telephone at 1-800-366-4484, or by email at complaints@tigta.treas.gov.
      TEXT
    },
    "advisory_cross_service" => {
      title: "Consent to Use of Tax Return Information — Advisory & Cross-Service Firm Services",
      default_expiry_days: DEFAULT_EXPIRY_DAYS,
      body_text: <<~TEXT.strip
        CONSENT TO USE OF TAX RETURN INFORMATION — ADVISORY & CROSS-SERVICE FIRM SERVICES

        Federal law requires this consent form be provided to you. Unless authorized by law, {{firm_name}} cannot use your tax return information for purposes other than the preparation and filing of your tax return without your consent.

        You are not required to complete this form to engage our tax return preparation services. If we obtain your signature on this form by conditioning our tax return preparation services on your consent, your consent will not be valid. Your consent is valid for the amount of time that you specify. If you do not specify the duration of your consent, your consent is valid for one year from the date of signature.

        Purpose and Scope of Authorized Use
        You are authorizing {{firm_name}} to use your tax return information covering {{tax_scope}} (specifically: {{specific_information}}) for the purpose of providing non-preparation firm services and advisory review — specifically: {{advisory_service_list}} (for example: bookkeeping and financial statement preparation, payroll or entity-structure advisory, tax planning, or firm billing coordination as specified above).

        This consent authorizes internal use by {{firm_name}} only. It does not authorize solicitation of unrelated third-party financial products and does not authorize disclosure of your tax return information to any third party.

        Duration of Consent
        {{duration_text}}
        (If no duration is specified above, this consent expires one (1) year from the date signed below. You may revoke this consent in writing or through the Tax Client Portal at any time; revocation applies prospectively.)

        Taxpayer Authorization
        [ ] I affirmatively consent to the use of my tax return information described above.

        I, {{taxpayer_name}}, authorize {{firm_name}} to use my tax return information covering {{tax_scope}} for the specific advisory and cross-service purposes stated above.

        Taxpayer Name: {{taxpayer_name}}
        Signature: {{signature_block}}
        Date: {{signed_date}}

        If you believe your tax return information has been disclosed or used improperly in a manner unauthorized by law or without your permission, you may contact the Treasury Inspector General for Tax Administration (TIGTA) by telephone at 1-800-366-4484, or by email at complaints@tigta.treas.gov.
      TEXT
    },
    "third_party_disclosure" => {
      title: "Consent to Disclosure of Tax Return Information — Third-Party Recipient",
      default_expiry_days: DEFAULT_EXPIRY_DAYS,
      body_text: <<~TEXT.strip
        CONSENT TO DISCLOSURE OF TAX RETURN INFORMATION — THIRD-PARTY RECIPIENT

        Federal law requires this consent form be provided to you. Unless authorized by law, {{firm_name}} cannot disclose your tax return information to third parties for purposes other than the preparation and filing of your tax return without your consent. If you consent to the disclosure of your tax return information, Federal law may not protect your tax return information from further use or distribution.

        You are not required to complete this form to engage our tax return preparation services. If we obtain your signature on this form by conditioning our tax return preparation services on your consent, your consent will not be valid. If you agree to the disclosure of your tax return information, your consent is valid for the amount of time that you specify. If you do not specify the duration of your consent, your consent is valid for one year from the date of signature.

        Authorized Recipient, Purpose, and Information to Be Disclosed
        - Recipient: {{recipient_name}}
        - Purpose of Disclosure: {{disclosure_purpose}}
        - Tax Period / Return Scope: {{tax_scope}}
        - Specific Tax Return Information to Be Disclosed: {{specific_information}}

        Right to Limit Disclosure
        If this consent authorizes disclosure of a copy of your entire tax return or all information contained within a return, you have the right to request a more limited disclosure of tax return information as you direct before signing this form.

        Duration of Consent
        {{duration_text}}
        (If no duration is specified above, this consent expires one (1) year from the date signed below. You may revoke this consent in writing or through the Tax Client Portal at any time; revocation stops future disclosures but cannot retrieve information already disclosed.)

        Taxpayer Authorization
        [ ] I affirmatively consent to the disclosure of my tax return information to {{recipient_name}} as described above.

        I, {{taxpayer_name}}, authorize {{firm_name}} to disclose the tax return information described above covering {{tax_scope}} to {{recipient_name}} solely for the purpose stated above.

        Taxpayer Name: {{taxpayer_name}}
        Signature: {{signature_block}}
        Date: {{signed_date}}

        If you believe your tax return information has been disclosed or used improperly in a manner unauthorized by law or without your permission, you may contact the Treasury Inspector General for Tax Administration (TIGTA) by telephone at 1-800-366-4484, or by email at complaints@tigta.treas.gov.
      TEXT
    },
    "portal_third_party_access" => {
      title: "Consent to Disclosure of Tax Return Information — Third-Party Tax Client Portal Access",
      default_expiry_days: DEFAULT_EXPIRY_DAYS,
      body_text: <<~TEXT.strip
        CONSENT TO DISCLOSURE OF TAX RETURN INFORMATION — THIRD-PARTY TAX CLIENT PORTAL ACCESS

        Federal law requires this consent form be provided to you. Unless authorized by law, {{firm_name}} cannot disclose your tax return information to third parties for purposes other than the preparation and filing of your tax return without your consent. If you consent to the disclosure of your tax return information, Federal law may not protect your tax return information from further use or distribution.

        You are not required to complete this form to engage our tax return preparation services. If we obtain your signature on this form by conditioning our tax return preparation services on your consent, your consent will not be valid. If you agree to the disclosure of your tax return information, your consent is valid for the amount of time that you specify. If you do not specify the duration of your consent, your consent is valid for one year from the date of signature.

        Authorized Portal Recipient, Purpose, and Scope
        - Authorized Third-Party Portal User (Recipient): {{recipient_name}}
        - Purpose of Disclosure: Granting read-only (view and download) access to your Tax Client Portal profile so {{recipient_name}} may view your portal-visible return status and download client-visible tax documents on your behalf.
        - Tax Period / Return Scope: {{tax_scope}}
        - Specific Tax Return Information Accessible: Portal-visible return status, transmittals, and client-visible tax return copies and supporting documents for {{tax_scope}} (or the more limited subset specified here: {{specific_information}}).

        Right to Limit Disclosure & Access Restrictions
        You have the right to request a more limited disclosure of tax return information (for example, limiting access to a single tax year or specific return instead of your full portal profile) before signing this form. Access granted under this consent is strictly view-and-download only; {{recipient_name}} cannot sign or revoke consents, upload documents, or manage other account links on your behalf.

        Duration and Revocation
        {{duration_text}}
        (If no duration is specified above, this consent expires one (1) year from the date signed below. You may revoke this consent and immediately terminate {{recipient_name}}'s portal access at any time through the Tax Client Portal or by contacting {{firm_name}}.)

        Taxpayer Authorization
        [ ] I affirmatively consent to granting {{recipient_name}} view-and-download access to my tax return information in {{firm_name}}'s Tax Client Portal as described above.

        I, {{taxpayer_name}}, authorize {{firm_name}} to disclose my tax return information covering {{tax_scope}} to {{recipient_name}} through {{firm_name}}'s Tax Client Portal under the terms stated above.

        Taxpayer Name: {{taxpayer_name}}
        Signature: {{signature_block}}
        Date: {{signed_date}}

        If you believe your tax return information has been disclosed or used improperly in a manner unauthorized by law or without your permission, you may contact the Treasury Inspector General for Tax Administration (TIGTA) by telephone at 1-800-366-4484, or by email at complaints@tigta.treas.gov.
      TEXT
    },
    "public_intake_notice" => {
      title: "Personal Tax Intake Submission & Security Notice",
      default_expiry_days: nil,
      body_text: <<~TEXT.strip
        PERSONAL TAX INTAKE SUBMISSION & SECURITY NOTICE — {{firm_name}}

        Before submitting your information or uploading tax documents, please review and acknowledge the following:

        1. Voluntary Submission for Tax Preparation Review: You are voluntarily submitting your personal tax intake information and supporting documents directly to {{firm_name}} so our staff can review your request and prepare or coordinate your income tax return. Submitting this form does not create a client relationship or obligate {{firm_name}} to prepare or file a return until we confirm acceptance.
        2. Security Staging & Automated Malware Scanning: Your submission is encrypted in transit and at rest and held in a private review queue until {{firm_name}} staff verify your identity and match your record. Every uploaded file is automatically scanned for malware before staff can open it. Because password-protected or encrypted PDFs cannot be scanned, please upload unprotected PDF, JPG, or PNG files only.
        3. No Secondary Use or Third-Party Sharing Without Consent: {{firm_name}} will not use your tax information for non-preparation purposes or disclose it to unrelated third parties without your separate, signed IRS Section 7216 written consent, except as authorized by law.
        4. Shared-Device / Walk-In Kiosk Reminder: If you are using a shared device or office kiosk, your session will clear automatically after submission — never leave personal documents open on a shared screen.

        [ ] I have read and acknowledge this submission and security notice for {{firm_name}}.
      TEXT
    },
    "auxiliary_contractor_notice" => {
      title: "Written Notice Under 26 CFR § 301.7216-2(d)(2) — Auxiliary Services Contractor",
      default_expiry_days: nil,
      body_text: <<~TEXT.strip
        WRITTEN NOTICE PURSUANT TO 26 CFR § 301.7216-2(d)(2)
        (AUXILIARY SERVICES CONTRACTOR — IRC §§ 7216 AND 6713)

        From: {{firm_name}}
        To: {{contractor_name}} and {{recipient_individual_name}} ({{recipient_role}})
        Effective Date: {{effective_date}}

        1. Scope of Contracted Services: Under your contract with {{firm_name}}, {{contractor_name}} provides software programming, hosting, maintenance, repair, testing, backup, security scanning, and technical support services for the software platform {{firm_name}} uses for federal and Guam income tax return preparation. In performing these services, you may receive or have incidental access to "tax return information" as defined in 26 CFR § 301.7216-1(b)(3).
        2. Treatment as Tax Return Preparer: Under 26 CFR §§ 301.7216-1(b)(2)(i)(B), (D) and 301.7216-2(d)(2), contractors and individual personnel performing auxiliary services in connection with tax return preparation are treated as tax return preparers subject to Internal Revenue Code (IRC) §§ 7216 and 6713, as well as the mirrored Guam Territorial Income Tax provisions under 48 U.S.C. § 1421i.
        3. Restrictions on Disclosure and Use: You may access, process, or use tax return information strictly to the extent necessary to perform your contracted auxiliary services for {{firm_name}}. You may NOT disclose tax return information to any unauthorized third party or use it for any other purpose (including analytics, AI or model training, marketing, demos, or copying to personal devices) unless permitted by 26 CFR §§ 301.7216-2 or 301.7216-3. You may not move, copy, or allow access to tax return information outside the United States or its territories.
        4. Criminal Penalties (IRC § 7216): Any knowing or reckless unauthorized disclosure or use of tax return information is a federal misdemeanor punishable by a fine of up to $1,000 (or up to $100,000 if the disclosure or use is connected with identity theft under IRC § 6713(b)), imprisonment for up to one (1) year, or both, together with the costs of prosecution.
        5. Civil Penalties (IRC § 6713): Any unauthorized disclosure or use of tax return information is subject to a civil penalty of $250 for each disclosure or use, up to $10,000 in any calendar year (or $1,000 for each disclosure or use, up to $50,000 in any calendar year, if connected with identity theft under IRC § 6713(b)).
        6. Incident Reporting & Disposal: Immediately report any suspected unauthorized access, use, or disclosure to {{firm_name}} under the Written Information Security Plan (WISP), and return or securely destroy tax return information when contracted work ends.

        Acknowledged and Received:
        Contractor: {{contractor_name}}
        Individual Signatory: {{recipient_individual_name}}   Signature: {{signature_block}}   Date: {{signed_date}}
      TEXT
    }
  }.freeze

  DEFAULTS = RAW_DEFAULTS.each_with_object({}) do |(key, attrs), acc|
    body = canonical_body(attrs.fetch(:body_text))
    acc[key] = {
      template_key: key,
      consent_kind: TEMPLATE_KINDS.fetch(key),
      version: DEFAULT_VERSION,
      title: attrs.fetch(:title),
      body_text: body,
      body_sha256: canonical_sha256(body),
      default_expiry_days: attrs[:default_expiry_days]
    }.freeze
  end.freeze

  belongs_to :supersedes, class_name: "TaxComplianceTemplate", optional: true
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :published_by, class_name: "User", optional: true

  before_validation :normalize_fields
  before_validation :assign_server_fields

  validates :template_key, inclusion: { in: TEMPLATE_KEYS }
  validates :status, inclusion: { in: STATUSES }
  validates :version, presence: true, length: { maximum: 50 },
    uniqueness: { scope: %i[organization_id template_key] }
  validates :title, presence: true, length: { maximum: 200 }
  validates :body_text, presence: true, length: { maximum: MAX_BODY_LENGTH }
  validates :body_sha256, format: { with: SHA256 }
  validates :change_note, length: { maximum: 500 }, allow_nil: true
  validate :consent_kind_matches_template_key
  validate :default_expiry_days_matches_kind
  validate :status_fields_coherent
  validate :supersedes_in_same_organization
  validate :immutable_after_publish, on: :update

  before_destroy :refuse_deleting_published

  scope :ordered, -> { order(Arel.sql("CASE status WHEN 'active' THEN 0 WHEN 'draft' THEN 1 ELSE 2 END"), effective_at: :desc, created_at: :desc, id: :desc) }
  scope :active, -> { where(status: "active") }
  scope :drafts, -> { where(status: "draft") }

  def self.consent_kind_for(template_key)
    TEMPLATE_KINDS[template_key.to_s]
  end

  def self.builtin_default_for(organization:, template_key:)
    key = template_key.to_s
    raise ArgumentError, "Unknown compliance template key: #{key}" unless DEFAULTS.key?(key)

    defaults = DEFAULTS.fetch(key)
    new(
      organization_id: organization.is_a?(Organization) ? organization.id : organization,
      template_key: defaults[:template_key],
      consent_kind: defaults[:consent_kind],
      version: defaults[:version],
      status: "active",
      title: defaults[:title],
      body_text: defaults[:body_text],
      body_sha256: defaults[:body_sha256],
      default_expiry_days: defaults[:default_expiry_days]
    )
  end

  # Returns the organization's active published template for template_key, or
  # an unsaved built-in default template (source == "builtin_default") when the
  # organization has not published a custom version yet.
  def self.effective_for(organization:, template_key:)
    key = template_key.to_s
    raise ArgumentError, "Unknown compliance template key: #{key}" unless DEFAULTS.key?(key)

    for_organization(organization).active.find_by(template_key: key) ||
      builtin_default_for(organization: organization, template_key: key)
  end

  def source
    persisted? ? "organization" : "builtin_default"
  end

  def draft?
    status == "draft"
  end

  def active?
    status == "active"
  end

  def superseded?
    status == "superseded"
  end

  def consent_template?
    consent_kind.present?
  end

  # Atomically validates via Rev. Proc. 2013-14 linter, supersedes any current
  # active row for (organization_id, template_key), activates this draft, and
  # writes a tax_audit_logs entry in the same transaction.
  def publish!(actor:, change_note:, audit_action: "tax_compliance_templates#publish")
    raise ActiveRecord::RecordInvalid, self unless persisted?

    self.class.transaction do
      lock_key = Zlib.crc32("tax_compliance_template:#{template_key}") & 0x7fffffff
      self.class.connection.execute(
        ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", organization_id, lock_key ])
      )

      reload(lock: "FOR UPDATE")
      unless draft?
        errors.add(:status, "only a draft template can be published")
        raise ActiveRecord::RecordInvalid, self
      end

      note = change_note.nil? ? self.change_note : change_note.to_s.strip.presence
      self.change_note = note
      if self.change_note.blank?
        errors.add(:change_note, "is required when publishing a template")
        raise ActiveRecord::RecordInvalid, self
      end

      lint_errors = TaxComplianceTemplateLinter.validate(self)
      if lint_errors.any?
        lint_errors.each { |message| errors.add(:body_text, message) }
        raise ActiveRecord::RecordInvalid, self
      end

      now = Time.current
      prior = self.class.for_organization(organization_id)
        .active
        .where(template_key: template_key)
        .lock("FOR UPDATE")
        .first

      prior.update!(status: "superseded", superseded_at: now) if prior

      update!(
        status: "active",
        effective_at: now,
        published_by: actor,
        supersedes_id: prior&.id,
        change_note: self.change_note
      )

      audit_metadata = {
        template_key: template_key,
        version: version,
        body_sha256: body_sha256,
        prior_template_id: prior&.id
      }.compact

      if block_given?
        yield(self, audit_metadata)
      else
        TaxAuditLog.append!(
          organization_id: organization_id,
          event_category: "mutation",
          action: audit_action,
          outcome: "success",
          actor_type: actor ? "staff" : "system",
          actor_user_id: actor&.id,
          resource_type: self.class.name,
          resource_id: id,
          request_id: Current.request_id,
          ip_address: Current.ip_address,
          user_agent: Current.user_agent,
          metadata: audit_metadata
        )
      end
    end
    self
  end

  private

  def normalize_fields
    self.template_key = template_key.to_s.strip.downcase.presence
    self.status = status.to_s.strip.downcase.presence || "draft"
    self.version = version.to_s.strip.presence
    self.title = title.to_s.squish.presence
    self.change_note = change_note.to_s.strip.presence
    self.body_text = self.class.canonical_body(body_text) if body_text.present?
  end

  def assign_server_fields
    return unless new_record? || status_was == "draft"

    if TEMPLATE_KINDS.key?(template_key)
      self.consent_kind = TEMPLATE_KINDS[template_key] if consent_kind.nil?
      if consent_kind.present? && default_expiry_days_before_type_cast.blank?
        self.default_expiry_days = DEFAULT_EXPIRY_DAYS
      end
    end
    self.body_sha256 = self.class.canonical_sha256(body_text) if body_text.present?
  end

  def consent_kind_matches_template_key
    return unless TEMPLATE_KINDS.key?(template_key)

    expected = TEMPLATE_KINDS[template_key]
    return if consent_kind == expected

    errors.add(:consent_kind, expected ? "must be #{expected} for #{template_key}" : "must be blank for #{template_key}")
  end

  def default_expiry_days_matches_kind
    if consent_kind.present?
      unless default_expiry_days.is_a?(Integer) && default_expiry_days.between?(1, MAX_EXPIRY_DAYS)
        errors.add(:default_expiry_days, "must be an integer between 1 and #{MAX_EXPIRY_DAYS} for consent templates")
      end
    elsif !default_expiry_days.nil?
      errors.add(:default_expiry_days, "must be blank for non-consent notices")
    end
  end

  def status_fields_coherent
    case status
    when "draft"
      errors.add(:effective_at, "must be blank for a draft") if effective_at.present?
      errors.add(:superseded_at, "must be blank for a draft") if superseded_at.present?
      errors.add(:published_by_id, "must be blank for a draft") if published_by_id.present?
    when "active"
      errors.add(:effective_at, "is required when active") if effective_at.blank?
      errors.add(:superseded_at, "must be blank when active") if superseded_at.present?
      errors.add(:change_note, "is required when active") if change_note.blank?
    when "superseded"
      errors.add(:effective_at, "is required when superseded") if effective_at.blank?
      errors.add(:superseded_at, "is required when superseded") if superseded_at.blank?
      errors.add(:change_note, "is required when superseded") if change_note.blank?
      if effective_at.present? && superseded_at.present? && superseded_at < effective_at
        errors.add(:superseded_at, "cannot be before effective_at")
      end
    end
  end

  def supersedes_in_same_organization
    return if supersedes_id.nil?

    errors.add(:supersedes_id, "cannot reference itself") if persisted? && supersedes_id == id
    parent_in_same_organization(:supersedes)
  end

  def immutable_after_publish
    return if status_was == "draft" && status != "superseded"

    if status_was == "draft" && status == "superseded"
      errors.add(:status, "cannot transition directly from draft to superseded")
      return
    end

    if status_was == "superseded"
      errors.add(:base, "Superseded compliance templates are immutable")
      return
    end

    changed_immutable = (changed & IMMUTABLE_ON_PUBLISHED)
    if changed_immutable.any?
      errors.add(:base, "Published compliance templates cannot be modified (#{changed_immutable.join(', ')})")
    end
    unless status == "superseded" && superseded_at.present?
      errors.add(:status, "an active template can only transition to superseded")
    end
  end

  def refuse_deleting_published
    return if status_was == "draft" && status == "draft"

    errors.add(:base, "Published compliance templates cannot be deleted")
    throw :abort
  end
end
