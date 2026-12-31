# frozen_string_literal: true

# One taxpayer's IRS §7216 consent (#974): a Use consent or a Disclosure
# consent, never both in one record (26 CFR §301.7216-3). It covers one
# client, optionally one tax year or one return, for one purpose; a
# Disclosure consent names its recipient. Each records the disclosure version
# and the SHA-256 of its text, the signer, the signature evidence (the signed
# document in the Tax Documents Vault for a staff-entered consent, or
# paper_on_file when the signed paper stays in the firm's own file, or the
# portal e-sign metadata), when the taxpayer got a copy, and when it expires:
# one year after signing unless the taxpayer specified otherwise.
#
# Its terms never change. Revocation is the only update, set once and never
# undone, and a consent is never deleted; TaxReturnConsentGuards enforces the
# same in PostgreSQL. TaxReturnInformationGuard reads these rows live to
# decide every cross-module read of tax return information.
class TaxReturnConsent < ApplicationRecord
  include TaxPracticeRecord

  CONSENT_KINDS = %w[use disclosure].freeze
  # Each purpose has exactly one kind (the database's purpose_kind check).
  PURPOSE_KINDS = {
    "payroll_entity_link" => "use", "advisory_cross_service" => "use",
    "third_party_disclosure" => "disclosure", "portal_third_party_access" => "disclosure"
  }.freeze
  PURPOSE_KEYS = PURPOSE_KINDS.keys.freeze
  PAYROLL_ENTITY_LINK = "payroll_entity_link"
  # Purposes a consent covers for the whole client, never one year or return.
  CLIENT_WIDE_PURPOSES = [ PAYROLL_ENTITY_LINK ].freeze
  SIGNATURE_METHODS = %w[staff_offline portal_esign].freeze
  COPY_DELIVERY_CHANNELS = %w[email portal in_person mail].freeze
  STATUSES = %w[active expired revoked].freeze
  DEFAULT_TERM = 1.year
  SIGNING_CLOCK_SKEW = 5.minutes
  SHA256 = /\A[0-9a-f]{64}\z/
  TERM_ATTRIBUTES = %i[
    tax_client_id tax_return_id tax_year consent_kind purpose_key recipient_name disclosure_version disclosure_text_sha256
    signature_method signer_name signer_user_id signer_ip_hash signer_user_agent signature_evidence_document_id granted_at
    expires_at copy_delivered_at copy_delivery_channel created_by_id rendered_disclosure_text paper_on_file
  ].freeze

  belongs_to :tax_client
  belongs_to :tax_return, optional: true
  belongs_to :signature_evidence_document, class_name: "TaxReturnDocument", optional: true
  belongs_to :signer_user, class_name: "User", optional: true
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :revoked_by, class_name: "User", optional: true

  attr_readonly(*TERM_ATTRIBUTES)

  before_validation :normalize_fields
  before_validation :default_expiry, on: :create

  validates :consent_kind, inclusion: { in: CONSENT_KINDS }
  validates :purpose_key, inclusion: { in: PURPOSE_KEYS }
  validates :signature_method, inclusion: { in: SIGNATURE_METHODS }
  validates :copy_delivery_channel, inclusion: { in: COPY_DELIVERY_CHANNELS }
  validates :disclosure_version, presence: true, length: { maximum: 50 }
  validates :disclosure_text_sha256, format: { with: SHA256 }
  validates :signer_name, presence: true, length: { maximum: 200 }
  validates :recipient_name, length: { maximum: 200 }
  validates :signer_ip_hash, format: { with: SHA256 }, allow_nil: true
  validates :signer_user_agent, length: { maximum: 500 }
  validates :revocation_reason, length: { maximum: 500 }
  validates :granted_at, :expires_at, :copy_delivered_at, presence: true
  validates :tax_year, numericality: { only_integer: true, in: 1990..2100 }, allow_nil: true
  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:tax_return) }
  validate :kind_matches_purpose
  validate :recipient_matches_kind
  validate :scope_is_coherent
  validate :signature_evidence_present, on: :create
  validate :dates_are_coherent
  validate :revocation_is_coherent
  validate :rendered_text_matches, on: :create

  scope :ordered, -> { order(granted_at: :desc, id: :desc) }
  scope :revoked, -> { where.not(revoked_at: nil) }
  scope :active_at, ->(time) { where(revoked_at: nil).where(arel_table[:expires_at].gt(time)) }
  scope :expired_at, ->(time) { where(revoked_at: nil).where(arel_table[:expires_at].lteq(time)) }

  def self.kind_for(purpose_key)
    PURPOSE_KINDS[purpose_key.to_s]
  end

  def revoked?
    revoked_at.present?
  end

  def expired?(at = Time.current)
    expires_at.present? && expires_at <= at
  end

  def active?(at = Time.current)
    !revoked? && !expired?(at)
  end

  def status(at = Time.current)
    return "revoked" if revoked?

    expired?(at) ? "expired" : "active"
  end

  def revoke!(actor:, reason:)
    update!(revoked_at: Time.current, revoked_by: actor, revocation_reason: reason)
  end

  private

  # Terms are normalized once, before they're recorded; afterwards only the
  # revocation reason is.
  def normalize_fields
    self.revocation_reason = revocation_reason.to_s.strip.presence
    return unless new_record?

    %i[consent_kind purpose_key signature_method copy_delivery_channel disclosure_text_sha256 signer_ip_hash].each do |field|
      self[field] = self[field].to_s.strip.downcase.presence
    end
    %i[recipient_name disclosure_version signer_name signer_user_agent].each do |field|
      self[field] = self[field].to_s.strip.presence
    end
  end

  # Only a missing expiry defaults; an unparseable one stays blank and fails.
  def default_expiry
    return unless expires_at_before_type_cast.blank?

    self.expires_at ||= granted_at + DEFAULT_TERM if granted_at
  end

  def kind_matches_purpose
    expected = self.class.kind_for(purpose_key)
    return if expected.nil? || consent_kind.nil? || expected == consent_kind

    errors.add(:consent_kind, "must be #{expected} for #{purpose_key}")
  end

  def recipient_matches_kind
    if consent_kind == "disclosure" && recipient_name.blank?
      errors.add(:recipient_name, "is required for a Disclosure consent")
    elsif consent_kind == "use" && recipient_name.present?
      errors.add(:recipient_name, "must be blank for a Use consent")
    end
  end

  def scope_is_coherent
    errors.add(:tax_year, "must be blank when the consent covers one return") if tax_return_id && tax_year
    if CLIENT_WIDE_PURPOSES.include?(purpose_key) && (tax_return_id || tax_year)
      errors.add(:base, "A #{purpose_key} consent covers the whole client, not one year or return")
    end
    return if tax_return.nil? || tax_client_id.nil? || tax_return.tax_client_id == tax_client_id

    errors.add(:tax_return, "must be the client's return")
  end

  def signature_evidence_present
    case signature_method
    when "staff_offline"
      document = signature_evidence_document
      if paper_on_file
        errors.add(:paper_on_file, "is for a consent without a scan") if signature_evidence_document_id
      elsif document.nil?
        errors.add(:signature_evidence_document, "is required for a staff-entered consent")
      elsif document.organization_id != organization_id || document.tax_client_id != tax_client_id
        errors.add(:signature_evidence_document, "must be the same client's document")
      elsif !document.downloadable?
        errors.add(:signature_evidence_document, "must be a clean, undeleted vault file")
      elsif new_record? && evidence_backs_other_kind?
        errors.add(:signature_evidence_document, :kind_conflict,
          message: "already backs a #{consent_kind == 'use' ? 'Disclosure' : 'Use'} consent; record each kind on its own signed document")
      end
    when "portal_esign"
      errors.add(:paper_on_file, "is only for a staff-entered consent") if paper_on_file
      %i[signer_user_id signer_ip_hash signer_user_agent].each do |field|
        errors.add(field, "is required for a portal e-signed consent") if self[field].blank?
      end
    end
  end

  # One signed document backs Use or Disclosure consents, never both (26 CFR
  # §301.7216-3); guard_tax_return_consent_change refuses the same.
  def evidence_backs_other_kind?
    return false if consent_kind.nil?

    self.class.uncached do
      self.class.where(signature_evidence_document_id: signature_evidence_document_id).where.not(consent_kind: consent_kind).exists?
    end
  end

  def dates_are_coherent
    return if granted_at.nil?

    errors.add(:granted_at, "can't be in the future") if new_record? && granted_at > SIGNING_CLOCK_SKEW.from_now
    errors.add(:expires_at, "must be after the signing time") if expires_at && expires_at <= granted_at
    return if copy_delivered_at.nil?

    errors.add(:copy_delivered_at, "can't be before the signing time") if copy_delivered_at < granted_at
    errors.add(:copy_delivered_at, "can't be in the future") if new_record? && copy_delivered_at > SIGNING_CLOCK_SKEW.from_now
  end

  # A portal e-signed consent keeps the exact text the taxpayer signed (#985),
  # hashed into disclosure_text_sha256; a staff consent's signed copy is its
  # evidence document instead.
  def rendered_text_matches
    if signature_method != "portal_esign"
      errors.add(:rendered_disclosure_text, "is kept only for a portal e-signed consent") if rendered_disclosure_text
    elsif rendered_disclosure_text.blank?
      errors.add(:rendered_disclosure_text, "is required for a portal e-signed consent")
    elsif Digest::SHA256.hexdigest(rendered_disclosure_text) != disclosure_text_sha256
      errors.add(:rendered_disclosure_text, "must match disclosure_text_sha256")
    end
  end

  def revocation_is_coherent
    return if revoked_at.present? || (revoked_by_id.nil? && revocation_reason.nil?)

    errors.add(:revoked_at, "is required with a revoker or reason")
  end
end
