# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientDocumentScanner::GuardDutyAdapter do
  let(:valid_env) do
    {
      "UPLOAD_SCAN_BUCKET" => "cornerstone-tax-upload-scan-prod",
      "UPLOAD_SCAN_REGION" => "ap-southeast-1",
      "UPLOAD_SCAN_ACCESS_KEY_ID" => "scan-key-id",
      "UPLOAD_SCAN_SECRET_ACCESS_KEY" => "scan-secret-key",
      "TAX_DOCUMENTS_BUCKET" => "cornerstone-tax-documents-prod",
      "TAX_BACKUP_S3_BUCKET" => "cornerstone-tax-backups-prod",
      "R2_BUCKET_NAME" => "payroll-primary",
      "BACKUP_S3_BUCKET" => "payroll-backup-sg"
    }
  end
  let(:bytes) { "%PDF-1.4\nsample tax file\n%%EOF\n".b }
  let(:checksum) { Digest::SHA256.hexdigest(bytes) }
  let(:document) do
    TaxReturnDocument.new(
      id: 42,
      organization_id: 7,
      tax_client_id: 11,
      tax_return_id: 19,
      filename: "sensitive-taxpayer-w2.pdf",
      content_type: "application/pdf",
      byte_size: bytes.bytesize,
      checksum_sha256: checksum,
      quarantine_key: "tax_quarantine/org/7/tax_returns/19/tok/sensitive-taxpayer-w2.pdf",
      scan_status: "pending"
    )
  end
  let(:storage) do
    double("QuarantineReader").tap do |reader|
      allow(reader).to receive(:download).with(document.quarantine_key).and_return(bytes)
    end
  end
  let(:s3_client) do
    Aws::S3::Client.new(stub_responses: true, region: "ap-southeast-1", access_key_id: "k", secret_access_key: "s")
  end
  subject(:adapter) { described_class.new(env: valid_env, client: s3_client) }

  describe ".configuration_failure" do
    it "passes with a dedicated scan bucket and required credentials" do
      expect(described_class.configuration_failure(env: valid_env)).to be_nil
    end

    it "names missing env vars without exposing values" do
      expect(described_class.configuration_failure(env: valid_env.except("UPLOAD_SCAN_REGION", "UPLOAD_SCAN_BUCKET")))
        .to eq("GuardDuty malware scanner isn't configured: UPLOAD_SCAN_BUCKET, UPLOAD_SCAN_REGION")
    end

    it "refuses sharing any Tax or Payroll storage or backup bucket" do
      %w[TAX_DOCUMENTS_BUCKET TAX_QUARANTINE_BUCKET TAX_BACKUP_S3_BUCKET R2_BUCKET_NAME R2_BUCKET BACKUP_S3_BUCKET].each do |other|
        overlap = valid_env.merge(other => "cornerstone-tax-upload-scan-prod")
        expect(described_class.configuration_failure(env: overlap)).to include("must be dedicated")
      end
    end

    it "refuses staging and local deployments" do
      expect(described_class.configuration_failure(env: valid_env.merge("DEPLOYMENT_ENV" => "staging"))).to include("staging")
      expect(described_class.configuration_failure(env: valid_env.merge("DEPLOYMENT_ENV" => "local"))).to include("local")
    end
  end

  describe "#scan" do
    let(:expected_key) { "scan/tax_return_documents/org/7/42/#{checksum}" }

    it "uploads to the transient scan bucket with ChecksumSHA256 on first run and returns pending" do
      s3_client.stub_responses(:get_object_tagging, "NoSuchKey")
      put_calls = []
      s3_client.stub_responses(:put_object, lambda { |context|
        put_calls << context.params
        {}
      })

      expect(adapter.scan(document: document, storage: storage)).to eq("pending")
      expect(put_calls.size).to eq(1)
      expect(put_calls.first).to include(
        bucket: "cornerstone-tax-upload-scan-prod",
        key: expected_key,
        body: bytes,
        content_type: "application/pdf",
        checksum_sha256: Base64.strict_encode64(Digest::SHA256.digest(bytes))
      )
    end

    it "returns pending without re-uploading when the object exists without a GuardDuty tag yet" do
      s3_client.stub_responses(:get_object_tagging, { tag_set: [] })
      expect(s3_client).not_to receive(:put_object)

      expect(adapter.scan(document: document, storage: storage)).to eq("pending")
    end

    {
      "NO_THREATS_FOUND" => "clean",
      "THREATS_FOUND" => "infected",
      "UNSUPPORTED" => "error",
      "ACCESS_DENIED" => "error",
      "FAILED" => "error",
      "SOMETHING_UNEXPECTED" => "error"
    }.each do |tag_value, expected_verdict|
      it "maps GuardDutyMalwareScanStatus=#{tag_value} to #{expected_verdict} and deletes the transient scan object" do
        s3_client.stub_responses(:get_object_tagging, { tag_set: [ { key: "GuardDutyMalwareScanStatus", value: tag_value } ] })
        deleted = []
        s3_client.stub_responses(:delete_object, lambda { |context|
          deleted << context.params
          {}
        })

        expect(adapter.scan(document: document, storage: storage)).to eq(expected_verdict)
        expect(deleted).to eq([ { bucket: "cornerstone-tax-upload-scan-prod", key: expected_key } ])
      end
    end

    it "re-uploads directly when force_upload: true (rescan), skipping any stale tag lookup" do
      expect(s3_client).not_to receive(:get_object_tagging)
      put_calls = []
      s3_client.stub_responses(:put_object, lambda { |context|
        put_calls << context.params
        {}
      })

      expect(adapter.scan(document: document, storage: storage, force_upload: true)).to eq("pending")
      expect(put_calls.size).to eq(1)
    end

    it "propagates ChecksumMismatch when storage bytes do not match the recorded digest" do
      s3_client.stub_responses(:get_object_tagging, "NoSuchKey")
      allow(storage).to receive(:download).with(document.quarantine_key).and_return("tampered-bytes".b)

      expect { adapter.scan(document: document, storage: storage) }
        .to raise_error(TaxDocumentStorage::ChecksumMismatch)
    end

    it "wraps AWS service errors in TransientError with a scrubbed message" do
      s3_client.stub_responses(:get_object_tagging, "ServiceUnavailable")

      expect { adapter.scan(document: document, storage: storage) }
        .to raise_error(ClientDocumentScanner::TransientError) do |error|
          expect(error.message).to include("ServiceUnavailable")
          expect(error.message).not_to include("sensitive-taxpayer-w2.pdf", "scan-secret-key", "scan-key-id")
        end
    end

    it "still returns the terminal verdict if best-effort delete of the scan object fails" do
      s3_client.stub_responses(:get_object_tagging, { tag_set: [ { key: "GuardDutyMalwareScanStatus", value: "NO_THREATS_FOUND" } ] })
      s3_client.stub_responses(:delete_object, "InternalError")

      expect(adapter.scan(document: document, storage: storage)).to eq("clean")
    end
  end

  describe "#cleanup" do
    it "deletes the transient object and tolerates NoSuchKey" do
      s3_client.stub_responses(:delete_object, "NoSuchKey")
      expect(adapter.cleanup(document)).to be(true)
    end
  end
end
