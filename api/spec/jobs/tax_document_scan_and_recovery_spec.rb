# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax document async scanning, recovery sweep, and backup job" do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:staff) { create(:user, organization: organization, company: nil, role: :tax_only, name: "Pat Preparer") }
  let(:pdf_bytes) { "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n".b }
  let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new }

  before do
    allow(Rails).to receive(:cache).and_return(memory_cache)
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after do
    TaxDocumentScanner.adapter = nil
    TaxDocumentScanner.allow_noop = true
    FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT)
    RlsDatabase.reset_isolated_runtime_cache!
  end

  def create_pending_document!(filename: "Taxpayer_Private_W2.pdf")
    storage = TaxDocumentStorage.new
    tax_return = TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.create!(organization: organization, first_name: "Avery", last_name: "PrivateName")
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026)
    end
    key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX,
      organization_id: organization.id, tax_return_id: tax_return.id, filename: filename)
    checksum = Digest::SHA256.hexdigest(pdf_bytes)
    storage.put_quarantine(key, StringIO.new(pdf_bytes), content_type: "application/pdf", checksum: checksum)
    TenantScope.with_tax_staff(organization.id) do
      TaxReturnDocument.create!(
        organization: organization,
        tax_return: tax_return,
        tax_client_id: tax_return.tax_client_id,
        category: "w2",
        filename: filename,
        content_type: "application/pdf",
        byte_size: pdf_bytes.bytesize,
        checksum_sha256: checksum,
        scan_status: "pending",
        quarantine_key: key,
        uploaded_by: staff
      )
    end
  end

  def reload_doc(id)
    TenantScope.with_tax_staff(organization.id) { TaxReturnDocument.find(id) }
  end

  describe ScanTaxReturnDocumentJob do
    it "re-enqueues async pending verdicts with bounded backoff, emits scrubbed stuck-pending alert past 30m, and settles to error when exhausted" do
      cleaned_ids = []
      TaxDocumentScanner.adapter = Class.new do
        define_method(:initial_status) { "pending" }
        define_method(:scan) { |document:, storage:, **| "pending" }
        define_method(:cleanup) { |document| cleaned_ids << document.id; true }
      end.new
      document = create_pending_document!

      reported = []
      allow(Rails.error).to receive(:report) { |error, **opts| reported << [ error, opts ] }

      freeze_time do
        ScanTaxReturnDocumentJob::POLL_DELAYS.each_with_index do |expected_delay, attempt|
          expect { described_class.perform_now(document.id, organization.id, attempt: attempt) }
            .to have_enqueued_job(described_class)
            .with(document.id, organization.id, attempt: attempt + 1)
            .at(expected_delay.from_now)
          expect(reload_doc(document.id).scan_status).to eq("pending")
        end

        expect(reported.map { |err, _| err.class }).to include(TaxDocumentScanner::StuckPendingAlert)
        stuck_msg = reported.find { |err, _| err.is_a?(TaxDocumentScanner::StuckPendingAlert) }.first.message
        expect(stuck_msg).to eq("tax_return_documents id=#{document.id} status=pending")
        expect(stuck_msg).not_to include("Taxpayer_Private_W2", "PrivateName")

        # Final attempt exhausts retries, cleans up transient scan object, settles error, and alerts.
        described_class.perform_now(document.id, organization.id, attempt: ScanTaxReturnDocumentJob::POLL_DELAYS.length)
        expect(reload_doc(document.id).scan_status).to eq("error")
        expect(cleaned_ids).to eq([ document.id ])
        error_alert = reported.find { |err, _| err.is_a?(TaxDocumentScanner::ScanErrorAlert) }.first
        expect(error_alert.message).to eq("tax_return_documents id=#{document.id} status=error")
      end
    end

    it "keeps the row pending and retries on TransientError, then settles to error after final attempt" do
      TaxDocumentScanner.adapter = Class.new do
        def initial_status = "pending"
        def scan(document:, storage:, **) = raise(ClientDocumentScanner::TransientError, "GuardDuty outage")
      end.new
      document = create_pending_document!

      reported = []
      allow(Rails.error).to receive(:report) { |error, **opts| reported << [ error, opts ] }

      freeze_time do
        expect { described_class.perform_now(document.id, organization.id, attempt: 0) }
          .to have_enqueued_job(described_class)
          .with(document.id, organization.id, attempt: 1)
          .at(30.seconds.from_now)
        expect(reload_doc(document.id).scan_status).to eq("pending")

        described_class.perform_now(document.id, organization.id, attempt: ScanTaxReturnDocumentJob::POLL_DELAYS.length)
        expect(reload_doc(document.id).scan_status).to eq("error")
        expect(reported.map { |err, _| err.class }).to include(TaxDocumentScanner::ScanErrorAlert)
      end
    end

    it "emits a scrubbed InfectedDocumentAlert with table, id, and status only when infected" do
      TaxDocumentScanner.adapter = Class.new do
        def initial_status = "pending"
        def scan(document:, storage:, **) = "infected"
      end.new
      document = create_pending_document!

      reported = []
      allow(Rails.error).to receive(:report) { |error, **opts| reported << [ error, opts ] }

      described_class.perform_now(document.id, organization.id)
      expect(reload_doc(document.id)).to have_attributes(scan_status: "infected", quarantine_key: nil)
      expect(reported.size).to eq(1)
      alert, opts = reported.first
      expect(alert).to be_a(TaxDocumentScanner::InfectedDocumentAlert)
      expect(alert.message).to eq("tax_return_documents id=#{document.id} status=infected")
      expect(alert.message).not_to include("Taxpayer_Private_W2", "PrivateName")
      expect(opts).to include(handled: true, severity: :error, source: "tax_document_scanner")
    end
  end

  describe TaxDocumentScanRecoveryJob do
    it "stays completely inert without touching Tax tables when scanner or storage is unconfigured" do
      TaxDocumentScanner.allow_noop = false
      TaxDocumentScanner.adapter = nil

      expect(RlsDatabase).not_to receive(:verify_isolated_runtime!)
      expect(TenantScope).not_to receive(:as_tax_system)
      expect { described_class.perform_now }.not_to have_enqueued_job(ScanTaxReturnDocumentJob)
    end

    it "recovers stale pending documents (>15m), skips leased rows, alerts past 30m, and caps rows older than 4h" do
      TaxDocumentScanner.adapter = Class.new do
        def initial_status = "pending"
        def scan(document:, storage:, **) = "pending"
      end.new

      fresh = create_pending_document!(filename: "fresh.pdf")
      stale = create_pending_document!(filename: "stale.pdf")
      leased = create_pending_document!(filename: "leased.pdf")
      ancient = create_pending_document!(filename: "ancient.pdf")

      TenantScope.as_tax_system(reason: "Age pending Tax docs for recovery spec", actor: "spec") do
        TaxReturnDocument.where(id: stale.id).update_all(updated_at: 35.minutes.ago, created_at: 35.minutes.ago)
        TaxReturnDocument.where(id: leased.id).update_all(updated_at: 20.minutes.ago, created_at: 20.minutes.ago)
        TaxReturnDocument.where(id: ancient.id).update_all(updated_at: 5.hours.ago, created_at: 5.hours.ago)
      end
      ScanTaxReturnDocumentJob.claim_poll_lease!(leased.id, ttl: 10.minutes)

      reported = []
      allow(Rails.error).to receive(:report) { |error, **opts| reported << [ error, opts ] }

      described_class.perform_now

      enqueued = enqueued_jobs.select { |job| job[:job] == ScanTaxReturnDocumentJob }
      expect(enqueued.map { |job| job[:args].first(2) }).to contain_exactly(
        [ stale.id, organization.id ],
        [ ancient.id, organization.id ]
      )
      stale_job = enqueued.find { |job| job[:args].first == stale.id }
      ancient_job = enqueued.find { |job| job[:args].first == ancient.id }
      expect(stale_job[:args].last).to include("attempt" => TaxDocumentScanRecoveryJob::RECOVERY_ATTEMPT)
      expect(ancient_job[:args].last).to include("attempt" => ScanTaxReturnDocumentJob::POLL_DELAYS.length)
      expect(enqueued.map { |job| job[:args].first }).not_to include(fresh.id, leased.id)

      alert_messages = reported.select { |err, _| err.is_a?(TaxDocumentScanner::StuckPendingAlert) }.map { |err, _| err.message }
      expect(alert_messages).to contain_exactly(
        "tax_return_documents id=#{stale.id} status=pending",
        "tax_return_documents id=#{ancient.id} status=pending"
      )
    end

    it "gives an old (>5h) rescanned document a fresh alert and retry window based on the rescan time, not created_at" do
      TaxDocumentScanner.adapter = Class.new do
        def initial_status = "pending"
        def scan(document:, storage:, **) = "pending"
      end.new

      rescanned = create_pending_document!(filename: "old-rescanned.pdf")
      rescan_time = 20.minutes.ago
      TenantScope.as_tax_system(reason: "Simulate an old document rescanned 20m ago", actor: "spec") do
        TaxReturnDocument.where(id: rescanned.id)
          .update_all(created_at: 6.hours.ago, updated_at: rescan_time, scanned_at: nil)
      end
      ScanTaxReturnDocumentJob.record_pending_since!(rescanned.id, rescan_time)

      reported = []
      allow(Rails.error).to receive(:report) { |error, **opts| reported << [ error, opts ] }

      described_class.perform_now

      # 20m after rescan: recovered with RECOVERY_ATTEMPT (not exhausted) and NO false stuck alert.
      enqueued = enqueued_jobs.select { |job| job[:job] == ScanTaxReturnDocumentJob }
      expect(enqueued.size).to eq(1)
      expect(enqueued.first[:args].last).to include("attempt" => TaxDocumentScanRecoveryJob::RECOVERY_ATTEMPT)
      expect(reported).to be_empty

      # After the rescan cycle itself exceeds 4h (even with a newer updated_at), recovery alerts and caps retries.
      clear_enqueued_jobs
      ScanTaxReturnDocumentJob.clear_poll_lease!(rescanned.id)
      ScanTaxReturnDocumentJob.record_pending_since!(rescanned.id, 5.hours.ago)
      TenantScope.as_tax_system(reason: "Age updated_at past 15m stale threshold", actor: "spec") do
        TaxReturnDocument.where(id: rescanned.id).update_all(updated_at: 20.minutes.ago)
      end

      described_class.perform_now
      enqueued = enqueued_jobs.select { |job| job[:job] == ScanTaxReturnDocumentJob }
      expect(enqueued.size).to eq(1)
      expect(enqueued.first[:args].last).to include("attempt" => ScanTaxReturnDocumentJob::POLL_DELAYS.length)
      expect(reported.map { |err, _| err.class }).to eq([ TaxDocumentScanner::StuckPendingAlert ])
    end
  end

  describe TaxDocumentBackupJob do
    it "delegates to TaxDocumentBackupService and stays inert when unconfigured" do
      service = instance_double(TaxDocumentBackupService, call: TaxDocumentBackupService::Result.new(
        status: "skipped", reason: "unconfigured", copied_count: 0, skipped_count: 0, failed_count: 0, last_id: 0, truncated: false
      ))
      allow(TaxDocumentBackupService).to receive(:new).and_return(service)

      described_class.perform_now
      expect(service).to have_received(:call).with(after_id: 0)
    end
  end
end
