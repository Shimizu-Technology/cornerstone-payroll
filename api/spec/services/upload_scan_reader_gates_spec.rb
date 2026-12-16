# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Upload scan reader gates and portal message attach", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers
  include UploadScanHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, historical_payroll_enabled: true) }
  let(:admin) { create(:user, organization: organization, company: company, role: "admin") }
  let(:statuses) { ClientDocument::SCAN_STATUSES }

  before { clear_enqueued_jobs }
  after { travel_back }

  describe "1. Historical source file downloads" do
    before do
      allow_any_instance_of(Api::V1::Admin::HistoricalImportsController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(Api::V1::Admin::HistoricalImportsController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(Api::V1::Admin::PriorProviderHistoriesController).to receive(:current_company_id).and_return(company.id)
    end

    def retained_source_file(batch, bytes: "verified source payload", scan_status: "not_scanned")
      key = "historical-payroll/company-#{company.id}/#{SecureRandom.uuid}/source.pdf"
      R2StorageService.new.upload(key, bytes, content_type: "application/pdf")
      batch.historical_import_source_files.create!(
        company: company,
        uploaded_by: admin,
        original_filename: "Payroll Register.pdf",
        content_type: "application/pdf",
        byte_size: bytes.bytesize,
        sha256: Digest::SHA256.hexdigest(bytes),
        storage_key: key,
        report_type: "prior_provider_register",
        position: 0,
        verification_status: "verified",
        verified_at: Time.current,
        scan_status: scan_status
      )
    end

    it "keeps not_scanned downloads working when enforcement is off, while refusing pending/infected/error" do
      batch = create(:historical_import_batch, company: company, status: "applied")
      source_file = retained_source_file(batch, scan_status: "not_scanned")

      get "/api/v1/admin/historical_imports/#{batch.id}/source_files/#{source_file.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq("verified source payload")

      %w[pending infected error].each do |status|
        HistoricalImportSourceFile.where(id: source_file.id).update_all(scan_status: status)
        expect_any_instance_of(R2StorageService).not_to receive(:download_with_limit)

        get "/api/v1/admin/historical_imports/#{batch.id}/source_files/#{source_file.id}/download"
        expect(response).to have_http_status(:unprocessable_content), "expected #{status} to be refused"
        expect(response.parsed_body.fetch("error")).to include("safety check")
      end
    ensure
      R2StorageService.new.delete(source_file.storage_key) if source_file
    end

    it "gates HistoricalImportsController and PriorProviderHistoriesController downloads when enforcement is on" do
      enforce_upload_scans!
      batch = create(:historical_import_batch, company: company, status: "applied", source_system: "prior_provider")
      source_file = retained_source_file(batch, scan_status: "pending")
      onboarding = PriorProviderHistoryOnboarding.create!(
        company: company,
        historical_import_batch: batch,
        created_by: admin,
        tax_year: 2026,
        takeover_on: Date.new(2026, 7, 1),
        status: "converted",
        preview_digest: "a" * 64,
        idempotency_key: "scan-gate-prior-provider-1",
        evidence: {}
      )

      (statuses - [ "clean" ]).each do |status|
        HistoricalImportSourceFile.where(id: source_file.id).update_all(scan_status: status)

        get "/api/v1/admin/historical_imports/#{batch.id}/source_files/#{source_file.id}/download"
        expect(response).to have_http_status(:unprocessable_content), "historical_imports should refuse #{status}"
        expect(response.parsed_body.fetch("error")).to include("safety check")

        get "/api/v1/admin/prior_provider_histories/#{onboarding.id}/source_files/#{source_file.id}"
        expect(response).to have_http_status(:unprocessable_content), "prior_provider should refuse #{status}"
        expect(response.parsed_body.fetch("error")).to include("safety check")
      end

      HistoricalImportSourceFile.where(id: source_file.id).update_all(scan_status: "clean")

      get "/api/v1/admin/historical_imports/#{batch.id}/source_files/#{source_file.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq("verified source payload")

      get "/api/v1/admin/prior_provider_histories/#{onboarding.id}/source_files/#{source_file.id}"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq("verified source payload")
    ensure
      R2StorageService.new.delete(source_file.storage_key) if source_file
    end
  end

  describe "2. Timecard OCR scan gating" do
    before do
      allow_any_instance_of(Api::V1::Admin::TimecardsController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(Api::V1::Admin::TimecardsController).to receive(:current_company_id).and_return(company.id)
    end

    def uploaded_timecard_file
      source = Tempfile.new([ "timecard-upload", ".jpg" ])
      segment = Tempfile.new([ "timecard-segment", ".jpg" ])
      [ source, segment ].each do |file|
        file.binmode
        file.write("\xFF\xD8\xFF\xE0timecard-bytes")
        file.flush
        file.rewind
      end
      yield source, segment
    ensure
      [ source, segment ].each do |file|
        file&.close
        file&.unlink if file&.path && File.exist?(file.path)
      end
    end

    def stub_ocr_success!
      allow(TimecardOcr::OcrService).to receive(:process).and_return(
        "employee_name" => "Ava Cruz",
        "period_start" => "2026-11-01",
        "period_end" => "2026-11-14",
        "overall_confidence" => 0.96,
        "preprocessed_image_key" => "#{company.id}/preprocessed.jpg",
        "entries" => [
          {
            "card_day" => 1,
            "date" => "2026-11-02",
            "day_of_week" => "Mon",
            "clock_in" => "08:00",
            "clock_out" => "17:00",
            "confidence" => 0.98
          }
        ]
      )
    end

    it "keeps immediate OCR enqueue and processing for not_scanned timecards when enforcement is off" do
      stub_ocr_success!
      uploaded_timecard_file do |source, segment|
        allow(TimecardOcr::CardSegmentationService).to receive(:segment).and_return([ segment ])
        allow(TimecardOcr::StorageService).to receive(:upload).and_return("#{company.id}/#{SecureRandom.uuid}/original.jpg")
        upload = Rack::Test::UploadedFile.new(source.path, "image/jpeg", original_filename: "card.jpg")

        post "/api/v1/admin/timecards", params: { image: upload }
        expect(response).to have_http_status(:ok), response.body

        card = Timecard.find(response.parsed_body.first.fetch("id"))
        expect(card.scan_status).to eq("not_scanned")
        expect(enqueued_jobs.map { |job| job[:job] }).to include(OcrProcessJob)
        expect(enqueued_jobs.map { |job| job[:job] }).not_to include(ScanUploadJob)

        OcrProcessJob.perform_now(card.id)
        expect(card.reload.ocr_status).to eq("complete")
      end
    end

    it "defers OCR until ScanUploadJob marks the timecard clean and never runs OCR on pending/infected/error/not_scanned" do
      scanner = enforce_upload_scans!
      stub_ocr_success!

      uploaded_timecard_file do |source, segment|
        allow(TimecardOcr::CardSegmentationService).to receive(:segment).and_return([ segment ])
        allow(TimecardOcr::StorageService).to receive(:upload).and_return("#{company.id}/#{SecureRandom.uuid}/original.jpg")
        upload = Rack::Test::UploadedFile.new(source.path, "image/jpeg", original_filename: "card.jpg")

        post "/api/v1/admin/timecards", params: { image: upload }
        expect(response).to have_http_status(:ok), response.body

        card = Timecard.find(response.parsed_body.first.fetch("id"))
        expect(card.scan_status).to eq("pending")
        expect(enqueued_jobs).to include(hash_including(job: ScanUploadJob, args: [ "Timecard", card.id ]))
        expect(enqueued_jobs.map { |job| job[:job] }).not_to include(OcrProcessJob)

        # Direct premature OCR run while pending: no OCR call, no retry, stays pending.
        clear_enqueued_jobs
        expect { OcrProcessJob.perform_now(card.id) }.not_to raise_error
        expect(TimecardOcr::OcrService).not_to have_received(:process)
        expect(card.reload.ocr_status).to eq("pending")
        expect(enqueued_jobs).to be_empty

        # Scan finishes clean -> enqueues OCR -> OCR completes.
        scanner.result = "clean"
        ScanUploadJob.perform_now("Timecard", card.id)
        expect(card.reload.scan_status).to eq("clean")
        expect(enqueued_jobs).to include(hash_including(job: OcrProcessJob, args: [ card.id ]))

        OcrProcessJob.perform_now(card.id)
        expect(TimecardOcr::OcrService).to have_received(:process).once
        expect(card.reload.ocr_status).to eq("complete")
      end
    end

    it "blocks OCR and reprocess on infected, error, and unscanned timecards without retry loops" do
      scanner = enforce_upload_scans!
      allow(TimecardOcr::OcrService).to receive(:process).and_call_original

      %w[infected error].each do |outcome|
        card = Timecard.create!(
          company: company,
          image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
          image_hash: SecureRandom.hex(32),
          ocr_status: "pending",
          scan_status: "pending"
        )
        clear_enqueued_jobs

        if outcome == "error"
          scanner.result = Timeout::Error.new("scanner timeout")
          expect { ScanUploadJob.perform_now("Timecard", card.id) }.to raise_error(Timeout::Error)
        else
          scanner.result = "infected"
          ScanUploadJob.perform_now("Timecard", card.id)
        end

        expect(card.reload.scan_status).to eq(outcome)
        expect(card.ocr_status).to eq("failed")
        expect(card.raw_ocr_response.fetch("error")).to include("safety check")
        expect(card.raw_ocr_response.fetch("error")).to include("Delete")
        expect(card.raw_ocr_response.fetch("error")).not_to include("try again later")
        expect(card.raw_ocr_response.fetch("error")).not_to include("not available yet")
        expect(enqueued_jobs.map { |job| job[:job] }).not_to include(OcrProcessJob)

        expect { OcrProcessJob.perform_now(card.id) }.not_to raise_error
        expect(TimecardOcr::OcrService).not_to have_received(:process)
        expect(enqueued_jobs).to be_empty

        patch "/api/v1/admin/timecards/#{card.id}/reprocess"
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to include("safety check")
      end

      unscanned = Timecard.create!(
        company: company,
        image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
        image_hash: SecureRandom.hex(32),
        ocr_status: "pending",
        scan_status: "not_scanned"
      )
      expect { TimecardOcr::OcrService.process(unscanned) }.to raise_error(ClientDocumentScanner::Blocked)
      expect { OcrProcessJob.perform_now(unscanned.id) }.not_to raise_error
      expect(unscanned.reload.ocr_status).to eq("failed")
      expect(unscanned.raw_ocr_response.fetch("error")).to include("not scanned")
      expect(unscanned.raw_ocr_response.fetch("error")).to include("Delete")
      expect(unscanned.raw_ocr_response.fetch("error")).not_to include("try again later")
    end

    it "marks the timecard failed if OcrProcessJob enqueue raises after a clean scan, and recovers clean pending cards on retry without double-enqueueing active ones" do
      scanner = enforce_upload_scans!
      scanner.result = "clean"

      card = Timecard.create!(
        company: company,
        image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
        image_hash: SecureRandom.hex(32),
        ocr_status: "pending",
        scan_status: "pending"
      )
      allow(OcrProcessJob).to receive(:perform_later).with(card.id).and_raise(SolidQueue::Job::EnqueueError, "queue unavailable")

      expect { ScanUploadJob.perform_now("Timecard", card.id) }.not_to raise_error
      expect(card.reload.scan_status).to eq("clean")
      expect(card.ocr_status).to eq("failed")
      expect(card.raw_ocr_response).to eq("error" => ScanUploadJob::OCR_ENQUEUE_ERROR_MESSAGE)

      # Worker crash after scan DB commit to clean before enqueue: retry still enqueues OCR for pending cards.
      allow(OcrProcessJob).to receive(:perform_later).and_call_original
      clear_enqueued_jobs
      recovered = Timecard.create!(
        company: company,
        image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
        image_hash: SecureRandom.hex(32),
        ocr_status: "pending",
        scan_status: "clean"
      )
      ScanUploadJob.perform_now("Timecard", recovered.id)
      expect(enqueued_jobs).to include(hash_including(job: OcrProcessJob, args: [ recovered.id ]))

      # Already-processing/complete/reviewed clean cards are not double-enqueued on retry.
      %w[processing complete reviewed].each do |ocr_state|
        clear_enqueued_jobs
        active_card = Timecard.create!(
          company: company,
          image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
          image_hash: SecureRandom.hex(32),
          ocr_status: ocr_state,
          scan_status: "clean"
        )
        ScanUploadJob.perform_now("Timecard", active_card.id)
        expect(enqueued_jobs).to be_empty
      end
    end

    it "returns early from OcrProcessJob without marking failed when the scan finishes clean during the race" do
      enforce_upload_scans!
      stub_ocr_success!

      card = Timecard.create!(
        company: company,
        image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
        image_hash: SecureRandom.hex(32),
        ocr_status: "pending",
        scan_status: "pending"
      )

      race_triggered = false
      allow(ClientDocumentScanner).to receive(:ensure_allowed!).and_wrap_original do |original, document, **kwargs|
        if !race_triggered && document.is_a?(Timecard) && document.id == card.id
          race_triggered = true
          Timecard.where(id: card.id).update_all(scan_status: "clean")
          raise ClientDocumentScanner::Blocked, "This file is not available yet."
        end
        original.call(document, **kwargs)
      end

      expect { OcrProcessJob.perform_now(card.id) }.not_to raise_error
      expect(race_triggered).to be(true)
      expect(card.reload.ocr_status).to eq("pending")
      expect(card.raw_ocr_response).to be_nil
      expect(TimecardOcr::OcrService).not_to have_received(:process)

      # The OcrProcessJob queued by ScanUploadJob can now claim and complete it cleanly.
      OcrProcessJob.perform_now(card.id)
      expect(TimecardOcr::OcrService).to have_received(:process).once
      expect(card.reload.ocr_status).to eq("complete")
    end

    it "leaves the timecard pending without enqueueing OCR when an async scanner adapter returns pending" do
      scanner = enforce_upload_scans!
      scanner.result = "pending"

      card = Timecard.create!(
        company: company,
        image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
        image_hash: SecureRandom.hex(32),
        ocr_status: "pending",
        scan_status: "pending"
      )
      clear_enqueued_jobs

      expect { ScanUploadJob.perform_now("Timecard", card.id) }.not_to raise_error
      expect(card.reload.scan_status).to eq("pending")
      expect(card.ocr_status).to eq("pending")
      expect(card.raw_ocr_response).to be_nil
      expect(enqueued_jobs).to be_empty
    end
  end

  describe "3. Portal message attach flow" do
    let!(:client) { create(:user, :with_client_assignment, company: company, organization: organization, role: "client") }
    let!(:other_client) { create(:user, :with_client_assignment, company: company, organization: organization, role: "client") }
    let!(:staff) { create(:user, company: company, organization: organization, role: "accountant") }
    let!(:thread) { create(:client_portal_thread, company: company, created_by: client) }

    before do
      allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
      create(:company_assignment, user: staff, company: company)
      PortalNotificationRecipient.create!(company: company, user: staff)
      [ Api::V1::Client::PortalMessagesController, Api::V1::Client::DocumentsController,
        Api::V1::Client::PortalFileRequestsController ].each do |controller|
        stub_portal_user(controller, client, company)
      end
      [ Api::V1::Admin::PortalMessagesController, Api::V1::Admin::ClientDocumentsController,
        Api::V1::Admin::PortalFileRequestsController ].each do |controller|
        stub_portal_user(controller, staff, company)
      end
    end

    it "keeps composer upload-then-send and download working when enforcement is off" do
      post "/api/v1/client/documents", params: {
        files: [ synthetic_pdf("hours.pdf", marker: "off") ],
        category: "payroll_source",
        for_message: true,
        upload_key: "msg-off-1"
      }
      expect(response).to have_http_status(:created)
      doc_id = response.parsed_body.dig("data", 0, "id")
      expect(ClientDocument.find(doc_id).scan_status).to eq("not_scanned")

      post "/api/v1/client/portal_threads/#{thread.id}/messages", params: { body: "Attached", document_ids: [ doc_id ] }
      expect(response).to have_http_status(:created)

      get "/api/v1/client/documents/#{doc_id}/download"
      expect(response).to have_http_status(:ok)

      # With the default Noop adapter (initial_status != "pending"), even a fresh
      # same-author composer upload marked pending is refused.
      stray_pending = create(
        :client_document,
        company: company,
        uploaded_by: client,
        uploaded_for_message: true,
        scan_status: "pending"
      )
      expect do
        post "/api/v1/client/portal_threads/#{thread.id}/messages", params: { body: "Stray pending", document_ids: [ stray_pending.id ] }
      end.to change(ClientPortalMessage, :count).by(0)
        .and change(PortalMessageAttachment, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("details", "client_document").join).to include("safety check")
    end

    it "allows attaching a fresh same-author pending composer upload while gating reads until clean, and refuses arbitrary pending/infected/error IDs" do
      scanner = enforce_upload_scans!

      # 1. Fresh composer upload starts pending and can be attached immediately.
      post "/api/v1/client/documents", params: {
        files: [ synthetic_pdf("hours.pdf", marker: "on") ],
        category: "payroll_source",
        for_message: true,
        upload_key: "msg-on-1"
      }
      expect(response).to have_http_status(:created)
      doc = ClientDocument.find(response.parsed_body.dig("data", 0, "id"))
      expect(doc.scan_status).to eq("pending")
      expect(doc.uploaded_for_message).to be(true)

      post "/api/v1/client/portal_threads/#{thread.id}/messages", params: { body: "Fresh upload", document_ids: [ doc.id ] }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "documents", 0)).to include(
        "id" => doc.id,
        "scan_status" => "pending",
        "preview_available" => false
      )

      # 2. Downloads and previews remain gated while pending (both client and staff).
      [
        "/api/v1/client/documents/#{doc.id}/download",
        "/api/v1/client/documents/#{doc.id}/preview",
        "/api/v1/admin/client_documents/#{doc.id}/download",
        "/api/v1/admin/client_documents/#{doc.id}/preview"
      ].each do |path|
        get path
        expect(response).to have_http_status(:unprocessable_content), "expected #{path} to be blocked while pending"
        expect(response.parsed_body.fetch("error")).to include("safety check")
      end

      # 3. Re-attaching the already-attached pending document to a second message is refused.
      expect do
        post "/api/v1/client/portal_threads/#{thread.id}/messages", params: { body: "Reuse pending", document_ids: [ doc.id ] }
      end.to change(ClientPortalMessage, :count).by(0)
        .and change(PortalMessageAttachment, :count).by(0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("details", "client_document").join).to include("safety check")

      # 4. Once ScanClientDocumentJob marks it clean, downloads and previews work.
      scanner.result = "clean"
      ScanClientDocumentJob.perform_now(doc.id)
      expect(doc.reload.scan_status).to eq("clean")

      get "/api/v1/client/documents/#{doc.id}/download"
      expect(response).to have_http_status(:ok)
      get "/api/v1/admin/client_documents/#{doc.id}/download"
      expect(response).to have_http_status(:ok)

      # 5. Arbitrary pre-existing pending/infected/error/not_scanned/stale/other-author/other-company documents stay refused.
      other_company = create(:company, organization: organization)
      refused_docs = {
        library_pending: [ create(:client_document, company: company, uploaded_by: client, uploaded_for_message: false, scan_status: "pending"), "safety check" ],
        other_author_pending: [ create(:client_document, company: company, uploaded_by: other_client, uploaded_for_message: true, scan_status: "pending"), "safety check" ],
        stale_composer_pending: [ create(:client_document, company: company, uploaded_by: client, uploaded_for_message: true, scan_status: "pending", created_at: 20.minutes.ago), "safety check" ],
        composer_infected: [ create(:client_document, company: company, uploaded_by: client, uploaded_for_message: true, scan_status: "infected"), "safety check" ],
        composer_error: [ create(:client_document, company: company, uploaded_by: client, uploaded_for_message: true, scan_status: "error"), "safety check" ],
        composer_not_scanned: [ create(:client_document, company: company, uploaded_by: client, uploaded_for_message: true, scan_status: "not_scanned"), "safety check" ],
        composer_archived: [ create(:client_document, company: company, uploaded_by: client, uploaded_for_message: true, scan_status: "pending", archived_at: Time.current), "archived" ],
        other_company_pending: [ create(:client_document, company: other_company, uploaded_by: client, uploaded_for_message: true, scan_status: "pending"), "not found" ]
      }

      refused_docs.each do |label, (bad_doc, expected_reason)|
        expect do
          post "/api/v1/client/portal_threads/#{thread.id}/messages", params: { body: "Bad #{label}", document_ids: [ bad_doc.id ] }
        end.to change(ClientPortalMessage, :count).by(0)
          .and change(PortalMessageAttachment, :count).by(0)
        expect(response).to have_http_status(:unprocessable_content), "expected #{label} to be refused"
        expect(response.parsed_body.dig("details", "client_document").join).to include(expected_reason),
          "expected #{label} error to mention #{expected_reason}, got #{response.parsed_body.inspect}"
      end
    end

    it "keeps file-request acceptance gated until the freshly attached pending response finishes clean" do
      scanner = enforce_upload_scans!
      request_record = PortalFileRequest.create!(
        company: company,
        client_portal_thread: thread,
        requested_by: staff,
        requested_by_name_snapshot: staff.name,
        title: "Bank statement",
        category: "misc",
        status: "requested"
      )
      post "/api/v1/client/documents", params: {
        files: [ synthetic_pdf("statement.pdf", marker: "req") ],
        category: "misc",
        for_message: true,
        upload_key: "req-resp-1"
      }
      doc = ClientDocument.find(response.parsed_body.dig("data", 0, "id"))

      post "/api/v1/client/portal_file_requests/#{request_record.id}/respond", params: { document_ids: [ doc.id ], body: "Uploaded" }
      expect(response).to have_http_status(:created), response.body

      post "/api/v1/admin/portal_file_requests/#{request_record.id}/accept",
        params: { response_message_id: request_record.reload.last_response_message_id }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to eq("The file that was sent is still being checked for safety. Try accepting again shortly.")
      expect(request_record.reload.status).to eq("responded")

      ClientDocument.where(id: doc.id).update_all(scan_status: "infected")
      post "/api/v1/admin/portal_file_requests/#{request_record.id}/accept",
        params: { response_message_id: request_record.reload.last_response_message_id }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to eq("The file that was sent did not pass the safety check. Ask the client again instead.")

      ClientDocument.where(id: doc.id).update_all(scan_status: "pending")
      scanner.result = "clean"
      ScanClientDocumentJob.perform_now(doc.id)

      post "/api/v1/admin/portal_file_requests/#{request_record.id}/accept",
        params: { response_message_id: request_record.reload.last_response_message_id }
      expect(response).to have_http_status(:created), response.body
      expect(request_record.reload.status).to eq("accepted")
    end
  end

  describe "4. Invoice assistant images" do
    let!(:session) { create(:invoice_chat_session, organization: organization, company: company, created_by: admin, updated_by: admin) }
    let!(:recipient) { create(:invoice_recipient, organization: organization, company: company, name: "Pacific Corp") }

    before do
      allow_any_instance_of(Api::V1::Admin::InvoiceChatSessionsController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(Api::V1::Admin::InvoiceChatSessionsController).to receive(:current_company_id).and_return(company.id)
    end

    def stub_openrouter!
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("OPENROUTER_API_KEY").and_return("test-key")
      raw = {
        "status" => "preview",
        "message" => "Ready.",
        "invoice_recipient_id" => recipient.id,
        "line_items" => [ { "description" => "Services", "quantity" => 1, "rate" => 250 } ]
      }
      allow(HTTParty).to receive(:post).and_return(double("HTTParty::Response", success?: true, dig: raw.to_json))
    end

    it "keeps synchronous invoice attachments working when enforcement is off (even with a pending-first scanner) and withholds blocked persisted messages" do
      stub_openrouter!
      storage = instance_double(R2StorageService, download_with_limit: "fake-jpeg-bytes", delete: true)
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(InvoiceAiAttachmentStorageService).to receive(:upload).and_return("invoice-assistant/org-1/session-1/rollout.jpg")

      # Rollout phase: scanner adapter returns initial_status == "pending", enforcement is OFF.
      allow(ClientDocumentScanner).to receive_messages(enforcement: false, adapter: UploadScanHelpers::FakeScanner.new)

      Tempfile.create([ "invoice-chat-rollout", ".jpg" ]) do |file|
        file.binmode
        file.write("\xFF\xD8\xFF\xE0fakejpeg")
        file.rewind
        upload = Rack::Test::UploadedFile.new(file.path, "image/jpeg", original_filename: "receipt.jpg")

        post "/api/v1/admin/invoice_chat_sessions/#{session.id}/message",
          params: { content: "Invoice Pacific Corp", images: [ upload ] }

        expect(response).to have_http_status(:ok), response.body
        expect(HTTParty).to have_received(:post).once
        expect(session.messages.where(role: "user").last.scan_status).to eq("pending")
      end

      message = create(:invoice_chat_message, invoice_chat_session: session, image_urls: [ "invoice-assistant/a.jpg" ], scan_status: "not_scanned")
      expect do
        InvoiceAiPreviewService.new(company: company, user: admin, session: session, message: "Draft invoice", image_urls: message.image_urls).call
      end.not_to raise_error

      get "/api/v1/admin/invoice_chat_sessions/#{session.id}"
      expect(response).to have_http_status(:ok)
      payload = response.parsed_body.dig("invoice_chat_session", "messages").find { |m| m["id"] == message.id }
      expect(payload["image_urls"]).to eq([ "invoice-assistant/a.jpg" ])
      expect(payload).not_to have_key("attachments_withheld_until_scanned")

      %w[pending infected error].each do |status|
        InvoiceChatMessage.where(id: message.id).update_all(scan_status: status)

        get "/api/v1/admin/invoice_chat_sessions/#{session.id}"
        payload = response.parsed_body.dig("invoice_chat_session", "messages").find { |m| m["id"] == message.id }
        expect(payload["image_urls"]).to eq([])
        expect(payload["attachments_withheld_until_scanned"]).to be(true)
      end
    end

    it "refuses synchronous invoice attachments with an accurate error when enforcement is on, and withholds non-clean persisted messages until clean" do
      enforce_upload_scans!
      stub_openrouter!
      storage = instance_double(R2StorageService, download_with_limit: "fake-jpeg-bytes", delete: true)
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(InvoiceAiAttachmentStorageService).to receive(:upload).and_return("invoice-assistant/org-1/session-1/pending.jpg")

      # Direct upload in POST /message is blocked BEFORE uploading to R2 or calling OpenRouter.
      Tempfile.create([ "invoice-chat", ".jpg" ]) do |file|
        file.binmode
        file.write("\xFF\xD8\xFF\xE0fakejpeg")
        file.rewind
        upload = Rack::Test::UploadedFile.new(file.path, "image/jpeg", original_filename: "receipt.jpg")

        post "/api/v1/admin/invoice_chat_sessions/#{session.id}/message",
          params: { content: "Invoice Pacific Corp", images: [ upload ] }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to eq(ClientDocumentScanner::SYNCHRONOUS_UPLOAD_ENFORCEMENT_ERROR)
        expect(response.parsed_body.fetch("error")).not_to include("try again later")
        expect(InvoiceAiAttachmentStorageService).not_to have_received(:upload)
        expect(storage).not_to have_received(:delete)
        expect(HTTParty).not_to have_received(:post)
        expect(session.messages.reload).to be_empty
      end

      # Direct service call with attachment references also fails closed before downloading bytes.
      expect do
        InvoiceAiPreviewService.new(company: company, user: admin, session: session, message: "Use image", image_urls: [ "invoice-assistant/b.jpg" ]).call
      end.to raise_error(ClientDocumentScanner::Blocked, ClientDocumentScanner::SYNCHRONOUS_UPLOAD_ENFORCEMENT_ERROR)
      expect(storage).not_to have_received(:download_with_limit)

      # Text-only messages without attachments still work normally.
      post "/api/v1/admin/invoice_chat_sessions/#{session.id}/message", params: { content: "Invoice Pacific Corp $250" }
      expect(response).to have_http_status(:ok), response.body
      expect(HTTParty).to have_received(:post).once

      # Persisted message attachments in session show: withheld for everything except clean.
      chat_message = create(:invoice_chat_message, invoice_chat_session: session, image_urls: [ "invoice-assistant/b.jpg" ], scan_status: "pending")
      (statuses - [ "clean" ]).each do |status|
        InvoiceChatMessage.where(id: chat_message.id).update_all(scan_status: status)

        get "/api/v1/admin/invoice_chat_sessions/#{session.id}"
        payload = response.parsed_body.dig("invoice_chat_session", "messages").find { |m| m["id"] == chat_message.id }
        expect(payload["image_urls"]).to eq([])
        expect(payload["attachments_withheld_until_scanned"]).to be(true)
      end

      InvoiceChatMessage.where(id: chat_message.id).update_all(scan_status: "clean")

      get "/api/v1/admin/invoice_chat_sessions/#{session.id}"
      payload = response.parsed_body.dig("invoice_chat_session", "messages").find { |m| m["id"] == chat_message.id }
      expect(payload["image_urls"]).to eq([ "invoice-assistant/b.jpg" ])
      expect(payload).not_to have_key("attachments_withheld_until_scanned")
    end
  end

  describe "5. Staff intake parsing and QuickBooks parsing" do
    before do
      allow_any_instance_of(Api::V1::Admin::PayrollIntakeImportsController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(Api::V1::Admin::PayrollIntakeImportsController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::HistoricalImportsController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(Api::V1::Admin::HistoricalImportsController).to receive(:current_company_id).and_return(company.id)
    end

    after do
      cleanup_quickbooks_history_uploads
      FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("historical-payroll"))
    end

    describe "PayrollIntakeDocument reads, parsing, download, preview, and apply" do
      let!(:pay_period) do
        create(:pay_period, company: company, start_date: Date.new(2026, 6, 14), end_date: Date.new(2026, 6, 27),
          pay_date: Date.new(2026, 7, 3), status: "draft")
      end

      before do
        company.update!(payroll_intake_source_types: [ "spike_email", "mosa_revel" ])
        CompanyWorkweek.create!(
          company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          source: "operator_confirmed", confirmation_status: "confirmed", effective_on: Date.new(2026, 1, 1),
          confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed workweek for scan gate test"
        )
      end

      def retained_intake_doc(scan_status: "not_scanned", bytes: "%PDF-1.4\nintake", period: pay_period,
                              source_type: "spike_email", source_role: "email_attachment")
        session = create(:payroll_intake_session, company: company, pay_period: period, source_type: source_type, status: "draft")
        key = "payroll-intake/#{company.id}/#{period.id}/#{SecureRandom.uuid}/source.pdf"
        R2StorageService.new.upload(key, bytes, content_type: "application/pdf")
        doc = session.documents.create!(
          document_type: "pdf",
          source_role: source_role,
          position: 0,
          filename: "hours.pdf",
          content_type: "application/pdf",
          storage_reference: key,
          byte_size: bytes.bytesize,
          sha256: Digest::SHA256.hexdigest(bytes),
          verification_status: "verified",
          verified_at: Time.current,
          scan_status: scan_status
        )
        session.update!(status: "previewed")
        [ session, doc ]
      end

      it "keeps not_scanned intake docs working when enforcement is off, and blocks pending/infected/error" do
        session, doc = retained_intake_doc(scan_status: "not_scanned")

        get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/#{session.id}/documents/#{doc.id}/download"
        expect(response).to have_http_status(:ok)

        get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/#{session.id}/documents/#{doc.id}/preview"
        expect(response).to have_http_status(:ok)

        expect(PayrollIntake::SourcePackageVerifier.new(session: session).verified_bytes!(doc)).to eq("%PDF-1.4\nintake")

        %w[pending infected error].each do |status|
          PayrollIntakeDocument.where(id: doc.id).update_all(scan_status: status)
          doc.reload

          expect { PayrollIntake::SourcePackageVerifier.new(session: session).verified_bytes!(doc) }
            .to raise_error(ClientDocumentScanner::Blocked)

          get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/#{session.id}/documents/#{doc.id}/download"
          expect(response).to have_http_status(:unprocessable_content)
        end
      ensure
        R2StorageService.new.delete(doc.storage_reference) if doc
      end

      it "allows direct staff intake file preview when enforcement is off even with a pending-first scanner" do
        allow(ClientDocumentScanner).to receive_messages(enforcement: false, adapter: UploadScanHelpers::FakeScanner.new)
        extractor = instance_double(
          PayrollIntake::AiExtractor,
          call: {
            rows: [
              { "employee_name" => "Alice Barista", "week1_hours" => 38, "week2_hours" => 40, "week1_tips" => 50, "week2_tips" => 75 }
            ],
            detected_period: { "start_date" => "2026-06-14", "end_date" => "2026-06-27" },
            warnings: []
          }
        )
        allow(PayrollIntake::AiExtractor).to receive(:new).and_return(extractor)

        upload = Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4\nrollout-intake"), "application/pdf", original_filename: "hours.pdf")
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview",
          params: { source_type: "spike_email", files: [ upload ] }

        expect(response).to have_http_status(:ok), response.body
        created_session = PayrollIntakeSession.find(response.parsed_body.dig("import", "id"))
        created_doc = created_session.documents.first
        expect(created_doc.scan_status).to eq("pending")
      ensure
        R2StorageService.new.delete(created_doc.storage_reference) if created_doc&.storage_reference.present?
      end

      it "refuses direct file preview and unscanned/pending/infected/error intake docs when enforcement is on, and allows clean and pasted text" do
        enforce_upload_scans!

        # Direct staff file upload to PreviewService is blocked before AI/parser touches bytes.
        upload = Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4\nuntrusted"), "application/pdf", original_filename: "hours.pdf")
        expect(PayrollIntake::AiExtractor).not_to receive(:new)
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview",
          params: { source_type: "spike_email", files: [ upload ] }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to eq(ClientDocumentScanner::SYNCHRONOUS_UPLOAD_ENFORCEMENT_ERROR)
        expect(response.parsed_body.fetch("error")).not_to include("try again later")

        # Pasted-text-only intake (no file upload) still works with enforcement on.
        pasted = <<~TEXT
          Spike Coffee Roasters Payroll
          Pay period: 06/14/2026 - 06/27/2026
          Employee,Week 1 Hours,Week 2 Hours,Week 1 Tips,Week 2 Tips
          Alice Barista,38,42,$50.25,$75.75
        TEXT
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview",
          params: { source_type: "spike_email", pasted_text: pasted }
        expect(response).to have_http_status(:ok), response.body

        # Persisted file-backed PayrollIntakeDocument: blocked for all non-clean statuses, allowed for clean.
        file_period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 28), end_date: Date.new(2026, 7, 11),
          pay_date: Date.new(2026, 7, 17), status: "draft")
        session, doc = retained_intake_doc(scan_status: "pending", period: file_period,
          source_type: "mosa_revel", source_role: "revel_hours")
        (statuses - [ "clean" ]).each do |status|
          PayrollIntakeDocument.where(id: doc.id).update_all(scan_status: status)
          doc.reload

          expect { PayrollIntake::SourcePackageVerifier.new(session: session).verified_bytes!(doc) }
            .to raise_error(ClientDocumentScanner::Blocked)
          expect { PayrollIntake::ApplyService.new(session: session, actor: admin).call }
            .to raise_error(ClientDocumentScanner::Blocked)
          expect do
            PayrollIntake::ApplyService.new(session: session, actor: admin).apply_reviewed_import!(
              import_record: double("PayrollImportRecord"),
              matched_data: [],
              disposition_plan: double("DispositionPlan", decisions: []),
              tips_paid_out_from_tips: false
            )
          end.to raise_error(ClientDocumentScanner::Blocked)
          expect do
            PayrollIntake::PreviewService.new(
              pay_period: file_period, source_type: "mosa_revel", files: [], actor: admin, carry_forward: true
            ).call
          end.to raise_error(ClientDocumentScanner::Blocked)

          get "/api/v1/admin/pay_periods/#{file_period.id}/payroll_intake_imports/#{session.id}/documents/#{doc.id}/download"
          expect(response).to have_http_status(:unprocessable_content)
          get "/api/v1/admin/pay_periods/#{file_period.id}/payroll_intake_imports/#{session.id}/documents/#{doc.id}/preview"
          expect(response).to have_http_status(:unprocessable_content)
        end

        PayrollIntakeDocument.where(id: doc.id).update_all(scan_status: "clean")
        doc.reload
        expect(PayrollIntake::SourcePackageVerifier.new(session: session).verified_bytes!(doc)).to eq("%PDF-1.4\nintake")

        get "/api/v1/admin/pay_periods/#{file_period.id}/payroll_intake_imports/#{session.id}/documents/#{doc.id}/download"
        expect(response).to have_http_status(:ok)
        get "/api/v1/admin/pay_periods/#{file_period.id}/payroll_intake_imports/#{session.id}/documents/#{doc.id}/preview"
        expect(response).to have_http_status(:ok)
      ensure
        R2StorageService.new.delete(doc.storage_reference) if doc
      end
    end

    describe "QuickBooks bundle and cutover verification parsing" do
      it "keeps QuickBooks bundle preview and cutover re-parsing working when enforcement is off" do
        post "/api/v1/admin/historical_imports/preview", params: { files: quickbooks_history_uploads + quickbooks_tax_wage_uploads }
        expect(response).to have_http_status(:ok), response.body

        batch = HistoricalImportBatch.find(response.parsed_body.dig("data", "id"))
        batch.historical_workers.update_all(mapping_status: "archive_only")
        QuickbooksHistory::LifecycleService.new(batch: batch, actor: admin).apply!(
          acknowledgement: QuickbooksHistory::LifecycleService::ACKNOWLEDGEMENT
        )

        result = QuickbooksHistory::CutoverVerificationService.new(batch: batch.reload, actor: admin).call
        expect(result.passed).to be(true)
      end

      it "keeps QuickBooks bundle preview working when enforcement is off even with a pending-first scanner" do
        allow(ClientDocumentScanner).to receive_messages(enforcement: false, adapter: UploadScanHelpers::FakeScanner.new)

        post "/api/v1/admin/historical_imports/preview", params: { files: quickbooks_history_uploads + quickbooks_tax_wage_uploads }
        expect(response).to have_http_status(:ok), response.body

        batch = HistoricalImportBatch.find(response.parsed_body.dig("data", "id"))
        expect(batch.historical_import_source_files.pluck(:scan_status).uniq).to eq([ "pending" ])
      end

      it "refuses QuickBooks bundle parsing before reading spreadsheets when enforcement is on, and gates cutover re-parsing until clean" do
        # Create an applied batch first (as if migrated/scanned before switch-on).
        post "/api/v1/admin/historical_imports/preview", params: { files: quickbooks_history_uploads + quickbooks_tax_wage_uploads }
        expect(response).to have_http_status(:ok), response.body
        batch = HistoricalImportBatch.find(response.parsed_body.dig("data", "id"))
        batch.historical_workers.update_all(mapping_status: "archive_only")
        QuickbooksHistory::LifecycleService.new(batch: batch, actor: admin).apply!(
          acknowledgement: QuickbooksHistory::LifecycleService::ACKNOWLEDGEMENT
        )

        enforce_upload_scans!

        # Direct QuickBooks upload preview is refused BEFORE SpreadsheetReader parses untrusted bytes.
        allow(QuickbooksHistory::SpreadsheetReader).to receive(:read).and_call_original
        post "/api/v1/admin/historical_imports/preview", params: { files: quickbooks_history_uploads }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to eq(ClientDocumentScanner::SYNCHRONOUS_UPLOAD_ENFORCEMENT_ERROR)
        expect(response.parsed_body.fetch("error")).not_to include("try again later")
        expect(QuickbooksHistory::SpreadsheetReader).not_to have_received(:read)

        # Cutover re-parsing of retained HistoricalImportSourceFiles refuses non-clean statuses before downloading or parsing.
        (statuses - [ "clean" ]).each do |status|
          batch.historical_import_source_files.update_all(scan_status: status)
          guarded_storage = instance_double(R2StorageService)
          expect(guarded_storage).not_to receive(:download_with_limit)
          allow(R2StorageService).to receive(:new).and_return(guarded_storage)
          expect do
            QuickbooksHistory::CutoverVerificationService.new(batch: batch.reload, actor: admin).call
          end.to raise_error(ClientDocumentScanner::Blocked)
        end
        expect(QuickbooksHistory::SpreadsheetReader).not_to have_received(:read)

        # Once all retained source files are clean, cutover re-parsing succeeds.
        allow(R2StorageService).to receive(:new).and_call_original
        batch.historical_import_source_files.update_all(scan_status: "clean")
        result = QuickbooksHistory::CutoverVerificationService.new(batch: batch.reload, actor: admin).call
        expect(result.passed).to be(true)
      end

      it "refuses verified_bytes!, verify_source_files, LifecycleService#apply!, and LifecycleService#lock! before downloading blocked files" do
        post "/api/v1/admin/historical_imports/preview", params: { files: quickbooks_history_uploads + quickbooks_tax_wage_uploads }
        expect(response).to have_http_status(:ok), response.body
        batch = HistoricalImportBatch.find(response.parsed_body.dig("data", "id"))
        batch.historical_workers.update_all(mapping_status: "archive_only")
        first_source = batch.historical_import_source_files.in_manifest_order.first!

        enforce_upload_scans!

        (statuses - [ "clean" ]).each do |status|
          batch.historical_import_source_files.update_all(scan_status: status)
          guarded_storage = instance_double(R2StorageService)
          expect(guarded_storage).not_to receive(:download_with_limit)
          allow(R2StorageService).to receive(:new).and_return(guarded_storage)

          expect do
            QuickbooksHistory::SourceFileVerificationService.new(
              batch: batch.reload,
              actor: admin,
              storage: guarded_storage,
              audit: false
            ).verified_bytes!(first_source.reload)
          end.to raise_error(ClientDocumentScanner::Blocked, /safety check/)

          post "/api/v1/admin/historical_imports/#{batch.id}/verify_source_files"
          expect(response).to have_http_status(:unprocessable_content), "verify_source_files should refuse #{status}"
          expect(response.parsed_body.fetch("error")).to include("safety check")

          expect do
            QuickbooksHistory::LifecycleService.new(batch: batch.reload, actor: admin).apply!(
              acknowledgement: QuickbooksHistory::LifecycleService::ACKNOWLEDGEMENT
            )
          end.to raise_error(ArgumentError, /safety check/)
          expect(batch.reload.status).to eq("previewed")

          post "/api/v1/admin/historical_imports/#{batch.id}/apply",
            params: { acknowledgement: QuickbooksHistory::LifecycleService::ACKNOWLEDGEMENT }
          expect(response).to have_http_status(:unprocessable_content), "apply should return 422 for #{status}"
          expect(response.parsed_body.fetch("error")).to include("safety check")
          expect(batch.reload.status).to eq("previewed")
        end

        # Apply cleanly once files are clean, then verify lock! refuses blocked files before downloading.
        allow(R2StorageService).to receive(:new).and_call_original
        batch.historical_import_source_files.update_all(scan_status: "clean")
        QuickbooksHistory::LifecycleService.new(batch: batch.reload, actor: admin).apply!(
          acknowledgement: QuickbooksHistory::LifecycleService::ACKNOWLEDGEMENT
        )
        expect(batch.reload.status).to eq("applied")

        %w[pending infected error not_scanned].each do |status|
          batch.historical_import_source_files.update_all(scan_status: status)
          guarded_storage = instance_double(R2StorageService)
          expect(guarded_storage).not_to receive(:download_with_limit)
          allow(R2StorageService).to receive(:new).and_return(guarded_storage)

          expect do
            QuickbooksHistory::LifecycleService.new(batch: batch.reload, actor: admin).lock!
          end.to raise_error(ArgumentError, /safety check/)
          expect(batch.reload.status).to eq("applied")

          post "/api/v1/admin/historical_imports/#{batch.id}/lock"
          expect(response).to have_http_status(:unprocessable_content), "lock should return 422 for #{status}"
          expect(response.parsed_body.fetch("error")).to include("safety check")
          expect(batch.reload.status).to eq("applied")
        end
      end
    end
  end
end
