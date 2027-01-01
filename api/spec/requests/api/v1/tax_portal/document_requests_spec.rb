# frozen_string_literal: true

require "rails_helper"

# p2.56: what a client sees and does when their tax preparer asks for a named
# document. Every example runs under the real non-owner payroll_app role, so
# the tax_portal_* policies are proven too.
RSpec.describe "Tax Client Portal document requests", type: :request do
  include ActiveJob::TestHelper

  let(:base_domain) { "portal-base.example.test" }
  let(:issuer) { "https://clerk.example.test" }
  let(:portal_origin) { "https://lagoon-tax.portal.#{base_domain}" }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(signing_key) }
  let(:jwks_fetch) { ->(_uri) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] } }
  let(:pdf_bytes) { "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n".b }
  let(:scanner_class) do
    Class.new do
      attr_accessor :result

      def initial_status = "pending"

      def scan(document:, storage:)
        storage.download(document.scan_storage_keys.first)
        result
      end
    end
  end
  let(:scanner) { scanner_class.new.tap { |adapter| adapter.result = "clean" } }

  let!(:org) { create(:organization, name: "Lagoon Tax Services", portal_host_label: "lagoon-tax") }
  let!(:company) { create(:company, organization: org, name: "Lagoon Employer Co") }
  let!(:admin) { create(:user, organization: org, company: company, role: :org_admin, clerk_id: "user_p256_admin") }
  let!(:taxpayer) do
    create(:user, organization: org, company: nil, role: :tax_client, name: "Synthetic Taxpayer",
      email: "synthetic.taxpayer.p256@example.test", clerk_id: "user_p256_taxpayer")
  end
  let!(:representative) do
    create(:user, organization: org, company: nil, role: :tax_client, name: "Synthetic Representative",
      email: "synthetic.rep.p256@example.test", clerk_id: "user_p256_rep")
  end
  let!(:client) { staff { TaxClient.create!(organization: org, first_name: "Avery", last_name: "Sample") } }
  let!(:other_client) { staff { TaxClient.create!(organization: org, first_name: "Other", last_name: "Sample") } }
  let!(:stages) { staff { TaxWorkflowStage.seed_defaults!(org).index_by(&:platform_default_key) } }
  let!(:published) do
    staff do
      TaxReturn.create!(organization: org, tax_client: client, tax_year: 2026, form_type: "1040",
        stage: stages.fetch("documents_pending"), portal_visible: true, notes: "Internal staff note")
    end
  end
  let!(:hidden) do
    staff { TaxReturn.create!(organization: org, tax_client: client, tax_year: 2025, form_type: "1040", portal_visible: false) }
  end
  let!(:closed) do
    staff do
      TaxReturn.create!(organization: org, tax_client: client, tax_year: 2024, form_type: "1040", portal_visible: true,
        documents_enabled: false, stage: stages.fetch("in_preparation"))
    end
  end
  let!(:other_return) do
    staff { TaxReturn.create!(organization: org, tax_client: other_client, tax_year: 2026, portal_visible: true) }
  end
  let!(:self_link) { active_link!(taxpayer, relationship: "self") }

  around do |example|
    previous = %w[TAX_PORTAL_BASE_DOMAIN REQUIRE_MFA CLERK_SECRET_KEY].to_h { |key| [ key, ENV[key] ] }
    ENV["TAX_PORTAL_BASE_DOMAIN"] = base_domain
    ENV["REQUIRE_MFA"] = "false"
    ENV["CLERK_SECRET_KEY"] = nil
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
    example.run
  ensure
    previous.each { |key, value| ENV[key] = value }
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
    TaxDocumentScanner.adapter = nil
    TaxDocumentScanner.allow_noop = true
    FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT)
  end

  before do
    verifier = ClerkTokenVerifier.new(
      env: { "CLERK_ISSUER" => issuer, "CLERK_AUTHORIZED_PARTIES" => "https://payroll.example.test",
             "TAX_PORTAL_BASE_DOMAIN" => base_domain },
      cache: ActiveSupport::Cache::MemoryStore.new, http_get: jwks_fetch
    )
    allow(ClerkTokenVerifier).to receive(:new).and_return(verifier)
    TaxDocumentScanner.adapter = scanner
    TenantScope.as_system(reason: "Turn on the client portal in the p2.56 spec") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current, turned_on_by: admin)
    end
    TaxPortalOriginRegistry.invalidate!
  end

  def staff(&)
    TenantScope.with_tax_staff(org.id, &)
  end

  def active_link!(user, relationship:, authorization_basis: nil, tax_client: client, consent: nil)
    staff do
      TaxClientAccountLink.create!(organization: org, tax_client: tax_client, user: user, relationship: relationship,
        authorization_basis: authorization_basis, tax_return_consent: consent, status: "active", accepted_at: Time.current)
    end
  end

  def quarantined_files
    Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", "**", "*")).select { |path| File.file?(path) }
  end

  def headers_for(user, fva: [ 0, 0 ], link: nil)
    claims = { sub: user.clerk_id, iss: issuer, azp: portal_origin, exp: 5.minutes.from_now.to_i, iat: Time.current.to_i,
               sid: "sess_p256", fva: fva, two_factor_enabled: true }
    token = JWT.encode(claims, signing_key, "RS256", kid: jwk.kid)
    { "Authorization" => "Bearer #{token}", "Origin" => portal_origin, "User-Agent" => "p2.56 spec",
      "REMOTE_ADDR" => "192.0.2.33" }.merge(link ? { "X-Tax-Portal-Link-Id" => link.id.to_s } : {})
  end

  def clean_document!(tax_return, visible:, status: "clean", source: "staff")
    key = ->(prefix) { TaxDocumentStorage.key_for(prefix, organization_id: org.id, tax_return_id: tax_return.id, filename: "w2.pdf") }
    document = staff do
      TaxReturnDocument.create!(organization: org, tax_return: tax_return, tax_client_id: tax_return.tax_client_id,
        category: "w2", filename: "w2.pdf", content_type: "application/pdf", byte_size: pdf_bytes.bytesize,
        checksum_sha256: Digest::SHA256.hexdigest(pdf_bytes), client_visible: visible, scan_status: "pending",
        upload_source: source, quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX))
    end
    TenantScope.as_tax_system(reason: "Settle a p2.56 spec document", actor: "spec") do
      attributes = { scan_status: status, scanned_at: Time.current }
      attributes.merge!(storage_key: key.call(TaxDocumentStorage::VAULT_PREFIX), quarantine_key: nil) if status == "clean"
      TaxReturnDocument.where(id: document.id).update_all(attributes) unless status == "pending"
    end
    staff { document.reload }
  end

  def upload_file(bytes = pdf_bytes, name: "Synthetic W-2.pdf", type: "application/pdf")
    file = Tempfile.new([ "portal-doc", File.extname(name) ], binmode: true)
    file.write(bytes)
    file.flush
    Rack::Test::UploadedFile.new(file.path, type, true, original_filename: name)
  end

  def audit_entries
    TenantScope.as_tax_system(reason: "Read p2.56 spec audit entries", actor: "spec") do
      TaxAuditLog.where.not(event_category: "system_scope").order(:id).to_a
    end
  end

  def expect_private_no_store
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
  end

  context "under the payroll_app runtime role with RLS enforced", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    before { allow(RlsContextGuard).to receive(:mode).and_return("raise") }

    def request!(tax_return = published, label: "1099-INT", **attributes)
      staff do
        TaxDocumentRequest.create!({ organization: org, tax_client_id: tax_return.tax_client_id, tax_return: tax_return, label: label,
          category: "1099_int", asked_at: Time.current, asked_by: admin }.merge(attributes))
      end
    end

    def portal_return(tax_return = published, user: taxpayer, link: nil)
      get "/api/v1/tax_portal/returns/#{tax_return.id}", headers: headers_for(user, link: link)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.fetch("return")
    end

    def send_file(request, round: 1, tax_return: published, user: taxpayer, link: nil, file: upload_file)
      post "/api/v1/tax_portal/returns/#{tax_return.id}/documents", headers: headers_for(user, link: link),
        params: { file: file, category: "1099_int", document_request_id: request.respond_to?(:id) ? request.id : request, ask_round: round }
      response.parsed_body
    end

    def reload(request)
      staff { TaxDocumentRequest.find(request.id) }
    end

    it "lists exactly what is needed, takes a file for one, and says when nothing else is needed" do
      first = request!(note: "From Sample Bank", needed_by: Date.new(2027, 1, 31))
      second = request!(label: "Photo ID", category: "id")
      request!(label: "Not any more", status: "cancelled", cancelled_at: Time.current)
      # Something sent before the ask doesn't count as an answer to it.
      clean_document!(published, visible: true, source: "portal")
      enforce_as_runtime_role!

      item = portal_return
      expect(item.fetch("document_requests").pluck("label", "status")).to eq([ [ "1099-INT", "needed" ], [ "Photo ID", "needed" ] ])
      expect(item.fetch("document_requests").first).to include("id" => first.id, "category" => "1099_int", "note" => "From Sample Bank",
        "needed_by" => "2027-01-31", "ask_round" => 1, "file_problem" => nil)
      expect(item).to include("documents_waiting_count" => 2, "action_items" => [ { "kind" => "document_requests", "count" => 2,
        "upload_allowed" => true, "message" => "2 things are waiting for you to send." } ])
      expect(item.fetch("current_stage")).to include("name" => "Documents Pending")
      expect(response.body).not_to include(admin.name, "asked_by")

      body = send_file(first)
      expect(response).to have_http_status(:created), response.body
      expect(body.fetch("document_request")).to include("outcome" => "received", "request" => a_hash_including("status" => "received"))
      document_id = body.dig("document", "id")
      expect(reload(first)).to have_attributes(status: "received", received_via: "portal", tax_return_document_id: document_id,
        received_by_id: nil)
      upload, received = audit_entries.last(2)
      expect(upload).to have_attributes(event_category: "upload", resource_id: document_id.to_s, actor_user_id: taxpayer.id)
      expect(received).to have_attributes(event_category: "mutation", resource_type: "TaxDocumentRequest", resource_id: first.id.to_s,
        actor_type: "tax_client", action: "api/v1/tax_portal/document_requests#received", tax_client_id: client.id)
      expect([ upload.metadata, received.metadata ].to_json).not_to match(/1099-INT|Sample Bank/)

      get "/api/v1/tax_portal/returns", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("returns").first).to include("documents_waiting_count" => 1,
        "action_items" => [ a_hash_including("message" => "1 thing is waiting for you to send.") ])

      send_file(second)
      done = portal_return
      expect(done).to include("documents_waiting_count" => 0, "action_items" => [ { "kind" => "all_documents_received",
        "message" => "You’ve sent everything we asked for. Nothing else is needed from you right now." } ])
      # The stage's own words (written for staff) never contradict that.
      expect(done.fetch("current_stage")).to include("name" => "Documents received", "description" => "We’re looking over what you sent.",
        "portal_action_kind" => "documents_needed")
      expect(done.fetch("progress").find { |step| step["state"] == "current" }).to include("name" => "Documents received")
      expect(done.to_json).not_to include("Documents Pending", "Waiting for the client")

      # A new ask shows as needed whatever came in before.
      request!(label: "Property tax bill", category: "other")
      expect(portal_return).to include("documents_waiting_count" => 1, "current_stage" => a_hash_including("name" => "Documents Pending"))
    end

    it "keeps the heading in step with the box when nothing was asked for by name" do
      enforce_as_runtime_role!
      expect(portal_return.fetch("current_stage")).to include("name" => "Documents Pending")
      post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file, category: "w2" }
      expect(response).to have_http_status(:created)
      expect(response.parsed_body).not_to have_key("document_request")
      item = portal_return
      expect(item.dig("action_items", 0, "kind")).to eq("documents_received")
      expect(item.fetch("current_stage")).to include("name" => "Documents received")
      expect(item.to_json).not_to include("Documents Pending")
    end

    it "doesn't say nothing else is needed when the return is waiting for a signature" do
      request!(status: "received", received_at: Time.current, received_via: "paper")
      staff do
        ready_to_sign = stages.fetch("ready_to_sign")
        ready_to_sign.update!(requires_review_before_entry: false)
        published.update!(stage: ready_to_sign)
      end
      enforce_as_runtime_role!
      item = portal_return
      expect(item.fetch("action_items").pluck("kind")).to eq(%w[ready_to_sign all_documents_received])
      expect(item.to_json).not_to include("Nothing else is needed")
      expect(item.fetch("current_stage")).to include("name" => "Ready to Sign")
      expect(item.dig("document_requests", 0)).to include("status" => "received", "on_paper" => true)
    end

    it "shows a file the virus check refused as needed again, and takes another" do
      request = request!
      enforce_as_runtime_role!
      %w[infected error].each do |verdict|
        scanner.result = verdict
        send_file(request)
        expect(reload(request).status).to eq("received")
        perform_enqueued_jobs
        expect(portal_return.fetch("document_requests").sole).to include("status" => "needed", "file_problem" => verdict, "ask_round" => 1)
        expect(portal_return.dig("action_items", 0, "kind")).to eq("document_requests")
      end
      refused = audit_entries.select { |entry| entry.action == "tax_document_requests#file_refused" }
      expect(refused.size).to eq(2)
      expect(refused).to all(have_attributes(actor_type: "system", resource_id: request.id.to_s, tax_client_id: client.id))

      scanner.result = "clean"
      send_file(request)
      perform_enqueued_jobs
      expect(portal_return.fetch("document_requests").sole).to include("status" => "received", "file_problem" => nil)
    end

    # Job arguments sit in a shared table, and audit_logs is Payroll's.
    it "queues the file check with ids only, and never the client's name" do
      request = request!
      enforce_as_runtime_role!
      send_file(request)
      queued = enqueued_jobs.select { |job| job["job_class"] == "ScanTaxReturnDocumentJob" }.sole
      expect(queued["audit_origin"]["started_by"]).to eq("type" => "tax_client", "id" => taxpayer.id.to_s)
      expect(queued.to_json).not_to match(/Synthetic (?:Taxpayer|Representative)|synthetic\.(?:taxpayer|rep)/)

      perform_enqueued_jobs
      scan = TenantScope.as_tax_system(reason: "Read the spec scan audit", actor: "spec") { TaxAuditLog.where(action: "tax_document_scan_result").sole }
      uploaded = audit_entries.find { |entry| entry.event_category == "upload" }
      expect(scan).to have_attributes(ip_address: uploaded.ip_address, request_id: nil)
      expect(scan.metadata["started_by"]).to include("type" => "tax_client", "id" => taxpayer.id.to_s, "request_id" => uploaded.request_id)
      expect(scan.metadata.to_json).not_to include("Synthetic")
      connection.execute("RESET ROLE")
      kept = TenantScope.as_system(reason: "Read spec Payroll audit entries") { AuditLog.all.map(&:attributes).to_json }
      expect(kept).not_to match(/Synthetic|tax_client/)
    end

    it "always settles a refused file, even when the same name has been asked for again meanwhile" do
      %w[infected error].each_with_index do |verdict, index|
        label = "1099-INT #{index}"
        first = request!(label: label)
        scanner.result = verdict
        enforce_as_runtime_role! if index.zero?
        document_id = send_file(first).dig("document", "id")
        second = request!(label: label.downcase)
        perform_enqueued_jobs

        expect(staff { TaxReturnDocument.find(document_id) }).to have_attributes(scan_status: verdict)
        # The open ask carries the need, and says what was wrong with the file.
        expect(reload(second)).to have_attributes(status: "needed", file_problem: verdict)
        expect(reload(first)).to have_attributes(status: "cancelled", file_problem: verdict, cancelled_by_id: nil, tax_return_document_id: nil)
        item = portal_return
        listed = item.fetch("document_requests").select { |entry| entry["label"].casecmp?(label) }
        expect(listed.pluck("id", "status")).to eq([ [ second.id, "needed" ] ])
        expect(item.fetch("action_items").pluck("kind")).to eq(%w[document_requests])
        expect(item.to_json).not_to include("all_documents_received")
      end
      entries = audit_entries.select { |entry| entry.action == "tax_document_requests#file_refused" }
      expect(entries.size).to eq(2)
      expect(entries.map { |entry| entry.metadata["still_needed_as"] }).to all(be_present)
      expect(entries.map { |entry| entry.metadata.to_json }.join).not_to include("1099")
    end

    it "asks for a signature that is still outstanding, whatever stage the return is in" do
      request!(status: "received", received_at: Time.current, received_via: "paper")
      staff { published.update!(stage: stages.fetch("in_review"), signature_status: "requested") }
      enforce_as_runtime_role!
      item = portal_return
      expect(item.to_json).not_to include("Nothing else is needed")
      expect(item.fetch("action_items")).to eq([
        { "kind" => "signature_needed", "message" => "We still need your signature. Contact your tax preparer to sign." },
        { "kind" => "all_documents_received", "message" => "You’ve sent everything we asked for." }
      ])

      staff { published.update!(signature_status: "signed") }
      expect(portal_return.fetch("action_items").sole).to include("kind" => "all_documents_received",
        "message" => "You’ve sent everything we asked for. Nothing else is needed from you right now.")
    end

    it "says more is needed when staff move the return back to documents needed after everything came in" do
      request!(status: "received", received_at: 1.hour.ago, received_via: "paper")
      staff { published.update!(stage: stages.fetch("in_review")) }
      enforce_as_runtime_role!
      expect(portal_return.dig("action_items", 0, "kind")).to eq("all_documents_received")

      staff { TaxReturn.find(published.id).update!(stage: stages.fetch("documents_pending")) }
      item = portal_return
      expect(item.to_json).not_to match(/Nothing else is needed|sent everything|Documents received/)
      expect(item.fetch("action_items")).to eq([ { "kind" => "documents_needed", "upload_allowed" => true,
        "message" => "We need something more from you. Contact your tax preparer if you’re not sure what." } ])
      expect(item.fetch("current_stage")).to include("name" => "Documents Pending")
      expect(item.fetch("document_requests").sole).to include("status" => "received")

      # What comes in after the move counts again, named or not.
      post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file, category: "w2" }
      expect(response).to have_http_status(:created)
      expect(portal_return.fetch("action_items").pluck("kind")).to eq(%w[documents_received])
      send_file(request!(label: "Page 2"))
      expect(portal_return.fetch("action_items").pluck("kind")).to eq(%w[all_documents_received])
    end

    it "asks for nothing once staff have taken everything off the list, without claiming the client sent it" do
      request = request!
      enforce_as_runtime_role!
      staff { TaxDocumentRequest.find(request.id).update!(status: "cancelled", cancelled_at: Time.current) }
      item = portal_return
      expect(item).to include("document_requests" => [], "documents_waiting_count" => 0,
        "action_items" => [ { "kind" => "nothing_needed", "message" => "Nothing is needed from you right now." } ])
      expect(item.fetch("current_stage")).to include("name" => "With your tax preparer",
        "description" => "If we need anything from you, it will be listed here.")
      expect(item.fetch("progress").find { |step| step["state"] == "current" }).to include("name" => "With your tax preparer")
      expect(item.to_json).not_to match(/sent everything|Documents received|Documents Pending|waiting for your documents/)

      staff { TaxReturn.find(published.id).update!(signature_status: "requested") }
      expect(portal_return.fetch("action_items").pluck("kind")).to eq(%w[signature_needed])

      # Moving it to "documents needed" again asks again.
      staff do
        TaxReturn.find(published.id).update!(stage: stages.fetch("in_review"), signature_status: "not_needed")
        TaxReturn.find(published.id).update!(stage: stages.fetch("documents_pending"))
      end
      expect(portal_return.fetch("action_items").pluck("kind")).to eq(%w[documents_needed])
      expect(portal_return.dig("current_stage", "name")).to eq("Documents Pending")
    end

    it "says the seeded documents stage to the client, and leaves a firm's own words alone" do
      enforce_as_runtime_role!
      expect(portal_return.dig("current_stage", "description")).to eq("We’re waiting for your documents.")
      stage = stages.fetch("documents_pending")
      expect(staff { stage.reload.description }).to eq("Waiting for the client's documents.")
      staff { stage.update!(description: "Drop off or send your papers any weekday.") }
      expect(portal_return.dig("current_stage", "description")).to eq("Drop off or send your papers any weekday.")
      staff { stage.update!(description: "Waiting for the client's documents.", portal_action_kind: "none") }
      expect(portal_return.dig("current_stage", "description")).to eq("Waiting for the client's documents.")
    end

    it "keeps the file and says what happened when the request changed while it was being sent" do
      cancelled = request!(label: "Cancelled", status: "cancelled", cancelled_at: Time.current)
      again = request!(label: "Again", ask_round: 2)
      taken = request!(label: "Taken", status: "received", received_at: Time.current, received_via: "paper")
      enforce_as_runtime_role!
      { cancelled => "not_needed", again => "asked_again", taken => "already_received" }.each do |request, outcome|
        before = reload(request).attributes
        body = send_file(request)
        expect(response).to have_http_status(:created), response.body
        expect(body.dig("document_request", "outcome")).to eq(outcome)
        expect(reload(request).attributes).to eq(before)
        expect(staff { TaxReturnDocument.exists?(body.dig("document", "id")) }).to be(true)
      end
      expect(staff { TaxReturnDocument.count }).to eq(3)
    end

    it "refuses a request that isn't the client's own on that return, before storing anything" do
      hidden_request = request!(hidden)
      other_client_request = request!(other_return)
      on_closed = request!(closed)
      other_org = create(:organization)
      foreign = TenantScope.with_tax_staff(other_org.id) do
        other = TaxClient.create!(organization: other_org, first_name: "Other", last_name: "Sample")
        tax_return = TaxReturn.create!(organization: other_org, tax_client: other, tax_year: 2026, portal_visible: true)
        TaxDocumentRequest.create!(organization: other_org, tax_client: other, tax_return: tax_return, label: "W-2", asked_at: Time.current)
      end
      mine = request!
      enforce_as_runtime_role!

      expect(portal_return.fetch("document_requests").pluck("id")).to eq([ mine.id ])
      [ hidden_request, other_client_request, on_closed, foreign, 999_999_999, "abc" ].each do |request|
        send_file(request)
        expect(response).to have_http_status(:not_found), request.inspect
        expect(response.parsed_body).to eq("error" => "Not found", "code" => "document_request_not_found")
      end
      send_file(mine, round: "")
      expect(response).to have_http_status(:not_found)
      send_file(hidden_request, tax_return: hidden)
      expect(response).to have_http_status(:not_found)
      send_file(on_closed, tax_return: closed)
      expect(response).to have_http_status(:forbidden)
      expect(quarantined_files).to be_empty
      expect(staff { TaxReturnDocument.count }).to eq(0)
      expect(staff { TaxDocumentRequest.where(status: "received").count }).to eq(0)
    end

    it "lets a view-only link see what is needed but never send it" do
      active_link!(representative, relationship: "authorized_representative", authorization_basis: "form_8821")
      request = request!
      enforce_as_runtime_role!
      item = portal_return(user: representative)
      expect(item.fetch("document_requests").sole).to include("label" => "1099-INT", "status" => "needed")
      expect(item.fetch("action_items").sole).to include("upload_allowed" => false, "message" => "1 thing is still needed from the taxpayer.")
      send_file(request, user: representative)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "portal_view_only_link")
      expect(reload(request).status).to eq("needed")
      expect(quarantined_files).to be_empty
    end

    it "shows an archived client nothing" do
      request = request!
      staff { client.update!(archived_at: Time.current, archived_by: admin) }
      enforce_as_runtime_role!
      get "/api/v1/tax_portal/returns/#{published.id}", headers: headers_for(taxpayer)
      expect(response.status == 404 || response.parsed_body.dig("return", "document_requests") == []).to be(true)
      send_file(request)
      expect(response).to have_http_status(:not_found)
      expect(reload(request).status).to eq("needed")
    end

    it "reads a letter's subject and Social Security agency under the portal's row security" do
      staff do
        TaxReturn.find(published.id).update!(return_type: "notice", jurisdiction: "federal",
          letter_subject: "Benefit statement question", letter_agency: "ssa", letter_printed_on: Date.new(2026, 12, 1))
      end
      enforce_as_runtime_role!
      expect(portal_return).to include("form_type" => "Benefit statement question", "agency_name" => "Social Security",
        "letter_printed_on" => "2026-12-01")
      get "/api/v1/tax_portal/returns", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("returns")).to include(
        include("id" => published.id, "form_type" => "Benefit statement question", "agency_name" => "Social Security")
      )
      expect(response.parsed_body.fetch("returns").pluck("id")).not_to include(other_return.id)
    end

    # What the client owes counts as something left to do, wherever the page would say they're done (p2.57).
    describe "with a bill the client can see" do
      def bill!(shared: true, **attributes)
        staff { TaxReturn.find(published.id).update!({ base_fee_cents: 15_000, bill_shared: shared }.merge(attributes)) }
      end

      def paid!
        staff { TaxReturn.find(published.id).update!(amount_paid_cents: 15_000) }
      end

      it "says what is still owed instead of that nothing else is needed" do
        request!(status: "received", received_at: Time.current, received_via: "paper")
        bill!
        enforce_as_runtime_role!
        item = portal_return
        expect(item.fetch("bill")).to include("balance_cents" => 15_000)
        expect(item.fetch("action_items")).to eq([
          { "kind" => "bill_due", "message" => "You still owe your tax preparer $150.00 for this return." },
          { "kind" => "all_documents_received", "message" => "You’ve sent everything we asked for." }
        ])
        get "/api/v1/tax_portal/returns", headers: headers_for(taxpayer)
        expect(response.parsed_body.fetch("returns").find { |entry| entry["id"] == published.id }).to include("action_items" => item.fetch("action_items"))
        expect(response.body).not_to include("Nothing else is needed")

        paid!
        expect(portal_return.fetch("action_items").sole).to include("message" => "You’ve sent everything we asked for. Nothing else is needed from you right now.")
      end

      it "never says nothing is needed once the list is empty, until it is paid" do
        request = request!
        staff { TaxDocumentRequest.find(request.id).update!(status: "cancelled", cancelled_at: Time.current) }
        bill!
        enforce_as_runtime_role!
        expect(portal_return.fetch("action_items").pluck("kind")).to eq(%w[bill_due])
        paid!
        expect(portal_return.fetch("action_items").pluck("kind")).to eq(%w[nothing_needed])
      end

      it "puts a waiting document first, then the signature, then the bill" do
        request!
        bill!(signature_status: "requested")
        enforce_as_runtime_role!
        expect(portal_return.fetch("action_items").pluck("kind")).to eq(%w[document_requests signature_needed bill_due])
      end

      it "gives away nothing about a bill the person can't see" do
        active_link!(representative, relationship: "authorized_representative", authorization_basis: "form_8821")
        request!(status: "received", received_at: Time.current, received_via: "paper")
        bill!
        enforce_as_runtime_role!
        item = portal_return(user: representative)
        expect(item).to include("bill" => nil)
        expect(item.to_json).not_to match(/owe|bill_due|\$150\.00/)

        bill!(shared: false)
        expect(portal_return.to_json).not_to match(/owe|bill_due|\$150\.00/)
      end
    end

    # One rule for what a person the client shared with can reach: TaxPortal::VisibleReturns (p2.57).
    describe "for a person the client shared with" do
      let!(:last_year) do
        staff do
          TaxReturn.create!(organization: org, tax_client: client, tax_year: 2025, form_type: "1040X", portal_visible: true,
            stage: stages.fetch("documents_pending"))
        end
      end
      let!(:asked_now) { request!(label: "Rental income letter") }
      let!(:asked_last_year) { request!(last_year, label: "Property tax bill") }

      def shared!(**scope)
        consent = tax_consent!(client, clean_tax_document!(published), purpose: "portal_third_party_access", recipient_name: "Synthetic Representative", **scope)
        active_link!(representative, relationship: "authorized_representative", authorization_basis: "sec_7216_disclosure_consent", consent: consent)
        consent
      end

      def listed(user)
        get "/api/v1/tax_portal/returns", headers: headers_for(user)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.fetch("returns").to_h do |entry|
          [ entry.fetch("id"), [ entry.fetch("documents_waiting_count"), entry.fetch("document_requests").pluck("label") ] ]
        end
      end

      { "one year" => -> { { tax_year: 2026 } }, "one return" => -> { { tax_return: published } } }.each do |label, scope|
        it "lists and counts requests only on what a consent for #{label} covers, and answers none" do
          shared!(**instance_exec(&scope))
          enforce_as_runtime_role!

          expect(listed(representative)).to eq(published.id => [ 1, [ "Rental income letter" ] ])
          expect(response.body).not_to include("Property tax bill")
          expect(listed(taxpayer)).to include(published.id => [ 1, [ "Rental income letter" ] ], last_year.id => [ 1, [ "Property tax bill" ] ])

          get "/api/v1/tax_portal/returns/#{last_year.id}", headers: headers_for(representative)
          expect(response).to have_http_status(:not_found)
          send_file(asked_now, user: representative)
          expect(response).to have_http_status(:forbidden)
          send_file(asked_last_year, tax_return: last_year, user: representative)
          expect(response.status).to be_in([ 403, 404 ])
          # The covered return never opens a way to the other one's request.
          send_file(asked_last_year, user: representative)
          expect(response.status).to be_in([ 403, 404 ])
          expect([ asked_now, asked_last_year ].map { |request| reload(request).status }).to all(eq("needed"))
          expect(staff { TaxReturnDocument.where(upload_source: "portal").count }).to eq(0)
        end
      end

      it "shows every request when the consent covers every return, and none once it is over" do
        consent = shared!
        enforce_as_runtime_role!
        expect(listed(representative)).to include(published.id => [ 1, [ "Rental income letter" ] ], last_year.id => [ 1, [ "Property tax bill" ] ])

        staff { TaxReturnConsent.find(consent.id).revoke!(actor: admin, reason: "Asked to stop") }
        get "/api/v1/tax_portal/returns", headers: headers_for(representative)
        expect(response.body).not_to match(/Rental income letter|Property tax bill/)
      end
    end
  end
end
