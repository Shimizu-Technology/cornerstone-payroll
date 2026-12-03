# frozen_string_literal: true

class W4CeremonyVersion < ApplicationRecord
  CEREMONY_KINDS = %w[self_service assisted_in_person].freeze

  belongs_to :company

  scope :for_kind, ->(kind) { where(ceremony_kind: kind) }

  validates :version, :text, presence: true
  validates :version, uniqueness: { scope: :company_id }
  validates :ceremony_kind, inclusion: { in: CEREMONY_KINDS }
  validates :status, inclusion: { in: %w[draft approved] }
  validates :approved_at, :approval_reference, presence: true, if: -> { status == "approved" }
  validates :approved_at, :approval_reference, absence: true, if: -> { status == "draft" }
  before_validation :digest_text, on: :create

  def readonly?
    persisted? || super
  end

  private

  def digest_text
    self.digest = Digest::SHA256.hexdigest(text) if text
  end
end
