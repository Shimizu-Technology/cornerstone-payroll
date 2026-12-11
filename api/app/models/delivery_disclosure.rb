# frozen_string_literal: true

require "digest"

# Versioned electronic-delivery disclosure texts (M4-6).
#
# Persisted disclosure rows are immutable (enforced by both #readonly? and the
# delivery_disclosures_immutable database trigger). Counsel approval or wording
# replacement ALWAYS inserts a new version row rather than mutating an existing
# draft or published row, so every historical DeliveryConsent stays pinned to the
# exact wording and status the employee saw.
class DeliveryDisclosure < ApplicationRecord
  KINDS = %w[pay_statements w2gu].freeze
  STATUSES = %w[draft approved].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  has_many :delivery_consents, dependent: :restrict_with_exception

  before_validation :compute_digest, on: :create

  validates :kind, presence: true, inclusion: { in: KINDS }
  validates :version, presence: true, uniqueness: { scope: :kind }
  validates :title, presence: true
  validates :text, presence: true
  validates :digest, presence: true, format: { with: DIGEST_PATTERN }
  validates :status, presence: true, inclusion: { in: STATUSES }
  validate :digest_matches_text

  scope :for_kind, ->(kind) { where(kind: kind.to_s) }
  scope :published, -> { where.not(published_at: nil) }
  scope :approved, -> { where(status: "approved") }
  scope :draft, -> { where(status: "draft") }
  scope :latest_first, -> { order(published_at: :desc, id: :desc) }
  # A row recorded ahead of its published_at (an effective date set when
  # publishing) waits for that time; any other row is in effect as recorded.
  scope :in_effect, ->(at = Time.current) { published.where(published_at: ..at).or(published.where("published_at <= created_at")) }

  def readonly?
    persisted?
  end

  def self.digest_for(text)
    Digest::SHA256.hexdigest(text.to_s)
  end

  # The latest disclosure in effect for a kind, approved or not. Publishing an
  # EmployeeLegalText may set a future published_at (its effective date).
  def self.current_for(kind, at: Time.current)
    for_kind(kind).in_effect(at).latest_first.first
  end

  def approved?
    status == "approved"
  end

  def draft?
    status == "draft"
  end

  private

  def compute_digest
    self.digest = self.class.digest_for(text) if digest.blank? && text.present?
  end

  def digest_matches_text
    return if text.blank? || digest.blank?

    expected = self.class.digest_for(text)
    errors.add(:digest, "must match SHA-256 digest of text") unless digest == expected
  end
end
