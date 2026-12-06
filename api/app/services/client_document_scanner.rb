# frozen_string_literal: true

# PR 1b supplies an adapter with initial_status, scan(document:, storage:), and
# allowed?(document:, purpose:). Until then, no malware clearance is asserted.
#
# Enforcement is the single switch for every scan gate. Off (the default, and
# the Nov 22 pilot decision) keeps today's behavior: a gate refuses only
# pending, infected and error files, so not_scanned files stay usable. On, a
# gate and every list of usable files accept only clean files. Some readers
# have no gate yet (timecard OCR, invoice assistant images, intake and
# historical import parsing, logo serving); PR #967 lists them as switch-on
# work. Turn it on only with an adapter that actually scans, or every upload
# stays blocked.
class ClientDocumentScanner
  class Blocked < StandardError; end
  class Noop
    def initial_status = "not_scanned"
    def scan(document:, storage:) = "not_scanned"
    def allowed?(document:, purpose:) = true
  end

  class_attribute :adapter, default: Noop.new
  class_attribute :enforcement, default: ActiveModel::Type::Boolean.new.cast(ENV.fetch("UPLOAD_SCAN_ENFORCEMENT", "false"))
  BLOCKED_STATUSES = %w[infected error pending].freeze
  PURPOSES = %i[download preview message_attachment intake].freeze
  # Uploads scanned by ScanUploadJob. Client documents keep their own job,
  # which also starts preview generation.
  SCANNED_UPLOAD_TYPES = %w[
    EmployeeSignedFormUpload ExpenseArtifact InvoiceChatMessage PayrollIntakeDocument
    HistoricalImportSourceFile Timecard Company InvoiceBillingProfile
  ].freeze

  def self.enforcing?
    enforcement == true
  end

  def self.usable_status?(status)
    enforcing? ? status == "clean" : !BLOCKED_STATUSES.include?(status)
  end

  # Narrows a relation with a scan_status column to the files a person may use.
  def self.usable(relation)
    enforcing? ? relation.where(scan_status: "clean") : relation.where.not(scan_status: BLOCKED_STATUSES)
  end

  def self.scanned_upload_model(type)
    raise ArgumentError, "Unknown scanned upload type" unless SCANNED_UPLOAD_TYPES.include?(type)

    type.constantize
  end

  def self.ensure_allowed!(document, purpose:)
    raise ArgumentError, "Unknown document use" unless PURPOSES.include?(purpose)
    return if usable_status?(document.upload_scan_status) && adapter.allowed?(document: document, purpose: purpose)

    raise Blocked, "This file is not available yet. Its safety check must finish before it can be used. Please try again later or contact Cornerstone."
  end

  # Returns true only when this scan recorded the result. Recovery can start a
  # second scan of the same file, so a result is kept only if no other scan
  # changed the status after this one started.
  def self.scan!(document, storage: R2StorageService.new)
    started_from = document.upload_scan_status
    begin
      status = adapter.scan(document: document, storage: storage).to_s
      raise ArgumentError, "Invalid scanner result" unless ClientDocument::SCAN_STATUSES.include?(status)

      settle!(document, from: started_from, to: status)
    rescue StandardError
      settle!(document, from: started_from, to: "error")
      raise
    end
  end

  def self.settle!(document, from:, to:)
    recorded = document.record_scan_result!(from: from, to: to)
    document.reload
    recorded
  end
  private_class_method :settle!
end
