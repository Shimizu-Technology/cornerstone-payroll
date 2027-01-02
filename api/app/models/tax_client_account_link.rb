# frozen_string_literal: true

require "digest"
require "securerandom"

# Cross-org-capable multi-account link between a Payroll/Portal User login and
# an organization's TaxClient profile (#983).
#
# Stored in RLS_TAX_PROTECTED_TABLES (never Payroll PROTECTED_TABLES). Links
# activate strictly through single-use invite redemption (never auto-linked by
# email), and any non-self relationship requires a recorded authorization basis
# before activation (enforced in both Ruby and PostgreSQL CHECK constraints).
class TaxClientAccountLink < ApplicationRecord
  include TaxPracticeRecord

  RELATIONSHIPS = %w[self spouse parent authorized_representative business_owner].freeze
  STATUSES = %w[invited active revoked].freeze
  NON_SELF_AUTHORIZATION_BASES = %w[
    joint_return_spouse form_2848_poa form_8821 entity_officer sec_7216_disclosure_consent
  ].freeze
  AUTHORIZATION_BASES = ([ "self" ] + NON_SELF_AUTHORIZATION_BASES).freeze
  # email: every status email. action_needed: only when the client has
  # something to do or the return is ready (TaxReturns::StageNotice decides).
  NOTIFICATION_PREFERENCES = %w[email action_needed none].freeze
  SHA256 = /\A[0-9a-f]{64}\z/
  DEFAULT_INVITE_LIFETIME = 14.days

  # Non-PII summary returned by SECURITY DEFINER tax_portal_links_for_user.
  PortalLinkSummary = Data.define(
    :id, :organization_id, :organization_name, :portal_host_label,
    :tax_client_id, :user_id, :relationship, :authorization_basis,
    :notification_preference, :accepted_at
  ) do
    def portal_url(env: ENV)
      TaxPortalOriginRegistry.portal_origin(portal_host_label, env: env)
    end
  end

  # Single-use invite metadata returned by SECURITY DEFINER tax_portal_invite_by_digest.
  InviteLookup = Data.define(
    :id, :organization_id, :organization_name, :portal_host_label,
    :tax_client_id, :relationship, :authorization_basis,
    :tax_return_consent_id, :authority_document_id, :invited_email,
    :invite_expires_at, :notification_preference
  )

  belongs_to :tax_client
  belongs_to :user, optional: true
  belongs_to :tax_return_consent, optional: true
  belongs_to :authority_document, class_name: "TaxReturnDocument", optional: true
  belongs_to :invited_by, class_name: "User", optional: true
  belongs_to :revoked_by, class_name: "User", optional: true

  attr_readonly :tax_client_id

  before_validation :normalize_fields

  validates :relationship, inclusion: { in: RELATIONSHIPS }
  validates :status, inclusion: { in: STATUSES }
  validates :authorization_basis, inclusion: { in: AUTHORIZATION_BASES }, allow_nil: true
  validates :notification_preference, inclusion: { in: NOTIFICATION_PREFERENCES }
  validates :invite_token_digest, format: { with: SHA256 }, allow_nil: true
  validates :replaced_invite_token_digest, format: { with: SHA256 }, allow_nil: true
  validates :invited_email, length: { maximum: 320 }, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_nil: true
  validates :revocation_reason, length: { maximum: 500 }, allow_nil: true
  validates :authorization_notes, length: { maximum: 2_000 }, allow_nil: true

  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:tax_return_consent) }
  validate { parent_in_same_organization(:authority_document) }
  validate :relationship_and_basis_aligned
  validate :non_self_active_requires_basis
  validate :sec_7216_consent_requirements
  validate :authority_document_matches_client
  validate :lifecycle_fields_coherent
  validate :invite_token_pair_coherent

  scope :invited, -> { where(status: "invited") }
  scope :active, -> { where(status: "active") }
  scope :revoked, -> { where(status: "revoked") }

  def self.generate_invite_token
    raw = SecureRandom.hex(32)
    [ raw, digest_token(raw) ]
  end

  def self.digest_token(raw_token)
    cleaned = raw_token.to_s.strip
    return nil if cleaned.empty?

    Digest::SHA256.hexdigest(cleaned)
  end

  # Reads all active Tax Client Portal links for a user across active
  # organizations with org.tax_practice.client_portal switched on, uncached,
  # via SECURITY DEFINER tax_portal_links_for_user. Never returns taxpayer PII.
  def self.active_links_for_user(user_id)
    return [] if user_id.blank?

    sql = sanitize_sql_array([
      "SELECT id, organization_id, organization_name, portal_host_label, tax_client_id, " \
      "user_id, relationship, authorization_basis, notification_preference, accepted_at " \
      "FROM tax_portal_links_for_user(?)",
      Integer(user_id)
    ])
    rows = uncached { connection.select_all(sql).to_a }
    rows.map { |row| PortalLinkSummary.new(**row.symbolize_keys.slice(*PortalLinkSummary.members)) }
  end

  # Which of these links open the portal right now, by the same function that
  # lets a person in, so a page can't call somebody in who would be refused
  # (an ended or expired consent, a login turned off).
  def self.ids_with_access(links)
    user_ids = links.select { |link| link.status == "active" }.filter_map(&:user_id).uniq
    return Set.new if user_ids.empty?

    sql = sanitize_sql_array([
      "SELECT access.id FROM unnest(ARRAY[?]::bigint[]) AS person(id) " \
      "CROSS JOIN LATERAL tax_portal_links_for_user(person.id) access WHERE access.id IN (?)",
      user_ids, links.map(&:id)
    ])
    uncached { connection.select_values(sql) }.map(&:to_i).to_set
  end

  def self.active_link_for_user_in_organization?(user_id:, organization_id:)
    return false if user_id.blank? || organization_id.blank?

    target_org_id = Integer(organization_id)
    active_links_for_user(user_id).any? { |link| link.organization_id == target_org_id }
  end

  # Reads the single unexpired, unredeemed invited link matching a SHA-256
  # digest, uncached, via SECURITY DEFINER tax_portal_invite_by_digest.
  def self.lookup_invite_by_digest(token_digest)
    digest = token_digest.to_s.strip.downcase
    return nil unless digest.match?(SHA256)

    sql = sanitize_sql_array([
      "SELECT id, organization_id, organization_name, portal_host_label, tax_client_id, " \
      "relationship, authorization_basis, tax_return_consent_id, authority_document_id, " \
      "invited_email, invite_expires_at, notification_preference " \
      "FROM tax_portal_invite_by_digest(?)",
      digest
    ])
    row = uncached { connection.select_one(sql) }
    row && InviteLookup.new(**row.symbolize_keys.slice(*InviteLookup.members))
  end

  # The organization of the link this raw token belonged to, when that
  # link was replaced by a newer invitation that can still be used right
  # now: a waiting, unexpired, unrevoked self invitation for the same
  # client, which is neither archived nor the firm's internal client.
  # Otherwise nil, so the caller gives the same denial as any dead link.
  # A narrow read in the audited Tax system scope, run only once the live
  # lookup or the locked check has refused the token; optionally limited to
  # the portal host's organization. Never returns the link or its client.
  def self.replaced_invite_organization_id(token_digest, organization_id: nil)
    digest = token_digest.to_s.strip.downcase
    return nil unless digest.match?(SHA256)

    TenantScope.as_tax_system(reason: "Check a replaced Tax Client Portal invitation", actor: "tax_portal_invite_redemption",
      organization_id: organization_id, action: "tax_portal_invitations#replaced_lookup") do
      uncached do
        predecessors = where(replaced_invite_token_digest: digest, relationship: "self")
        predecessors = predecessors.where(organization_id: organization_id) if organization_id
        predecessor = predecessors.order(:id).first
        predecessor && live_successor?(predecessor) ? predecessor.organization_id : nil
      end
    end
  end

  def self.live_successor?(predecessor)
    eligible_client = TaxClient.where(id: predecessor.tax_client_id, organization_id: predecessor.organization_id,
      archived_at: nil, system_kind: nil).exists?
    eligible_client && invited.where(organization_id: predecessor.organization_id, tax_client_id: predecessor.tax_client_id,
      relationship: "self", user_id: nil, revoked_at: nil)
      .where.not(invite_token_digest: nil).where(arel_table[:invite_expires_at].gt(Time.current)).exists?
  end
  private_class_method :live_successor?

  # On acceptance of a client's self invitation, its predecessors (the
  # client's self links that a newer invitation replaced) read as used, not
  # replaced. Other clients' and non-self links are left alone.
  def self.clear_replaced_markers!(link)
    return unless link.self_relationship?

    where(organization_id: link.organization_id, tax_client_id: link.tax_client_id, relationship: "self")
      .where.not(replaced_invite_token_digest: nil).update_all(replaced_invite_token_digest: nil, updated_at: Time.current)
  end

  def invited?
    status == "invited"
  end

  def active?
    status == "active"
  end

  def revoked?
    status == "revoked"
  end

  def self_relationship?
    relationship == "self"
  end

  # A link revoked because a newer invitation replaced it (replaced: true)
  # keeps its old token digest as replaced_invite_token_digest, so that old
  # link can say so; any other revocation clears it.
  def revoke!(actor:, reason: nil, replaced: false)
    # An ordinary cancellation leaves no "replaced" hint behind (a link
    # reissued in place carries its predecessor's digest until then).
    self.replaced_invite_token_digest = replaced ? invite_token_digest.presence : nil
    update!(
      status: "revoked",
      revoked_at: Time.current,
      revoked_by: actor,
      revocation_reason: reason,
      invite_token_digest: nil,
      invite_expires_at: nil
    )
  end

  private

  def normalize_fields
    %i[relationship status authorization_basis notification_preference invite_token_digest replaced_invite_token_digest].each do |field|
      self[field] = self[field].to_s.strip.downcase.presence
    end
    self.invited_email = invited_email.to_s.strip.downcase.presence
    self.revocation_reason = revocation_reason.to_s.strip.presence
    self.authorization_notes = authorization_notes.to_s.strip.presence
  end

  def relationship_and_basis_aligned
    return if relationship.blank? || authorization_basis.blank?

    if self_relationship? && authorization_basis != "self"
      errors.add(:authorization_basis, "must be blank or self for a self relationship")
    elsif !self_relationship? && authorization_basis == "self"
      errors.add(:authorization_basis, "cannot be self for a non-self relationship")
    end
  end

  def non_self_active_requires_basis
    return unless active? && !self_relationship?
    return if NON_SELF_AUTHORIZATION_BASES.include?(authorization_basis)

    errors.add(:authorization_basis, "is required before activating a non-self portal link")
  end

  def sec_7216_consent_requirements
    if tax_return_consent.present? && tax_client_id.present? && tax_return_consent.tax_client_id != tax_client_id
      errors.add(:tax_return_consent, "must belong to the same tax client")
    end
    return unless active? && authorization_basis == "sec_7216_disclosure_consent"

    if tax_return_consent.blank?
      errors.add(:tax_return_consent, "is required for sec_7216_disclosure_consent authorization")
    elsif tax_return_consent.consent_kind != "disclosure" || tax_return_consent.purpose_key != "portal_third_party_access"
      errors.add(:tax_return_consent, "must be a portal_third_party_access Disclosure consent")
    elsif !tax_return_consent.active?
      errors.add(:tax_return_consent, "must be active and unexpired")
    end
  end

  def authority_document_matches_client
    return if authority_document.blank? || tax_client_id.blank?
    return if authority_document.tax_client_id == tax_client_id

    errors.add(:authority_document, "must belong to the same tax client")
  end

  def lifecycle_fields_coherent
    case status
    when "invited"
      errors.add(:user_id, "must be blank while invited") if user_id.present?
      errors.add(:accepted_at, "must be blank while invited") if accepted_at.present?
      errors.add(:revoked_at, "must be blank while invited") if revoked_at.present?
      errors.add(:revoked_by_id, "must be blank while invited") if revoked_by_id.present?
      errors.add(:revocation_reason, "must be blank while invited") if revocation_reason.present?
    when "active"
      errors.add(:user_id, "is required for an active link") if user_id.blank?
      errors.add(:accepted_at, "is required for an active link") if accepted_at.blank?
      errors.add(:revoked_at, "must be blank for an active link") if revoked_at.present?
      errors.add(:revoked_by_id, "must be blank for an active link") if revoked_by_id.present?
      errors.add(:revocation_reason, "must be blank for an active link") if revocation_reason.present?
      errors.add(:invite_token_digest, "must be cleared once active") if invite_token_digest.present?
      errors.add(:invite_expires_at, "must be cleared once active") if invite_expires_at.present?
    when "revoked"
      errors.add(:revoked_at, "is required for a revoked link") if revoked_at.blank?
      errors.add(:invite_token_digest, "must be cleared once revoked") if invite_token_digest.present?
      errors.add(:invite_expires_at, "must be cleared once revoked") if invite_expires_at.present?
    end
  end

  def invite_token_pair_coherent
    return if invite_token_digest.nil? == invite_expires_at.nil?

    errors.add(:invite_expires_at, "must be present whenever an invite token digest is set")
  end
end
