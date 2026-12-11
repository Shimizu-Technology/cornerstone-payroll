# frozen_string_literal: true

require "aws-sdk-s3"
require "digest"

# Read-only, zero-mutation fail-closed outage drill for the GuardDuty S3
# malware scanner adapter (p4.01).
#
# Instantiates an isolated in-memory GuardDutyAdapter pointed at an unreachable
# loopback endpoint (http://127.0.0.1:1) with synthetic credentials and an
# in-memory stub document/storage reader, and verifies that
# ClientDocumentScanner::TransientError is raised without touching live ENV,
# AWS, or the database.
class TaxDocumentScannerOutageDrill
  SYNTHETIC_PDF = "%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n"
  UNREACHABLE_ENDPOINT = "http://127.0.0.1:1"

  StubDocument = Data.define(:id, :organization_id, :checksum_sha256, :content_type, :scan_storage_keys) do
    def self.table_name
      "tax_return_documents"
    end

    def try(method_name, *args)
      respond_to?(method_name) ? public_send(method_name, *args) : nil
    end
  end

  StubStorage = Data.define(:payload) do
    def download(_key)
      payload
    end
  end

  def initialize(endpoint: UNREACHABLE_ENDPOINT, client: nil)
    @endpoint = endpoint
    @client = client
  end

  def call
    drill_env = {
      "UPLOAD_SCAN_BUCKET" => "outage-drill-scan-bucket",
      "UPLOAD_SCAN_REGION" => "us-west-2",
      "UPLOAD_SCAN_ACCESS_KEY_ID" => "drill-access-key",
      "UPLOAD_SCAN_SECRET_ACCESS_KEY" => "drill-secret-key",
      "UPLOAD_SCAN_ENDPOINT" => @endpoint
    }
    s3_client = @client || Aws::S3::Client.new(
      access_key_id: drill_env.fetch("UPLOAD_SCAN_ACCESS_KEY_ID"),
      secret_access_key: drill_env.fetch("UPLOAD_SCAN_SECRET_ACCESS_KEY"),
      region: drill_env.fetch("UPLOAD_SCAN_REGION"),
      endpoint: @endpoint,
      force_path_style: true,
      retry_limit: 0,
      http_open_timeout: 1,
      http_read_timeout: 1
    )
    adapter = ClientDocumentScanner::GuardDutyAdapter.new(env: drill_env, client: s3_client)
    document = StubDocument.new(
      id: 1,
      organization_id: 1,
      checksum_sha256: Digest::SHA256.hexdigest(SYNTHETIC_PDF),
      content_type: "application/pdf",
      scan_storage_keys: [ "tax_quarantine/org/1/tax_returns/1/outage-drill/smoke.pdf" ]
    )
    storage = StubStorage.new(payload: SYNTHETIC_PDF)

    begin
      verdict = adapter.scan(document: document, storage: storage)
      {
        event: "tax_document_scanner_outage_drill",
        passed: false,
        error_class: nil,
        detail: "Expected ClientDocumentScanner::TransientError but received verdict #{verdict.inspect}"
      }
    rescue ClientDocumentScanner::TransientError => error
      {
        event: "tax_document_scanner_outage_drill",
        passed: true,
        error_class: error.class.name
      }
    rescue StandardError => error
      {
        event: "tax_document_scanner_outage_drill",
        passed: false,
        error_class: error.class.name,
        detail: "Unexpected error class raised during outage drill"
      }
    end
  end
end
