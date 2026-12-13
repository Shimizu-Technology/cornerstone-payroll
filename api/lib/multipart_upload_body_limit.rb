# frozen_string_literal: true

require "json"
require "tempfile"

# Cap the entire multipart body before Rack creates per-part tempfiles.
# Controller and service validators still enforce their file and bundle limits.
class MultipartUploadBodyLimit
  EMPLOYEE_LOGO_PATH = %r{\A/(?:admin|client)/employee_app_settings/logo\z}
  EMPLOYEE_LOGO_BODY_BYTES = 1_572_864 # Existing 1 MiB file plus 512 KiB overhead.
  EMPLOYEE_LOGO_TOO_LARGE = "The logo must be 1 MB or smaller. Export a smaller PNG or WebP and try again."
  TOO_LARGE = "This upload is too large. Choose smaller files or split the upload and try again."
  DEFAULT_FILE_BYTES = 25.megabytes
  OVERHEAD_BYTES = 1.megabyte
  FORM_FIELDS_BYTES = 16.megabytes # Rack's default buffered multipart field budget.
  CHUNK_BYTES = 64.kilobytes

  # Resolve app constants on demand so Rails can reload them in development.
  ROUTE_FILE_BUDGETS = {
    %r{\A/(?:admin|client)/employees/[^/]+/(?:signed_form_uploads|w9/paper_upload)\z} => -> { EmployeeSignedFormUpload::MAX_FILE_SIZE },
    %r{\A/(?:admin/client_documents|client/documents)\z} => -> { ClientDocumentUploadService::MAX_TOTAL_BYTES },
    %r{\A/(?:client/payroll_submission_periods/[^/]+/submissions|admin/payroll_submission_periods/[^/]+/drafts)\z} => -> { PayrollSubmissions::FileSet::MAX_TOTAL_BYTES },
    %r{\A/admin/timecards\z} => -> { Api::V1::Admin::TimecardsController::MAX_SCAN_BYTES },
    %r{\A/admin/pay_periods/[^/]+/preview_timecard_import\z} => -> { Api::V1::Admin::TimecardImportsController::MAX_CSV_BYTES },
    %r{\A/admin/employee_bulk_imports/preview\z} => -> { EmployeeBulkImport::ImportService::MAX_FILE_SIZE },
    %r{\A/admin/pay_periods/[^/]+/preview_import\z} => -> { 2 * PayrollIntake::PreviewService::MAX_FILE_BYTES },
    %r{\A/admin/pay_periods/[^/]+/payroll_intake_imports/preview\z} => -> { Api::V1::Admin::PayrollIntakeImportsController::MAX_FILES * PayrollIntake::PreviewService::MAX_FILE_BYTES },
    %r{\A/admin/historical_imports/preview\z} => -> { QuickbooksHistory::BundleParser::MAX_BUNDLE_BYTES },
    %r{\A/admin/prior_provider_histories/import_register\z} => -> { PriorProviderHistory::RegisterFileParser::MAX_BYTES },
    %r{\A/admin/prior_provider_histories\z} => -> { PriorProviderHistory::Conversion::MAX_FILES * PriorProviderHistory::Conversion::MAX_FILE_BYTES + FORM_FIELDS_BYTES },
    %r{\A/admin/quickbooks_stub_upload/(?:preview|view_page|confirm)\z} => -> { EmployeeDocuments::QuickbooksStubPdf::MAX_BYTES },
    %r{\A/admin/payroll_filing_records/events\z} => -> { ClientDocument::MAX_FILE_SIZE },
    %r{\A/admin/agency_notices/[^/]+/documents\z} => -> { ClientDocument::MAX_FILE_SIZE },
    %r{\A/admin/form_941x_corrections(?:/[^/]+)?/(?:external_original_evidence|statute_extension_evidence)\z} => -> { ClientDocument::MAX_FILE_SIZE },
    %r{\A/admin/w2c_correction_batches(?:/[^/]+)?/external_original_evidence\z} => -> { ClientDocument::MAX_FILE_SIZE },
    %r{\A/admin/invoice_billing_profiles/[^/]+/(?:logo|sample_pdf)\z} => -> { InvoiceLogoStorageService::MAX_BYTES },
    %r{\A/admin/invoices/import\z} => -> { InvoiceArtifactStorageService::MAX_FILE_SIZE },
    %r{\A/admin/expenses/[^/]+/upload_artifact\z} => -> { ExpenseArtifactStorageService::MAX_FILE_SIZE },
    %r{\A/tax_practice/returns/[^/]+/documents\z} => -> { TaxReturnDocument::MAX_BYTES },
    %r{\A/tax_portal/returns/[^/]+/documents\z} => -> { TaxReturnDocument::MAX_BYTES },
    %r{\A/public/tax_intake/submissions/[^/]+/documents\z} => -> { TaxIntakeSubmission::MAX_FILE_BYTES },
    %r{\A/admin/invoice_chat_sessions/[^/]+/message\z} => -> { Api::V1::Admin::InvoiceChatSessionsController::MAX_ATTACHMENTS * InvoiceAiAttachmentContentService::MAX_ATTACHMENT_BYTES }
  }.freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless Rack::MediaType.type(env["CONTENT_TYPE"]).to_s.start_with?("multipart/")

    path = ActionDispatch::Journey::Router::Utils.normalize_path(env["PATH_INFO"])
      .sub(/\.[^\/.]+\z/, "")
    limit, message = limit_for(path)
    length = env["CONTENT_LENGTH"].presence
    return reject(message) if length && (!length.match?(/\A[0-9]+\z/) || length.to_i > limit)

    # The Rack server frames known-length requests. For a streamed upload,
    # validate at most limit + 1 bytes before handing a rewindable input to Rack.
    input = env["rack.input"]
    return @app.call(env) if !input || (length && env["HTTP_TRANSFER_ENCODING"].blank?)

    buffer_stream(env, input, limit, message)
  end

  private

  def limit_for(path)
    return [ DEFAULT_FILE_BYTES + OVERHEAD_BYTES, TOO_LARGE ] unless path.start_with?("/api/v1/")

    path = path.delete_prefix("/api/v1")
    return [ EMPLOYEE_LOGO_BODY_BYTES, EMPLOYEE_LOGO_TOO_LARGE ] if EMPLOYEE_LOGO_PATH.match?(path)

    budget = ROUTE_FILE_BUDGETS.find { |pattern, _budget| pattern.match?(path) }&.last
    [ (budget ? budget.call : DEFAULT_FILE_BYTES) + OVERHEAD_BYTES, TOO_LARGE ]
  end

  def buffer_stream(env, input, limit, message)
    body = Tempfile.new("multipart-upload", binmode: true)
    bytes = 0
    loop do
      chunk = input.read([ CHUNK_BYTES, limit - bytes + 1 ].min)
      break if chunk.nil? || chunk.empty?

      bytes += chunk.bytesize
      return reject(message) if bytes > limit

      body.write(chunk)
    end

    body.rewind
    env["rack.input"] = body
    env["CONTENT_LENGTH"] = bytes.to_s
    env.delete("HTTP_TRANSFER_ENCODING")
    status, headers, response_body = @app.call(env)
    proxy = Rack::BodyProxy.new(response_body) { body.close! }
    [ status, headers, proxy ]
  ensure
    body&.close! unless proxy
  end

  def reject(message)
    [ 413, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(error: message) ] ]
  end
end
