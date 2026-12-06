# frozen_string_literal: true

class EmployeeSignedFormUpload < ApplicationRecord
  include ScannedUpload

  SWITCH_KEY = "hr.signed_form_uploads"
  FORM_KINDS = %w[w4 w9 i9].freeze
  FORM_SWITCH_KEYS = {
    "w4" => W4PaperEntryService::KEY,
    "w9" => W9Digital::KEY,
    "i9" => HrComplianceTasks::I9_KEY
  }.freeze
  ALLOWED_CONTENT_TYPES = %w[
    application/pdf
    image/png
    image/jpeg
    image/webp
  ].freeze
  SCAN_STATUSES = %w[not_scanned pending clean infected error].freeze
  # Paper W-4s recorded before W4-2b kept the source they were entered with.
  # Scans of those link too, and a new upload row records that they did.
  # Rows saved before the column existed hold NULL, which the append-only
  # trigger leaves in place; linked_to_legacy_source? derives theirs.
  LEGACY_PAPER_W4_SOURCES = %w[staff client_approved client_direct employee_creation].freeze
  PAPER_ELIGIBLE_W4_SOURCES = ([ "paper" ] + LEGACY_PAPER_W4_SOURCES).freeze
  MAX_FILE_SIZE = 10.megabytes
  MAX_NOTES_LENGTH = 500
  SHA256_PATTERN = /\A[0-9a-f]{64}\z/
  STORAGE_KEY_URL_PATTERN = %r{://}

  RETENTION_GUIDANCE = {
    "w4" => "Supplemental copy only. Keep the signed paper Form W-4 for at least 4 years after the tax is due or paid, whichever is later.",
    "i9" => "Supplemental copy only. Keep the signed paper Form I-9 for 3 years after hire or 1 year after termination, whichever is later.",
    "w9" => "Supplemental copy only. Keep the signed paper Form W-9 for at least 4 years after the related 1099-NEC return is due or paid."
  }.freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :uploaded_by, class_name: "User"
  belongs_to :employee_w4_election, optional: true
  belongs_to :employee_change_request, optional: true
  belongs_to :employee_i9_record, optional: true
  belongs_to :replaces_upload, class_name: "EmployeeSignedFormUpload", optional: true
  has_many :replacement_uploads, class_name: "EmployeeSignedFormUpload", foreign_key: :replaces_upload_id,
    inverse_of: :replaces_upload, dependent: :restrict_with_error
  # The row is append-only, so scanner results live on a separate table.
  has_one :scan_state, class_name: "EmployeeSignedFormUploadScan", inverse_of: :employee_signed_form_upload,
    dependent: :restrict_with_error

  validates :form_kind, presence: true, inclusion: { in: FORM_KINDS }
  validates :received_on, :legibility_confirmed_at, :original_filename, :content_type, :byte_size, :sha256, :storage_key, presence: true
  validates :original_filename, length: { maximum: 255 }
  validates :content_type, inclusion: { in: ALLOWED_CONTENT_TYPES }
  validates :byte_size, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_FILE_SIZE }
  validates :sha256, format: { with: SHA256_PATTERN }
  validates :storage_key, uniqueness: true
  validates :scan_status, inclusion: { in: SCAN_STATUSES }
  validates :notes, length: { maximum: MAX_NOTES_LENGTH }, allow_nil: true
  validates :form_year,
    numericality: { only_integer: true, greater_than_or_equal_to: 1987, less_than_or_equal_to: ->(_) { Date.current.year + 1 } },
    allow_nil: true

  validate :storage_key_must_not_be_a_url
  validate :company_matches_employee
  validate :uploader_belongs_to_company_organization
  validates :linked_to_legacy_source, inclusion: { in: [ true, false ], message: "must be recorded for a W-4 upload" },
    if: -> { form_kind == "w4" }, on: :create
  validate :target_link_matches_form_kind
  validate :replaces_upload_matches_worker_and_kind
  validate :received_on_not_in_future
  validate :notes_must_not_contain_identifiers

  before_update :prevent_mutation
  before_destroy :prevent_mutation
  # A real scanner starts uploads pending. The no-op scanner starts them
  # not_scanned and never creates scan state, so nothing here runs today.
  after_create :create_scan_state!, if: -> { scan_status != "not_scanned" }
  after_create_commit :enqueue_upload_scan, if: -> { scan_status == "pending" }

  scope :recent_first, -> { order(created_at: :desc, id: :desc) }
  scope :for_form_kind, ->(kind) { where(form_kind: kind) }

  def self.upload_scan_states = EmployeeSignedFormUploadScan.all
  def self.upload_scan_record_id(state) = state.employee_signed_form_upload_id

  def ensure_usable_for!(purpose = :download)
    ClientDocumentScanner.ensure_allowed!(self, purpose: purpose)
  end

  # The latest scanner result, or the status recorded at upload. A not_scanned
  # upload never gets a scan state row, so it skips the lookup.
  def upload_scan_status
    return scan_status if scan_status == "not_scanned"

    scan_state&.scan_status || scan_status
  end

  # Writes only the scan state row, never this append-only row, and records
  # the transition in the audit log.
  def record_scan_result!(from:, to:)
    self.class.transaction(requires_new: true) do
      recorded = EmployeeSignedFormUploadScan.where(employee_signed_form_upload_id: id, scan_status: from)
        .update_all(scan_status: to, updated_at: Time.current) == 1
      if recorded
        AuditLog.record!(
          company_id: company_id,
          action: "signed_form_upload#scan_result",
          record_type: self.class.name,
          record_id: id,
          event_category: "compliance",
          metadata: { form_kind: form_kind, from: from, to: to }
        )
      end
      recorded
    end
  end

  def scan_storage_keys
    [ storage_key ]
  end

  def download_filename
    sanitized = self.class.sanitize_filename(original_filename)
    return sanitized if sanitized.present?

    "signed-#{form_kind}-#{id}.#{default_extension}"
  end

  # What reports and the API show. A stored true/false stands; a row saved
  # before the flag existed (NULL) follows the source of its linked election.
  def linked_to_legacy_source?
    return linked_to_legacy_source unless linked_to_legacy_source.nil?

    employee_w4_election&.source.in?(LEGACY_PAPER_W4_SOURCES) || false
  end

  def retention_guidance
    RETENTION_GUIDANCE.fetch(form_kind)
  end

  def self.sanitize_filename(raw_name)
    name = raw_name.to_s.tr("\\", "/").split("/").last.to_s
    name = name.gsub(/[[:cntrl:]\u202A-\u202E\u2066-\u2069]/, "").strip
    return "" if name.blank? || %w[. ..].include?(name)

    return name if name.length <= 255

    ext = File.extname(name)
    stem = File.basename(name, ext).first(255 - ext.length)
    "#{stem}#{ext}"
  end

  private

  def create_scan_state!
    EmployeeSignedFormUploadScan.create!(company_id: company_id, employee_signed_form_upload: self, scan_status: scan_status)
  end

  def default_extension
    {
      "application/pdf" => "pdf",
      "image/png" => "png",
      "image/jpeg" => "jpg",
      "image/webp" => "webp"
    }.fetch(content_type, "bin")
  end

  def storage_key_must_not_be_a_url
    return if storage_key.blank?

    errors.add(:storage_key, "must be a private object key, never a URL") if storage_key.match?(STORAGE_KEY_URL_PATTERN)
  end

  def company_matches_employee
    return if company.blank? || employee.blank? || company_id == employee.company_id

    errors.add(:company, "must match the employee company")
  end

  def uploader_belongs_to_company_organization
    return if uploaded_by.blank? || company.blank?
    return if uploaded_by.organization_id == company.organization_id
    return if uploaded_by.super_admin? && uploaded_by.can_access_company?(company.id)

    errors.add(:uploaded_by, "must belong to the same organization")
  end

  def target_link_matches_form_kind
    case form_kind
    when "w4"
      unless [ employee_w4_election_id, employee_change_request_id ].compact.one?
        errors.add(:employee_w4_election_id, "select one W-4 election or request")
      end
      if employee_change_request_id.present? && !valid_paper_request?
        errors.add(:employee_change_request, "must be a paper W-4 request for the same company and employee")
      end
      errors.add(:employee_i9_record_id, "must be blank for a W-4 upload") if employee_i9_record_id.present?
      if employee_w4_election.present?
        unless employee_w4_election.company_id == company_id && employee_w4_election.employee_id == employee_id
          errors.add(:employee_w4_election, "must belong to the same company and employee")
        end
        unless employee_w4_election.source.in?(PAPER_ELIGIBLE_W4_SOURCES)
          errors.add(:employee_w4_election, "must be a paper or entered W-4 election")
        end
        if !linked_to_legacy_source.nil? &&
            linked_to_legacy_source != employee_w4_election.source.in?(LEGACY_PAPER_W4_SOURCES)
          errors.add(:linked_to_legacy_source, "must match whether the W-4 election predates paper entry")
        end
      end
    when "i9"
      errors.add(:employee_change_request_id, "must be blank for an I-9 upload") if employee_change_request_id.present?
      errors.add(:employee_i9_record_id, "is required for an I-9 upload") if employee_i9_record_id.blank?
      errors.add(:employee_w4_election_id, "must be blank for an I-9 upload") if employee_w4_election_id.present?
      errors.add(:linked_to_legacy_source, "applies only to W-4 uploads") if linked_to_legacy_source
      errors.add(:form_year, "applies only to W-4 uploads") if form_year.present?
      if employee_i9_record.present?
        unless employee_i9_record.company_id == company_id && employee_i9_record.employee_id == employee_id
          errors.add(:employee_i9_record, "must belong to the same company and employee")
        end
      end
    when "w9"
      errors.add(:employee_change_request_id, "must be blank for a W-9 upload") if employee_change_request_id.present?
      errors.add(:employee_w4_election_id, "must be blank for a W-9 upload") if employee_w4_election_id.present?
      errors.add(:employee_i9_record_id, "must be blank for a W-9 upload") if employee_i9_record_id.present?
      errors.add(:linked_to_legacy_source, "applies only to W-4 uploads") if linked_to_legacy_source
      errors.add(:form_year, "applies only to W-4 uploads") if form_year.present?
    end
  end

  def valid_paper_request?
    request = employee_change_request
    request && request.w4? && request.employee_w4_signature_id.nil? &&
      request.company_id == company_id && request.employee_id == employee_id
  end

  def replaces_upload_matches_worker_and_kind
    return if replaces_upload_id.blank?

    if id.present? && replaces_upload_id == id
      errors.add(:replaces_upload_id, "cannot reference the same upload")
      return
    end
    return if replaces_upload.blank?

    unless replaces_upload.company_id == company_id &&
        replaces_upload.employee_id == employee_id &&
        replaces_upload.form_kind == form_kind
      errors.add(:replaces_upload, "must belong to the same company, employee, and form kind")
    end
    if form_kind == "w4" && (replaces_upload.employee_w4_election_id != employee_w4_election_id ||
        replaces_upload.employee_change_request_id != employee_change_request_id)
      errors.add(:replaces_upload, "must belong to the same W-4 election or request")
    end
    if form_kind == "i9" && employee_i9_record_id.present? && replaces_upload.employee_i9_record_id != employee_i9_record_id
      errors.add(:replaces_upload, "must belong to the same I-9 record")
    end
  end

  def received_on_not_in_future
    return if received_on.blank?

    errors.add(:received_on, "can't be in the future") if received_on > PayrollBusinessClock.today
  end

  def notes_must_not_contain_identifiers
    return if notes.blank?

    HrTaskEvidence.reject_identifiers!(notes)
  rescue HrTaskWriter::Invalid => error
    errors.add(:notes, error.message)
  end

  def prevent_mutation
    errors.add(:base, "Signed form uploads are append-only and must be retained")
    throw :abort
  end
end
