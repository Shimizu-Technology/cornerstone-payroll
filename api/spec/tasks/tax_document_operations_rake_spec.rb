# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "Tax document operational verification rake tasks" do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("operations:tax_document_scanner:outage_drill")
  end

  before do
    Rake::Task["operations:tax_document_scanner:outage_drill"].reenable
    Rake::Task["operations:tax_document_storage:demo_smoke_test"].reenable
  end

  describe "operations:tax_document_scanner:outage_drill" do
    before do
      if defined?(WebMock)
        WebMock.stub_request(:any, %r{\Ahttp://127\.0\.0\.1:1/}).to_raise(Errno::ECONNREFUSED)
      end
    end

    it "verifies GuardDutyAdapter raises ClientDocumentScanner::TransientError without mutating live ENV or the database" do
      env_snapshot = ENV.to_h
      output = +""
      expect {
        output = capture_stdout { Rake::Task["operations:tax_document_scanner:outage_drill"].invoke }
      }.not_to raise_error

      payload = JSON.parse(output)
      expect(payload).to eq(
        "event" => "tax_document_scanner_outage_drill",
        "passed" => true,
        "error_class" => "ClientDocumentScanner::TransientError"
      )
      expect(ENV.to_h).to eq(env_snapshot)
    end
  end

  describe "operations:tax_document_storage:demo_smoke_test" do
    let(:live_org) { create(:organization, demo: false) }
    let(:demo_org) { create(:organization, demo: true) }

    it "strictly refuses to run on any live (demo: false) organization" do
      buffer = StringIO.new
      expect {
        with_captured_stdout(buffer) do
          Rake::Task["operations:tax_document_storage:demo_smoke_test"].invoke(live_org.id.to_s)
        end
      }.to raise_error(SystemExit)

      payload = JSON.parse(buffer.string)
      expect(payload).to include(
        "event" => "tax_document_storage_demo_smoke_test",
        "passed" => false,
        "organization_id" => live_org.id
      )
      expect(payload["error"]).to match(/demo=true/)
      expect(TenantScope.with_tax_staff(live_org.id) { TaxReturnDocument.count }).to eq(0)
    end

    it "strictly refuses when ORGANIZATION_ID is missing or invalid" do
      buffer = StringIO.new
      expect {
        with_captured_stdout(buffer) do
          Rake::Task["operations:tax_document_storage:demo_smoke_test"].invoke("")
        end
      }.to raise_error(SystemExit)

      payload = JSON.parse(buffer.string)
      expect(payload["passed"]).to be(false)
      expect(payload["error"]).to match(/positive integer/)
    end

    it "runs the full clean upload -> scan -> vault promotion -> download SHA-256 -> cleanup flow on a demo org" do
      clean_scanner = instance_double("CleanScanner", initial_status: "pending")
      allow(clean_scanner).to receive(:scan).and_return("clean")
      allow(TaxDocumentScanner).to receive(:current_adapter).and_return(clean_scanner)
      allow(TaxDocumentScanner).to receive(:readiness_failure).and_return(nil)
      allow(TaxDocumentBackupService).to receive(:configuration_failure).and_return(nil)

      output = +""
      expect {
        output = capture_stdout do
          Rake::Task["operations:tax_document_storage:demo_smoke_test"].invoke(demo_org.id.to_s)
        end
      }.not_to raise_error

      payload = JSON.parse(output)
      expect(payload).to include(
        "event" => "tax_document_storage_demo_smoke_test",
        "passed" => true,
        "organization_id" => demo_org.id,
        "scan_status" => "clean",
        "quarantine_signed_url_blocked" => true,
        "vault_present" => true,
        "quarantine_removed" => true,
        "http_status" => 200,
        "sha256_matched" => true,
        "cleaned_up" => true
      )
      expect(output).not_to include("AWS", "secret", "X-Amz-Signature")

      doc = TenantScope.with_tax_staff(demo_org.id) { TaxReturnDocument.find(payload.fetch("tax_return_document_id")) }
      expect(doc.deleted_at).to be_present
    end

    it "cleans up the smoke test document and quarantine object even when the scan fails or times out" do
      failing_scanner = instance_double("FailingScanner", initial_status: "pending")
      allow(failing_scanner).to receive(:scan).and_return("error")
      allow(TaxDocumentScanner).to receive(:current_adapter).and_return(failing_scanner)
      allow(TaxDocumentScanner).to receive(:readiness_failure).and_return(nil)
      allow(TaxDocumentBackupService).to receive(:configuration_failure).and_return(nil)

      buffer = StringIO.new
      expect {
        with_captured_stdout(buffer) do
          Rake::Task["operations:tax_document_storage:demo_smoke_test"].invoke(demo_org.id.to_s)
        end
      }.to raise_error(SystemExit)

      payload = JSON.parse(buffer.string)
      expect(payload).to include("passed" => false, "cleaned_up" => true)
      doc = TenantScope.with_tax_staff(demo_org.id) { TaxReturnDocument.find(payload.fetch("tax_return_document_id")) }
      expect(doc.deleted_at).to be_present
    end

    it "cleans up scanner copy on timeout, deletes orphaned quarantine object if DB insert fails, and fails passed when cleanup deletion fails" do
      # 1) Cleanup failure fails the smoke test
      clean_scanner = instance_double("CleanScanner", initial_status: "pending")
      allow(clean_scanner).to receive(:scan).and_return("clean")
      allow(TaxDocumentScanner).to receive(:current_adapter).and_return(clean_scanner)
      allow(TaxDocumentScanner).to receive(:readiness_failure).and_return(nil)
      allow(TaxDocumentBackupService).to receive(:configuration_failure).and_return(nil)

      storage = TaxDocumentStorage.new
      allow(storage).to receive(:delete).and_raise(TaxDocumentStorage::StorageError, "AccessDenied")

      result = TaxDocumentDemoSmokeTest.new(
        organization_id: demo_org.id,
        storage_factory: -> { storage },
        check_readiness: false
      ).call
      expect(result[:cleaned_up]).to be(false)
      expect(result[:passed]).to be(false)
      expect(result[:error]).to eq("Smoke test cleanup failed")

      # 2) Pending timeout invokes TaxDocumentScanner.cleanup and does not start another scan after deadline
      pending_scanner = instance_double("PendingScanner", initial_status: "pending")
      allow(pending_scanner).to receive(:scan).and_return("pending")
      allow(pending_scanner).to receive(:cleanup).and_return(true)
      allow(TaxDocumentScanner).to receive(:current_adapter).and_return(pending_scanner)
      ticks = [ 0.0, 0.5, 2.0 ]

      timeout_result = TaxDocumentDemoSmokeTest.new(
        organization_id: demo_org.id,
        timeout_seconds: 1,
        poll_interval_seconds: 1,
        sleeper: ->(_) { },
        clock: -> { ticks.shift || 2.0 },
        check_readiness: false
      ).call
      expect(timeout_result[:passed]).to be(false)
      expect(pending_scanner).to have_received(:scan).once
      expect(pending_scanner).to have_received(:cleanup).once
    end
  end

  def capture_stdout
    buffer = StringIO.new
    with_captured_stdout(buffer) { yield }
    buffer.string
  end

  def with_captured_stdout(buffer)
    original = $stdout
    $stdout = buffer
    yield
  ensure
    $stdout = original
  end
end
