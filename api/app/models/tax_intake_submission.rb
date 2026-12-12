# frozen_string_literal: true

require Rails.root.join("db/migrate/support/tax_intake_guards")

# A staged Public Personal Tax Intake submission (#987). An anonymous visitor
# creates one inside TenantScope.with_public_tax_intake under a uuid Rails
# generates first; it never creates or changes a tax client or return. The
# questionnaire is an Active Record encrypted JSON payload. Its upload token
# is stored only as a SHA-256 digest, lasts 24 hours and is revoked the moment
# staff review it (approve_new, merge, keep_separate or reject), which moves
# any bank details onto the client and scrubs them from the payload.
#
# TaxIntakeGuards and the tax_intake_* policies enforce the same lifecycle in
# PostgreSQL.
class TaxIntakeSubmission < ApplicationRecord
  include TaxPracticeRecord

  STATUSES = TaxIntakeGuards::STATUSES
  PENDING_STATUS = "pending_review"
  CLIENT_STATUSES = TaxIntakeGuards::CLIENT_STATUSES
  SOURCES = TaxIntakeGuards::SOURCES
  MAX_FILES = 15
  MAX_TOTAL_BYTES = 100.megabytes
  MAX_FILE_MB = 25
  MAX_FILE_BYTES = MAX_FILE_MB.megabytes
  UPLOAD_TOKEN_TTL = 24.hours
  # Anonymous uploads: PDFs and photos only.
  UPLOAD_CONTENT_TYPES = %w[application/pdf image/png image/jpeg].freeze
  BANK_FIELDS = %w[bank_routing_number bank_account_number].freeze

  serialize :payload, coder: JSON
  encrypts :payload

  belongs_to :tax_client, optional: true
  belongs_to :tax_return, optional: true
  belongs_to :matched_tax_client, class_name: "TaxClient", optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true
  has_many :documents, class_name: "TaxReturnDocument", dependent: :restrict_with_error

  attr_readonly :source, :submitted_at, :upload_token_digest, :upload_token_expires_at

  validates :status, inclusion: { in: STATUSES }
  validates :source, inclusion: { in: SOURCES }
  validates :upload_token_digest, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :upload_files_count, numericality: { only_integer: true, in: 0..MAX_FILES }
  validates :upload_bytes_total, numericality: { only_integer: true, in: 0..MAX_TOTAL_BYTES }
  validates :submitted_at, :upload_token_expires_at, presence: true
  validate :payload_is_object

  scope :pending_review, -> { where(status: PENDING_STATUS) }
  scope :newest_first, -> { order(submitted_at: :desc, id: :desc) }

  def pending_review?
    status == PENDING_STATUS
  end

  # Whether the anonymous visitor may still upload with this submission's token.
  def upload_open?(now = Time.current)
    pending_review? && upload_token_revoked_at.nil? && upload_token_expires_at > now
  end

  def upload_room?(byte_size)
    upload_files_count < MAX_FILES && upload_bytes_total + byte_size <= MAX_TOTAL_BYTES
  end

  def bank_details?
    BANK_FIELDS.any? { |field| payload.is_a?(Hash) && payload[field].present? }
  end

  # The payload without bank numbers, noting that they moved (or were dropped).
  def scrubbed_payload
    payload.to_h.except(*BANK_FIELDS).merge("bank_details_scrubbed" => true)
  end

  private

  def payload_is_object
    errors.add(:payload, "must be a JSON object") unless payload.is_a?(Hash)
  end
end
