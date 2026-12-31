# frozen_string_literal: true

# A file in the private Tax Documents Vault (#973), on one Tax return and its
# client. Staff uploads start hidden from the client (client_visible false)
# and pending in quarantine; ScanTaxReturnDocumentJob moves a clean file into
# the vault. Only a clean, undeleted file is ever downloadable. A portal
# session sees only the client's client_visible, undeleted files that scanned
# clean, plus its own portal uploads in any scan state so it can follow their
# scan (the tax_portal_select policy enforces the same in SQL, #984).
#
# Deleting tombstones the row (deleted_at) and removes its stored objects;
# the row itself is never removed. TaxReturnDocumentGuards keeps scan state
# and file identity out of every runtime caller's reach.
#
# A public intake upload (#987) is staged on its TaxIntakeSubmission with no
# client or return until staff review attaches it (TaxIntakeReview).
class TaxReturnDocument < ApplicationRecord
  include TaxPracticeRecord

  MAX_MB = 50
  MAX_BYTES = MAX_MB.megabytes
  CATEGORIES = %w[
    w2 1099 1099_int 1099_div id prior_return draft_return final_return tax_notice organizer supporting_statement other
  ].freeze
  SCAN_STATUSES = ClientDocument::SCAN_STATUSES
  DOWNLOADABLE_STATUS = "clean"
  UPLOAD_SOURCES = %w[staff portal public_intake legacy_import].freeze

  belongs_to :tax_client, optional: true
  belongs_to :tax_return, optional: true
  belongs_to :tax_intake_submission, optional: true
  belongs_to :uploaded_by, class_name: "User", optional: true
  belongs_to :deleted_by, class_name: "User", optional: true

  attr_readonly :tax_client_id, :tax_return_id, :tax_intake_submission_id, :checksum_sha256, :byte_size, :content_type,
    :filename, :upload_source

  before_validation :normalize_fields

  validates :category, inclusion: { in: CATEGORIES }
  validates :scan_status, inclusion: { in: SCAN_STATUSES }
  validates :upload_source, inclusion: { in: UPLOAD_SOURCES }
  validates :filename, presence: true, length: { maximum: 255 }
  validates :content_type, inclusion: { in: ClientDocumentFileValidator::TYPES.values.uniq }
  validates :byte_size, numericality: { only_integer: true, in: 1..MAX_BYTES }
  validates :checksum_sha256, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :description, length: { maximum: 500 }
  validates :client_visible, inclusion: { in: [ true, false ] }
  validates :tax_return, :tax_client, presence: true, unless: :staged?
  validates :tax_return_id, :tax_client_id, absence: true, if: :staged?
  validates :upload_source, inclusion: { in: [ "public_intake" ] }, if: :tax_intake_submission_id?
  validates :byte_size, numericality: { less_than_or_equal_to: TaxIntakeSubmission::MAX_FILE_BYTES }, if: :tax_intake_submission_id?
  validate { parent_in_same_organization(:tax_return) }
  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:tax_intake_submission) }
  validate :client_matches_return

  scope :live, -> { where(deleted_at: nil) }
  scope :ordered, -> { order(:id) }
  scope :staged, -> { where(tax_return_id: nil).where.not(tax_intake_submission_id: nil) }
  # What a portal session may download.
  scope :portal_visible, -> { live.where(client_visible: true, scan_status: DOWNLOADABLE_STATUS) }
  # What a portal session may list; the database policy adds the same rule.
  scope :portal_listed, lambda {
    live.where(client_visible: true).merge(where(scan_status: DOWNLOADABLE_STATUS).or(where(upload_source: "portal")))
  }

  def deleted?
    deleted_at.present?
  end

  # A public intake upload not yet attached to a client's return.
  def staged?
    tax_intake_submission_id.present? && tax_return_id.nil?
  end

  # The storage namespace for this document's keys: its return, or its intake
  # submission while staged.
  def storage_namespace
    staged? ? { tax_intake_submission_id: tax_intake_submission_id } : { tax_return_id: tax_return_id }
  end

  # Only a clean file that made it into the vault is ever served.
  def downloadable?
    !deleted? && scan_status == DOWNLOADABLE_STATUS && storage_key.present?
  end

  # Where a scanner reads the file: quarantine only.
  def scan_storage_keys
    [ quarantine_key ].compact
  end

  private

  def normalize_fields
    self.category = category.to_s.strip.downcase.presence || "other"
    self.description = description.to_s.strip.presence
  end

  def client_matches_return
    return if tax_return.nil? || tax_client_id.nil? || tax_return.tax_client_id == tax_client_id

    errors.add(:tax_client, "must be the return's client")
  end
end
