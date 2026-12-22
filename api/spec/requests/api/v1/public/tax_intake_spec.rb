# frozen_string_literal: true

require "rails_helper"

# p3.06 (#987): anonymous Public Personal Tax Intake. Host-resolved,
# non-credentialed CORS; fail-closed isolation and switch checks; staged,
# encrypted submissions that never touch a live tax client or return and never
# reveal a duplicate-email match; submission-bound upload tokens with
# anonymous caps; every request in tax_audit_logs as public_intake.
RSpec.describe "Api::V1::Public::TaxIntake", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:submissions_path) { "/api/v1/public/tax_intake/submissions" }

  around do |example|
    with_intake_base_domain { example.run }
  ensure
    FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT)
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    WebsiteHostRegistry.invalidate_public_hosts!
  end
  after { RlsDatabase.reset_isolated_runtime_cache! }

  def submit(origin, answers = intake_answers)
    post submissions_path, params: { submission: answers }, headers: { "Origin" => origin }, as: :json
  end

  def upload(origin, submission_id, token, file = intake_pdf, category: "w2")
    post "#{submissions_path}/#{submission_id}/documents", params: { file: file, category: category },
      headers: { "Origin" => origin, TaxIntakeUploadToken::HEADER => token }
  end

  def staged_submission!(origin)
    submit(origin)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("submission")
  end

  def intake_audit_entries
    TenantScope.as_tax_system(reason: "Read spec intake audit entries", actor: "spec") do
      TaxAuditLog.where(actor_type: "public_intake").order(:id).to_a
    end
  end

  describe "host resolution, CORS and fail-closed gates" do
    it "answers a published intake site's preflight without credentials, and nobody else's" do
      origin = intake_site!(organization, label: "alpha-intake")
      process :options, submissions_path, headers: { "Origin" => origin, "Access-Control-Request-Method" => "POST",
        "Access-Control-Request-Headers" => "content-type" }
      expect(response.headers["Access-Control-Allow-Origin"]).to eq(origin)
      expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil

      process :options, submissions_path, headers: { "Origin" => "https://unknown.sites.#{TaxIntakeSpecHelpers::INTAKE_BASE_DOMAIN}",
        "Access-Control-Request-Method" => "POST" }
      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil

      # Only POST on the intake routes, never another site path or method.
      process :options, "/api/v1/tax_practice/intake_submissions", headers: { "Origin" => origin,
        "Access-Control-Request-Method" => "GET" }
      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
    end

    it "refuses an unknown host (404), an unentitled or switched-off organization (403), and fails closed (503)" do
      submit("https://unknown.sites.#{TaxIntakeSpecHelpers::INTAKE_BASE_DOMAIN}")
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("code" => "tax_intake_unavailable")
      submit(nil)
      expect(response).to have_http_status(:not_found)

      unentitled = intake_site!(other_org, label: "bravo-intake", entitle: false)
      submit(unentitled)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_intake_disabled")

      origin = intake_site!(organization, label: "alpha-intake")
      TenantScope.as_system(reason: "Spec switch off") do
        OrganizationModuleSwitch.for_organization(organization).for_key(OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY)
          .open.find_each { |switch| switch.update!(turned_off_at: Time.current, off_reason: "Spec") }
      end
      submit(origin)
      expect(response).to have_http_status(:not_found)

      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "spec")
      submit(origin)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "tax_isolation_unavailable")
      expect(TenantScope.as_tax_system(reason: "Count spec submissions", actor: "spec") { TaxIntakeSubmission.count }).to eq(0)
      expect(intake_audit_entries.map(&:outcome)).to all(eq("denied"))
    end
  end

  describe "origin cache, custom domains and request hygiene" do
    it "accepts a verified custom domain's origin" do
      intake_site!(organization, label: "alpha-intake")
      TenantScope.with_website_org(organization.id) do
        site = TenantSite.find_by!(organization: organization, site_host_label: "alpha-intake")
        site.domains.create!(hostname: "intake.example.test", dns_status: "pending", ssl_status: "pending")
          .update!(dns_status: "verified", ssl_status: "active", verified_at: Time.current)
      end
      submit("https://intake.example.test")
      expect(response).to have_http_status(:created), response.body
      expect(response.headers["Access-Control-Allow-Origin"]).to eq("https://intake.example.test")
      expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil
      # Only a non-https or non-exact origin form is refused.
      submit("http://intake.example.test")
      expect(response).to have_http_status(:not_found)
    end

    it "answers CORS from the shared public-host snapshot, follows the intake switch, and fails closed on a database error" do
      origin = intake_site!(organization, label: "alpha-intake")
      host = "alpha-intake.sites.#{TaxIntakeSpecHelpers::INTAKE_BASE_DOMAIN}"
      unknown = "https://unknown.sites.#{TaxIntakeSpecHelpers::INTAKE_BASE_DOMAIN}"
      expect(WebsiteHostRegistry.public_tax_intake_origin?(origin)).to be(true)
      expect(WebsiteHostRegistry.public_form_origin?(origin)).to be(true)
      expect(WebsiteHostRegistry.public_tax_intake_origin?(unknown)).to be(false)
      # Built from active sites only: a visitor's hostname is never a key.
      expect(WebsiteHostRegistry.public_hosts).to eq(host => %w[public_forms tax_public_intake])

      TenantScope.as_system(reason: "Spec intake switch off") do
        OrganizationModuleSwitch.for_organization(organization).for_key(OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY)
          .open.find_each { |switch| switch.update!(turned_off_at: Time.current, off_reason: "Spec") }
      end
      expect(WebsiteHostRegistry.public_tax_intake_origin?(origin)).to be(false)
      expect(WebsiteHostRegistry.public_form_origin?(origin)).to be(true)

      WebsiteHostRegistry.invalidate_public_hosts!
      allow(WebsiteHostRegistry).to receive(:resolve).and_raise(ActiveRecord::ConnectionNotEstablished, "spec outage")
      env = Rack::MockRequest.env_for(submissions_path, method: "POST", "HTTP_ORIGIN" => origin)
      expect(PayrollCors.public_tax_intake_origin_allowed?(origin, env)).to be(false)
    end

    it "is paused during write maintenance" do
      origin = intake_site!(organization, label: "alpha-intake")
      original = ENV.fetch("WRITE_MAINTENANCE", nil)
      ENV["WRITE_MAINTENANCE"] = "true"
      submit(origin)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "write_maintenance")
    ensure
      original.nil? ? ENV.delete("WRITE_MAINTENANCE") : ENV["WRITE_MAINTENANCE"] = original
    end

    it "refuses a questionnaire over 64 KB before parsing it, chunked or not" do
      origin = intake_site!(organization, label: "alpha-intake")
      submit(origin, intake_answers(comments: "x" * 4_000, other_income: "y" * 4_000).merge(padding: "z" * 70.kilobytes))
      expect(response).to have_http_status(:content_too_large)
      expect(response.parsed_body).to include("code" => "tax_intake_too_large")

      parsed = false
      app = ->(env) { parsed = env["rack.input"].read.bytesize; [ 200, {}, [ "ok" ] ] }
      chunked = lambda do |bytes|
        Rack::MockRequest.env_for(submissions_path, method: "POST", input: "a" * bytes, "CONTENT_TYPE" => "application/json")
          .tap { |env| env.delete("CONTENT_LENGTH") }.merge("HTTP_TRANSFER_ENCODING" => "chunked")
      end
      allow(PayrollTelemetry).to receive(:log).and_call_original
      status, = PublicTaxIntakeBodyLimit.new(app).call(chunked.call(PublicTaxIntakeBodyLimit::MAX_BODY_BYTES + 1))
      expect(status).to eq(413)
      expect(parsed).to be(false)
      # Refused before the controller, so recorded in telemetry, not tax_audit_logs.
      expect(PayrollTelemetry).to have_received(:log).with(:warn, "tax_intake_body_too_large",
        hash_including(chunked: true, declared_length: nil))
      status, = PublicTaxIntakeBodyLimit.new(app).call(chunked.call(1_000))
      expect([ status, parsed ]).to eq([ 200, 1_000 ])
      # A chunked multipart questionnaire gets the same 64 KB cap.
      multipart = chunked.call(PublicTaxIntakeBodyLimit::MAX_BODY_BYTES + 1)
        .merge("CONTENT_TYPE" => "multipart/form-data; boundary=spec")
      parsed = false
      status, = PublicTaxIntakeBodyLimit.new(app).call(multipart)
      expect([ status, parsed ]).to eq([ 413, false ])
    end

    it "caps a multipart questionnaire at 64 KB too, ahead of the multipart upload budget, readable only by allowed origins" do
      origin = intake_site!(organization, label: "alpha-intake")
      stack = Rails.application.middleware.middlewares
      expect(stack.index(PublicTaxIntakeBodyLimit)).to be < stack.index(MultipartUploadBodyLimit)

      oversized = -> { intake_pdf(bytes: "%PDF-1.4\n".b + ("a" * 70.kilobytes).b, name: "padding.pdf") }
      post submissions_path, params: { submission: { first_name: "Sample" }, padding: oversized.call },
        headers: { "Origin" => origin }
      expect(request.content_type).to start_with("multipart/form-data")
      expect(response).to have_http_status(:content_too_large)
      expect(response.parsed_body).to include("code" => "tax_intake_too_large")
      expect(response.headers["Access-Control-Allow-Origin"]).to eq(origin)
      expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil

      post submissions_path, params: { submission: { first_name: "Sample" }, padding: oversized.call },
        headers: { "Origin" => "https://untrusted.example.test" }
      expect(response).to have_http_status(:content_too_large)
      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
      expect(TenantScope.as_tax_system(reason: "Count spec submissions", actor: "spec") { TaxIntakeSubmission.count }).to eq(0)
    end

    it "masks every questionnaire value in request logs" do
      env = Rack::MockRequest.env_for(submissions_path, method: "POST")
      TaxPracticeLogPrivacy.new(->(_env) { [ 200, {}, [] ] }).call(env)
      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters + env["action_dispatch.parameter_filter"])
      filtered = filter.filter("submission" => { "first_name" => "Sample", "email" => "sample.filer@example.test",
        "bank_routing_number" => "123456780", "comments" => "my account is 000123456789",
        "dependents" => [ { "name" => "Kid Filer" } ] })
      expect(filtered.to_s).not_to include("Sample", "sample.filer", "123456780", "000123456789", "Kid Filer")
    end
  end

  describe "POST /submissions" do
    let(:origin) { intake_site!(organization, label: "alpha-intake") }

    it "stages an encrypted submission without creating a client, and never reveals a duplicate-email match" do
      existing = as_tax_staff(organization) do
        TaxClient.create!(organization: organization, first_name: "Existing", last_name: "Client",
          email: "sample.filer@example.test", phone: "671-555-0199", mailing_address: "1 Existing Way")
      end

      expect { submit(origin) }.not_to(change { as_tax_staff(organization) { TaxClient.count } })
      expect(response).to have_http_status(:created), response.body
      body = response.parsed_body.fetch("submission")
      expect(body.keys).to contain_exactly("id", "status", "upload_token", "upload_token_expires_at", "upload_limits")
      expect(body).to include("status" => "received")
      expect(body.fetch("upload_limits")).to include("max_files" => 15, "max_total_bytes" => 100.megabytes,
        "max_file_bytes" => 25.megabytes)
      # Nothing about the existing client leaves the server.
      expect(response.body).not_to include("Existing", "671-555-0199", "1 Existing Way", "matched", "tax_client")
      expect(response.headers["Cache-Control"]).to include("no-store")

      submission = intake_submission(organization, body.fetch("id"))
      expect(submission).to have_attributes(status: "pending_review", tax_client_id: nil, tax_return_id: nil,
        matched_tax_client_id: existing.id, source: "public_intake", upload_files_count: 0)
      expect(submission.payload).to include("first_name" => "Sample", "email" => "sample.filer@example.test",
        "bank_account_number" => "000123456789", "tax_year" => Date.current.year - 1)
      # Only the digest of the token's secret is stored, and the payload is ciphertext.
      expect(submission.upload_token_digest).to eq(TaxIntakeUploadToken.verify(body["upload_token"]).digest)
      raw = TenantScope.as_tax_system(reason: "Read raw spec payload", actor: "spec") do
        ActiveRecord::Base.connection.select_one("SELECT payload, upload_token_digest FROM tax_intake_submissions " \
          "WHERE id = '#{submission.id}'").values.join
      end
      expect(raw).not_to include("000123456789", "sample.filer", body["upload_token"])
      expect(as_tax_staff(organization) { TaxReturn.count }).to eq(0)

      entry = intake_audit_entries.last
      expect(entry).to have_attributes(action: "tax_intake.submission_created", outcome: "success", organization_id: organization.id,
        resource_id: submission.id, actor_user_id: nil)
      expect(entry.metadata).to include("matched_existing_client" => true, "matched_tax_client_id" => existing.id)
      expect(entry.metadata.to_json).not_to include("sample.filer", "000123456789")
      expect(payroll_audit_actions).to be_empty
    end

    it "refuses a NUL byte in any answer before it is staged" do
      submit(origin, intake_answers(first_name: "Sam\u0000ple", bank_account_number: "0001\u000023456789",
        dependents: [ { name: "Kid\u0000Filer" } ]))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("fields" => %w[bank_account_number dependents first_name])
      expect(TenantScope.as_tax_system(reason: "Count spec submissions", actor: "spec") { TaxIntakeSubmission.count }).to eq(0)

      result = TaxIntakePayload.build({ "first_name" => "A\u0000B", "last_name" => "Filer", "email" => "a@example.test",
        "notice_acknowledged" => true }, organization: organization)
      expect(result.errors).to eq(%w[first_name])
    end

    describe "front-desk tablet code" do
      def submit_with_code(code)
        post submissions_path, params: { submission: intake_answers(source: "kiosk") },
          headers: { "Origin" => origin, TaxIntakeOfficeToken::HEADER => code }, as: :json
      end

      it "lets the intake page send the code across origins" do
        process :options, submissions_path, headers: { "Origin" => origin, "Access-Control-Request-Method" => "POST",
          "Access-Control-Request-Headers" => "content-type, x-tax-intake-office-token" }
        expect(response.headers["Access-Control-Allow-Origin"]).to eq(origin)
        expect(response.headers["Access-Control-Allow-Headers"].to_s.downcase).to include("x-tax-intake-office-token")
      end

      it "stages a submission sent with the organization's own code and records that a tablet sent it" do
        code, = TaxIntakeOfficeToken.issue(organization_id: organization.id)
        submit_with_code(code)

        expect(response).to have_http_status(:created), response.body
        entry = intake_audit_entries.last
        expect(entry).to have_attributes(action: "tax_intake.submission_created")
        expect(entry.metadata).to include("front_desk_tablet" => true, "source" => "kiosk")
        expect(entry.metadata.to_json).not_to include(code)
      end

      it "refuses another organization's code, which skipped the per-IP limit, and stages nothing" do
        code, = TaxIntakeOfficeToken.issue(organization_id: other_org.id)
        submit_with_code(code)

        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to include("code" => "tax_intake_office_token_mismatch")
        expect(TenantScope.as_tax_system(reason: "Count spec submissions", actor: "spec") { TaxIntakeSubmission.count }).to eq(0)
        expect(intake_audit_entries.last).to have_attributes(outcome: "denied", http_status: 403)
      end

      it "treats a tampered or expired code like no code, since it got the ordinary limit" do
        code, = TaxIntakeOfficeToken.issue(organization_id: organization.id)
        submit_with_code("#{code}x")
        expect(response).to have_http_status(:created), response.body
        expect(intake_audit_entries.last.metadata).not_to have_key("front_desk_tablet")
      end
    end

    it "refuses invalid answers with field names only" do
      submit(origin, intake_answers(email: "not-an-email", bank_routing_number: "123", notice_acknowledged: false))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_intake_invalid",
        "fields" => %w[bank_routing_number email notice_acknowledged])
      expect(response.body).not_to include("not-an-email")
      expect(TenantScope.as_tax_system(reason: "Count spec submissions", actor: "spec") { TaxIntakeSubmission.count }).to eq(0)
    end
  end

  describe "POST /submissions/:id/documents" do
    let(:origin) { intake_site!(organization, label: "alpha-intake") }

    it "stages a pending, unattached upload in quarantine and queues its scan" do
      submission = staged_submission!(origin)
      expect { upload(origin, submission["id"], submission["upload_token"]) }.to have_enqueued_job(ScanTaxReturnDocumentJob)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("document")).to include("scan_status" => "pending", "category" => "w2")
      expect(response.parsed_body.fetch("upload_limits")).to include("files_remaining" => 14)
      expect(response.body).not_to include("tax_quarantine")

      document = intake_documents(organization, submission["id"]).sole
      expect(document).to have_attributes(tax_client_id: nil, tax_return_id: nil, upload_source: "public_intake",
        scan_status: "pending", client_visible: true, storage_key: nil)
      expect(document.quarantine_key).to start_with("tax_quarantine/org/#{organization.id}/tax_intake/#{submission['id']}/")
      expect(File.exist?(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", document.quarantine_key))).to be(true)
      expect(intake_submission(organization, submission["id"])).to have_attributes(upload_files_count: 1,
        upload_bytes_total: document.byte_size)
      expect(intake_audit_entries.last).to have_attributes(event_category: "upload", outcome: "success")
    end

    it "moves a clean staged upload into its submission's vault namespace" do
      scanner = Class.new do
        def initial_status = "pending"
        def scan(document:, storage:) = storage.download(document.scan_storage_keys.first) && "clean"
      end.new
      TaxDocumentScanner.adapter = scanner
      submission = staged_submission!(origin)
      perform_enqueued_jobs { upload(origin, submission["id"], submission["upload_token"]) }
      expect(response).to have_http_status(:created), response.body

      document = intake_documents(organization, submission["id"]).sole
      expect(document).to have_attributes(scan_status: "clean", quarantine_key: nil, tax_return_id: nil)
      expect(document.storage_key).to start_with("tax_vault/org/#{organization.id}/tax_intake/#{submission['id']}/")
    ensure
      TaxDocumentScanner.adapter = nil
    end

    it "refuses a missing, tampered, other-submission or other-organization token with a uniform 404" do
      first = staged_submission!(origin)
      second = staged_submission!(origin)
      other_origin = intake_site!(other_org, label: "bravo-intake")

      upload(origin, first["id"], nil)
      expect(response).to have_http_status(:not_found)
      upload(origin, first["id"], "#{first['upload_token']}x")
      expect(response).to have_http_status(:not_found)
      upload(origin, first["id"], second["upload_token"])
      expect(response).to have_http_status(:not_found)
      upload(other_origin, first["id"], first["upload_token"])
      expect(response).to have_http_status(:not_found)
      expect(intake_documents(organization, first["id"])).to be_empty
    end

    it "refuses an Office or other non-PDF/photo file by name before any file parsing" do
      submission = staged_submission!(origin)
      expect(ClientDocumentFileValidator).not_to receive(:new)
      %w[ledger.xlsx letter.docx archive.zip].each do |name|
        upload(origin, submission["id"], submission["upload_token"],
          Rack::Test::UploadedFile.new(StringIO.new("PK\x03\x04".b), "application/octet-stream", original_filename: name))
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("fields" => %w[file])
      end
      expect(intake_documents(organization, submission["id"])).to be_empty
    end

    it "refuses an expired token, by its own signature and by the submission's expiry" do
      submission = staged_submission!(origin)
      TenantScope.as_tax_system(reason: "Expire a spec intake token", actor: "spec") do
        TaxIntakeSubmission.where(id: submission["id"]).update_all(upload_token_expires_at: 1.minute.from_now,
          submitted_at: 1.day.ago)
      end
      travel_to(2.minutes.from_now) do
        upload(origin, submission["id"], submission["upload_token"])
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to include("code" => "tax_intake_upload_closed")
      end
      travel_to(25.hours.from_now) do
        upload(origin, submission["id"], submission["upload_token"])
        expect(response).to have_http_status(:not_found)
      end
      expect(intake_documents(organization, submission["id"])).to be_empty
    end

    it "enforces the 25 MB per-file and 100 MB per-submission byte caps" do
      submission = staged_submission!(origin)
      size = intake_pdf.size
      stub_const("TaxIntakeSubmission::MAX_FILE_BYTES", size - 1)
      upload(origin, submission["id"], submission["upload_token"])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("fields" => %w[file])

      stub_const("TaxIntakeSubmission::MAX_FILE_BYTES", 25.megabytes)
      stub_const("TaxIntakeSubmission::MAX_TOTAL_BYTES", size + 1)
      upload(origin, submission["id"], submission["upload_token"])
      expect(response).to have_http_status(:created)
      upload(origin, submission["id"], submission["upload_token"])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_intake_upload_limit")
      expect(response.parsed_body.dig("upload_limits", "bytes_remaining")).to eq(1)
    end

    it "enforces the anonymous file type, per-file and per-submission caps" do
      submission = staged_submission!(origin)
      upload(origin, submission["id"], submission["upload_token"],
        Rack::Test::UploadedFile.new(StringIO.new("plain text"), "text/plain", original_filename: "notes.txt"))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("fields" => %w[file])

      stub_const("TaxIntakeSubmission::MAX_FILES", 1)
      upload(origin, submission["id"], submission["upload_token"])
      expect(response).to have_http_status(:created)
      upload(origin, submission["id"], submission["upload_token"])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_intake_upload_limit")
      expect(intake_documents(organization, submission["id"]).size).to eq(1)
      expect(Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", "**", "*.pdf")).size).to eq(1)
    end

    it "fails closed without a real scanner and removes the quarantined copy when the database write fails" do
      submission = staged_submission!(origin)
      allow(TaxDocumentScanner).to receive(:readiness_failure).and_return("no scanner")
      upload(origin, submission["id"], submission["upload_token"])
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "tax_intake_uploads_unavailable")

      allow(TaxDocumentScanner).to receive(:readiness_failure).and_call_original
      allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **attributes|
        raise ActiveRecord::StatementInvalid, "spec audit outage" if attributes[:event_category] == "upload"

        original.call(**attributes)
      end
      upload(origin, submission["id"], submission["upload_token"])
      expect(response).to have_http_status(:service_unavailable)
      expect(intake_documents(organization, submission["id"])).to be_empty
      expect(Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", "**", "*.pdf"))).to be_empty
    end
  end
end
