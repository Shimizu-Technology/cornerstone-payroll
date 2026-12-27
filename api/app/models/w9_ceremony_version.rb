# frozen_string_literal: true

# Global, immutable Form W-9 (Rev. March 2024) Part II certification text and
# electronic signing program notice (counsel tracker item 12c). Approval inserts
# a new row (w9_ceremony:approve) with either Guam DRT's confirmation or our
# recorded in-house position; existing rows cannot change. An in-house position
# never goes in the DRT fields.
class W9CeremonyVersion < ApplicationRecord
  DRAFT_VERSION = "2024-03-draft-1"
  STATUSES = %w[draft approved].freeze

  validates :version, :form_revision, :certification_text, :program_notice, :digest, presence: true
  validates :version, uniqueness: true, length: { maximum: 80 }
  validates :status, inclusion: { in: STATUSES }
  validates :digest, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :approved_at, :approval_reference, presence: true, if: :approved?
  validates :approved_at, :approval_reference, absence: true, unless: :approved?
  validate :drt_confirmation_pair
  validate :in_house_position_pair

  before_validation :compute_digest, on: :create

  scope :latest_first, -> { order(created_at: :desc, id: :desc) }

  def readonly?
    persisted? || super
  end

  def approved?
    status == "approved"
  end

  def drt_confirmed?
    drt_confirmed_at.present? && drt_confirmation_reference.present?
  end

  def in_house_position?
    in_house_position_at.present? && in_house_position_reference.present?
  end

  # Real companies require approved wording (tracker item 12c) and either DRT's
  # confirmation or a recorded in-house position. Demo companies may exercise
  # draft wording.
  def usable_for_company?(company)
    return true if company&.demo?

    approved? && (drt_confirmed? || in_house_position?)
  end

  def self.digest_for(certification_text:, program_notice:, form_revision: W9Digital::FORM_REVISION)
    canonical = "#{form_revision}\n#{certification_text}\n#{program_notice}"
    Digest::SHA256.hexdigest(canonical)
  end

  # DRT's own confirmation outranks our in-house position, and either outranks
  # an approval that records neither, however recent.
  def self.current
    approved = where(status: "approved").latest_first
    approved.where.not(drt_confirmed_at: nil).first ||
      approved.where.not(in_house_position_at: nil).first ||
      approved.first ||
      latest_first.first
  end

  # Whether signing online is allowed for this company now, read only: what
  # usable_for_company? would answer for the version ensure_draft! returns,
  # without its insert. With no version yet, that would be a new draft, which
  # only a demo company may use.
  def self.usable_now_for?(company)
    version = current
    version ? version.usable_for_company?(company) : company&.demo? == true
  end

  def self.ensure_draft!
    current || begin
      edition = W9FormEdition.current
      find_or_create_by!(version: DRAFT_VERSION) do |record|
        record.form_revision = edition.revision
        record.certification_text = edition.certification_text
        record.program_notice = edition.draft_program_notice
        record.status = "draft"
      end
    rescue ActiveRecord::RecordNotUnique
      find_by!(version: DRAFT_VERSION)
    end
  end

  private

  def compute_digest
    return if certification_text.blank? || program_notice.blank?

    self.digest = self.class.digest_for(
      certification_text: certification_text,
      program_notice: program_notice,
      form_revision: form_revision.presence || W9Digital::FORM_REVISION
    )
  end

  def drt_confirmation_pair
    if drt_confirmed_at.present? != drt_confirmation_reference.present?
      errors.add(:drt_confirmation_reference, "must be recorded together with DRT confirmation timestamp")
    end
  end

  def in_house_position_pair
    if in_house_position_at.present? != in_house_position_reference.present?
      errors.add(:in_house_position_reference, "must be recorded together with in-house position timestamp")
    end
  end
end
