# frozen_string_literal: true

# PR 1b supplies an adapter with initial_status, scan(document:, storage:), and
# allowed?(document:, purpose:). Until then, no malware clearance is asserted.
#
# Enforcement is the single switch for every scan gate. Off (the default, and
# the Nov 22 pilot decision) keeps today's behavior: a gate refuses only
# pending, infected and error files, so not_scanned files stay usable. On, a
# gate and every list of usable files accept only clean files.
#
# Historical source downloads, timecard OCR, persisted invoice assistant images,
# persisted payroll intake documents, and retained QuickBooks cutover re-parsing
# are now gated. Remaining #967 switch-on prerequisites before enabling
# UPLOAD_SCAN_ENFORCEMENT:
# 1. Logo serving (tenant_logo_storage_service.rb, invoice_logo_storage_service.rb)
#    is still ungated.
# 2. Synchronous upload-parse flows (invoice_chat_sessions_controller.rb /
#    invoice_ai_attachment_content_service.rb, payroll_intake/preview_service.rb,
#    quickbooks_history/bundle_parser.rb) currently fail closed under enforcement;
#    they need upload -> scan -> parse or inline scanning before switch-on.
# 3. Raw timecard image pre-processing (timecards_controller.rb:73 runs
#    ImageMagick normalization on raw bytes before upload/scan).
#
# Turn enforcement on only with an adapter that actually scans and after the
# prerequisites above are addressed, or uploads stay blocked.
class ClientDocumentScanner
  class Blocked < StandardError; end
  class TransientError < StandardError; end
  class Noop
    def initial_status = "not_scanned"
    def scan(document:, storage:) = "not_scanned"
    def allowed?(document:, purpose:) = true
  end

  class_attribute :adapter, default: Noop.new
  class_attribute :enforcement, default: ActiveModel::Type::Boolean.new.cast(ENV.fetch("UPLOAD_SCAN_ENFORCEMENT", "false"))
  BLOCKED_STATUSES = %w[infected error pending].freeze
  PURPOSES = %i[download preview message_attachment intake].freeze
  SYNCHRONOUS_UPLOAD_ENFORCEMENT_ERROR =
    "This upload flow cannot process files while malware scan enforcement is enabled until async scanning is configured for it."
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

  # Synchronous upload-parse flows do not persist and scan before reading bytes.
  # While enforcement is off, allow them through (treating unsaved uploads as
  # not_scanned even during a monitor-only scanner rollout whose initial_status
  # is pending). While enforcement is on, fail closed with an accurate error
  # instead of asking the user to retry later.
  def self.ensure_synchronous_upload_allowed!(document, purpose: :intake)
    raise ArgumentError, "Unknown document use" unless PURPOSES.include?(purpose)
    raise Blocked, SYNCHRONOUS_UPLOAD_ENFORCEMENT_ERROR if enforcing?

    ensure_allowed!(document, purpose: purpose)
  end

  def self.terminal_block_message(status)
    case status.to_s
    when "infected"
      "This file failed the safety check and cannot be processed. Delete it and upload a clean file."
    when "not_scanned"
      "This file was not scanned and cannot be processed while malware scan enforcement is enabled. Delete it and upload the file again."
    else
      "This file could not complete the safety check and cannot be processed. Delete it and upload the file again."
    end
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
