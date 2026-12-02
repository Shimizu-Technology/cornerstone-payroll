# frozen_string_literal: true

# Global, immutable Form W-9 (Rev. March 2024) Part II certification text and
# electronic signing program notice (counsel tracker item 12c). Counsel
# approval and DRT confirmation insert a new row; existing rows cannot change.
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

  # Real companies require counsel-approved wording (tracker item 12c) and
  # recorded DRT confirmation. Demo companies may exercise draft wording.
  def usable_for_company?(company)
    return true if company&.demo?

    approved? && drt_confirmed?
  end

  def self.digest_for(certification_text:, program_notice:, form_revision: W9Digital::FORM_REVISION)
    canonical = "#{form_revision}\n#{certification_text}\n#{program_notice}"
    Digest::SHA256.hexdigest(canonical)
  end

  def self.current
    where(status: "approved").where.not(drt_confirmed_at: nil).latest_first.first ||
      where(status: "approved").latest_first.first ||
      latest_first.first
  end

  def self.fallback_draft
    edition = W9FormEdition.current
    new(
      version: DRAFT_VERSION,
      form_revision: edition.revision,
      certification_text: edition.certification_text,
      program_notice: edition.draft_program_notice,
      status: "draft",
      digest: digest_for(
        certification_text: edition.certification_text,
        program_notice: edition.draft_program_notice,
        form_revision: edition.revision
      )
    )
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
end
