# frozen_string_literal: true

class ClientDocument < ApplicationRecord
  include PortalInboxUpdates
  include ScannedUpload
  MAX_FILE_SIZE = 25.megabytes
  CATEGORIES = %w[
    payroll_source
    payroll_review
    employee_onboarding
    tax_notice
    filing_evidence
    direct_deposit
    identity
    insurance
    misc
  ].freeze
  ALLOWED_EXTENSIONS = %w[pdf png jpg jpeg webp txt csv doc docx xls xlsx].freeze
  ALLOWED_CONTENT_TYPES = %w[
    application/pdf
    application/msword
    application/vnd.ms-excel
    application/vnd.openxmlformats-officedocument.wordprocessingml.document
    application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
    image/jpeg
    image/png
    image/webp
    text/plain
    text/csv
  ].freeze
  ORIGINAL_INLINE_PREVIEW_EXTENSIONS = %w[pdf png jpg jpeg webp].freeze
  GENERATED_PREVIEW_EXTENSIONS = %w[doc docx xls txt].freeze
  # Shown as sheet tables read straight from the original (SpreadsheetPreview).
  SHEET_PREVIEW_EXTENSIONS = SpreadsheetPreview::SUPPORTED_EXTENSIONS
  SCAN_STATUSES = %w[not_scanned pending clean infected error].freeze
  PREVIEW_STATUSES = %w[pending processing ready failed not_required].freeze
  PAYROLL_LOADED = %w[applied partially_applied].freeze

  belongs_to :reviewed_by, class_name: "User", optional: true
  has_many :read_receipts, class_name: "PortalDocumentReadReceipt", dependent: :delete_all
  belongs_to :archived_by, class_name: "User", optional: true
  belongs_to :company
  belongs_to :employee, optional: true
  belongs_to :uploaded_by, class_name: "User", optional: true
  has_many :client_portal_messages, dependent: :restrict_with_error
  has_many :portal_message_attachments, dependent: :restrict_with_error
  has_many :employee_document_requirements, dependent: :restrict_with_error
  has_many :employee_document_requirement_events, dependent: :restrict_with_error
  has_many :payroll_filing_events, foreign_key: :evidence_document_id, dependent: :restrict_with_error
  has_many :external_original_filing_records, class_name: "PayrollFilingRecord", foreign_key: :external_original_document_id, dependent: :restrict_with_error
  has_many :agency_notice_documents, dependent: :restrict_with_error
  has_many :agency_notice_events, dependent: :restrict_with_error
  has_many :proof_fulfillment_steps, class_name: "PayPeriodFulfillmentStep", foreign_key: :proof_document_id,
    inverse_of: :proof_document, dependent: :restrict_with_error
  has_many :pay_period_fulfillment_step_events, dependent: :restrict_with_error
  has_many :w2c_ssa_external_original_batches, class_name: "W2cCorrectionBatch", foreign_key: :ssa_external_original_document_id, dependent: :restrict_with_error
  has_many :w2c_drt_external_original_batches, class_name: "W2cCorrectionBatch", foreign_key: :drt_external_original_document_id, dependent: :restrict_with_error
  has_many :payroll_submission_documents, dependent: :restrict_with_error
  has_many :employee_credentials, dependent: :restrict_with_error

  def submission_groups
    payroll_submission_documents.filter_map do |membership|
      submission = membership.submission
      next unless membership.company_id == company_id && submission.company_id == company_id && submission.period.company_id == company_id

      { id: submission.id, label: "Pay period files · #{submission.period.label} · revision #{submission.revision}", submitted_at: submission.submitted_at }
    end
  end

  validates :title, :category, :file_name, :file_key, :content_type, presence: true
  validates :uploaded_by, presence: true, on: :create
  validates :category, inclusion: { in: CATEGORIES }
  validates :file_size, numericality: { greater_than: 0 }
  validates :scan_status, inclusion: { in: SCAN_STATUSES }
  validates :preview_status, inclusion: { in: PREVIEW_STATUSES }

  before_destroy :protect_retained_evidence, prepend: true
  before_commit :ensure_link_scan_started
  after_create_commit :enqueue_scan

  scope :active, -> { where(archived_at: nil) }
  scope :recent_first, -> { order(created_at: :desc, id: :desc) }
  scope :client_visible, -> { where(visible_to_client: true) }
  # Files a person may attach to a message: shared with the client, not
  # archived and not held back by the safety check.
  scope :attachable, -> { ClientDocumentScanner.usable(active.client_visible) }

  def self.detected_content_type(file)
    ClientDocumentFileValidator.new(file).validate!
  end

  def self.upload_validation_errors(file)
    return [ "is required" ] unless file.present?

    ClientDocumentFileValidator.new(file).validate!
    []
  rescue ClientDocumentFileValidator::InvalidFile => e
    [ e.message ]
  end

  def archived?
    archived_at.present?
  end

  def hard_retained_evidence?
    evidence_retained? ||
      PayrollFilingEvent.where(company_id: company_id, evidence_document_id: id).exists? ||
      PayrollFilingRecord.where(company_id: company_id, external_original_document_id: id).exists? ||
      AgencyNoticeDocument.where(company_id: company_id, client_document_id: id).exists? ||
      AgencyNoticeEvent.where(company_id: company_id, client_document_id: id).exists? ||
      Form941xCorrection.where(company_id: company_id)
        .where("external_original_document_id = :id OR statute_extension_document_id = :id", id: id).exists? ||
      W2cCorrectionBatch.where(company_id: company_id)
        .where("ssa_external_original_document_id = :id OR drt_external_original_document_id = :id", id: id).exists? ||
      PayPeriodFulfillmentStep.where(company_id: company_id, proof_document_id: id).exists? ||
      PayPeriodFulfillmentStepEvent.where(company_id: company_id, client_document_id: id).exists?
  end

  def retained_evidence?
    hard_retained_evidence? || archived? || client_portal_messages.exists? || portal_message_attachments.exists? ||
      employee_document_requirements.exists? || employee_document_requirement_events.exists? ||
      payroll_submission_documents.exists? || payroll_submission_draft? || employee_credentials.exists?
  end

  # Hours and pay were loaded into a payroll from the files this one was sent
  # with, so it stays where people can open it.
  def used_in_payroll?
    payroll_submission_documents.any? do |membership|
      membership.submission.submission_imports.any? { |selection| PAYROLL_LOADED.include?(selection.payroll_import.status) }
    end
  end

  # Raised instead of archiving a file a payroll was built from.
  class UsedInPayroll < StandardError; end
  # Raised instead of archiving a file the client still needs for review.
  class SharedForReview < StandardError; end
  # Raised instead of archiving or deleting immutable compliance evidence.
  class RetainedEvidenceError < StandardError; end
  # An upload from create_for_link! reached commit without its scan started.
  class LinkScanNotStarted < StandardError; end

  def payroll_submission_draft?
    payroll_drafts_using_file.exists?
  end

  # A posted draft is what the client approves. Archiving would hide it from
  # them while the period still shows it, so posted draft files stay usable.
  def posted_payroll_draft?
    payroll_drafts_using_file.posted.exists?
  end

  def scan_storage_keys
    [ file_key ]
  end

  def ensure_usable_for!(purpose, staff_read: false)
    if archived? && !(staff_read && %i[download preview].include?(purpose))
      raise ClientDocumentScanner::Blocked, "This file has been archived. Contact #{company.payroll_firm_name} if you need it."
    end

    ClientDocumentScanner.ensure_allowed!(self, purpose: purpose)
  end

  # Upload-then-link flows. The link guards (validations and database
  # triggers) refuse a pending file, which is right for a file picked by id.
  # A file the request itself uploads is created not_scanned, linked, and then
  # handed to the scanner by start_scan_after_link! in the same transaction,
  # so it commits pending with its links and its scan queued. Every read still
  # goes through ensure_usable_for!, which refuses it until the scan is clean.
  def self.create_for_link!(**attributes)
    raise ArgumentError, "create_for_link! must run inside the linking transaction" unless connection.transaction_open?

    create!(**attributes, scan_status: "not_scanned").tap { |document| document.send(:awaiting_link_scan=, true) }
  end

  # Set only on the in-memory record create_for_link! returned. A document
  # loaded by id never carries it. Only a scanner that starts uploads pending
  # needs the shortcut; otherwise the file takes the usual gate, which keeps
  # refusing not_scanned when enforcement is on without a real scanner.
  def awaiting_link_scan?
    @awaiting_link_scan == true && scan_status == "not_scanned" && ClientDocumentScanner.adapter.initial_status == "pending"
  end

  # The link-time scan check: this request's own upload before its scan
  # starts, or a file that is usable now.
  def linkable_scan_status?
    awaiting_link_scan? || ClientDocumentScanner.usable_status?(scan_status)
  end

  def ensure_linkable!
    raise ClientDocumentScanner::Blocked, "This file has been archived. Contact #{company.payroll_firm_name} if you need it." if archived?
    return if awaiting_link_scan?

    ensure_usable_for!(:download, staff_read: false)
  end

  # The no-op scanner starts files not_scanned, so this changes nothing then.
  def start_scan_after_link!
    return unless @awaiting_link_scan

    self.awaiting_link_scan = false
    initial_status = ClientDocumentScanner.adapter.initial_status
    update!(scan_status: initial_status) unless initial_status == scan_status
  end

  def archive_or_destroy!(actor:)
    ModuleSwitch.with_open_locks(company, [], company_lock: "FOR NO KEY UPDATE") do
      with_lock do
        if posted_payroll_draft?
          raise SharedForReview, "This file is part of a draft shared with the client for review. Post a corrected draft instead of removing it."
        end
        if hard_retained_evidence?
          raise RetainedEvidenceError, "This file is retained compliance evidence and cannot be archived or deleted."
        end
        raise UsedInPayroll, "A payroll was built from this file, so it can't be deleted." if used_in_payroll?

        if retained_evidence?
          update!(archived_at: Time.current, archived_by: actor) unless archived?
          :archived
        else
          destroy!
          :deleted
        end
      end
    end
  end

  def retain_as_evidence!
    ModuleSwitch.with_open_locks(company, [], company_lock: "FOR NO KEY UPDATE") do
      with_lock do
        ensure_linkable!
        update!(evidence_retained: true) unless evidence_retained?
        self
      end
    end
  end

  def download_filename
    name = file_name.to_s.tr("\\", "/").split("/").last.to_s
    name = name.gsub(/[[:cntrl:]\u202A-\u202E\u2066-\u2069]/, "").strip
    name.presence || "document.bin"
  end

  def preview_ready?
    preview_status == "ready" && preview_file_key.present?
  end

  def preview_generation_required?
    GENERATED_PREVIEW_EXTENSIONS.include?(file_extension)
  end

  def preview_served_from_original?
    ORIGINAL_INLINE_PREVIEW_EXTENSIONS.include?(file_extension)
  end

  def sheet_preview?
    SHEET_PREVIEW_EXTENSIONS.include?(file_extension)
  end

  def preview_available?(staff_read: false)
    (staff_read || !archived?) && upload_scan_usable? && (preview_ready? || preview_served_from_original? || sheet_preview?)
  end

  def preview_filename
    return download_filename if preview_served_from_original?

    "#{File.basename(download_filename, ".*")}-preview.pdf"
  end

  def file_extension
    File.extname(file_name.to_s).delete(".").downcase
  end

  def self.initial_preview_status_for(file)
    extension = File.extname(file.original_filename.to_s).delete(".").downcase
    return "not_required" if ORIGINAL_INLINE_PREVIEW_EXTENSIONS.include?(extension) || SHEET_PREVIEW_EXTENSIONS.include?(extension)
    return "pending" if GENERATED_PREVIEW_EXTENSIONS.include?(extension)

    "failed"
  end
  private

  attr_writer :awaiting_link_scan

  def ensure_link_scan_started
    return unless @awaiting_link_scan == true && ClientDocumentScanner.adapter.initial_status == "pending"

    raise LinkScanNotStarted, "Call start_scan_after_link! before the upload's transaction commits"
  end

  def payroll_drafts_using_file
    PayrollSubmissionDraft.where(company_id: company_id).where("paycheck_document_id = :id OR direct_deposit_document_id = :id", id: id)
  end

  def protect_retained_evidence
    return unless retained_evidence?

    message = if hard_retained_evidence?
      "This file is retained compliance evidence and cannot be archived or deleted."
    else
      "This file is retained evidence. Archive it instead of deleting it."
    end
    errors.add(:base, message)
    throw :abort
  end

  def enqueue_scan
    ScanClientDocumentJob.perform_later(id) if scan_status == "pending"
  rescue StandardError => e
    # The upload transaction has committed. Keep the original and pending
    # state for scanner recovery; never let enqueue failure trigger blob cleanup.
    Rails.logger.error("Client document scan enqueue failed for #{id}: #{e.class}")
  end
end
