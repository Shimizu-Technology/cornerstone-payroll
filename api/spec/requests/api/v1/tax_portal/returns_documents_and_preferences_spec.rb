# frozen_string_literal: true

require "rails_helper"

# p3.03 (#984): Tax Client Portal core APIs behind TaxPortal::BaseController:
# published returns with their headline and steps, clean-only document
# downloads, 50 MB portal uploads into quarantine scanning, and the acting
# contact's own notification preference. The main flows run under the real
# non-owner payroll_app role, so the tax_portal_* policies are proven too.
RSpec.describe "Tax Client Portal returns, documents and preferences", type: :request do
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
  let!(:admin) { create(:user, organization: org, company: company, role: :org_admin, clerk_id: "user_p303_admin") }
  let!(:taxpayer) do
    create(:user, organization: org, company: nil, role: :tax_client, name: "Synthetic Taxpayer",
      email: "synthetic.taxpayer.p303@example.test", clerk_id: "user_p303_taxpayer")
  end
  let!(:representative) do
    create(:user, organization: org, company: nil, role: :tax_client, name: "Synthetic Representative",
      email: "synthetic.rep.p303@example.test", clerk_id: "user_p303_rep")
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
    TenantScope.as_system(reason: "Turn on the client portal in the p3.03 spec") do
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
               sid: "sess_p303", fva: fva, two_factor_enabled: true }
    token = JWT.encode(claims, signing_key, "RS256", kid: jwk.kid)
    { "Authorization" => "Bearer #{token}", "Origin" => portal_origin, "User-Agent" => "p3.03 spec",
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
    TenantScope.as_tax_system(reason: "Settle a p3.03 spec document", actor: "spec") do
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
    TenantScope.as_tax_system(reason: "Read p3.03 spec audit entries", actor: "spec") do
      TaxAuditLog.where.not(event_category: "system_scope").order(:id).to_a
    end
  end

  def expect_private_no_store
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
  end

  context "under the payroll_app runtime role with RLS enforced", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    before do
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
    end

    it "lists only published returns with where each one stands, and only clean files" do
      available = clean_document!(published, visible: true)
      staff { TaxReturnWorkflowEvent.record!(published, admin, "sent_back", "Sent back: Internal review note") }
      clean_document!(published, visible: false)
      clean_document!(published, visible: true, status: "pending")
      clean_document!(other_return, visible: true)
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/returns", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect_private_no_store
      returns = response.parsed_body.fetch("returns")
      expect(returns.pluck("id")).to eq([ published.id, closed.id ])
      summary = returns.first
      expect(summary).to include("title" => "2026 tax return", "headline" => "We need papers from you", "action_needed" => true,
        "documents_enabled" => true, "papers_needed" => "any")
      expect(summary.fetch("steps").pluck("key", "state")).to eq([ %w[papers current], %w[preparing upcoming], %w[signing upcoming], %w[done upcoming] ])
      expect(returns.second).to include("headline" => "We’re preparing your return", "action_needed" => false)
      expect(response.body).not_to include("Internal staff note", "Internal review note", "notes", "base_fee_cents",
        "assigned_to", "review_approval_event_id", "requires_review_before_entry", "self_approval_policy")

      get "/api/v1/tax_portal/returns/#{published.id}", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("return", "id")).to eq(published.id)
      expect(response.parsed_body.fetch("return")).to include("other_returns_count" => 1)
      expect(response.body).not_to include("Internal review note", "requires_review_before_entry")

      # A hidden return, another client's return and a missing ID are the same 404.
      bodies = [ hidden.id, other_return.id, 999_999_999, "abc" ].map do |id|
        get "/api/v1/tax_portal/returns/#{id}", headers: headers_for(taxpayer)
        expect(response).to have_http_status(:not_found)
        expect_private_no_store
        response.body
      end
      expect(bodies.uniq).to eq([ { error: "Not found" }.to_json ])

      get "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("documents").pluck("id")).to eq([ available.id ])
      expect(response.body).not_to include("tax_vault", "tax_quarantine", "checksum")
      expect(audit_entries.map { |entry| [ entry.action, entry.outcome, entry.http_status ] }).to include(
        [ "api/v1/tax_portal/returns#index", "success", 200 ], [ "api/v1/tax_portal/returns#show", "denied", 404 ],
        [ "api/v1/tax_portal/documents#index", "success", 200 ]
      )
      expect(audit_entries).to all(have_attributes(actor_type: "tax_client"))
    end

    # The whole of what a tax client is sent about a return. Add a field here
    # only after asking whether its client may know it.
    it "sends exactly these fields, and nothing only staff know" do
      preparer = create(:user, organization: org, company: nil, role: :tax_only, name: "Private Preparer", clerk_id: "user_p286_preparer")
      tax_grant!(preparer, org)
      staff do
        published.update!(assigned_to: preparer, due_on: Date.new(2029, 3, 9), base_fee_cents: 77_700, payment_notes: "Internal fee note",
          stage: stages.fetch("documents_pending").tap { |stage| stage.update!(name: "Internal stage name", description: "Ask them on Friday.") })
        TaxReturnWorkflowEvent.record!(published, admin, "sent_back", "Sent back: Internal review note")
        TaxDocumentRequest.create!(organization: org, tax_client: client, tax_return: published, label: "W-2", category: "w2",
          note: "From your employer", needed_by: Date.new(2027, 3, 10), asked_at: Time.current, asked_by: admin)
      end
      shared = clean_document!(published, visible: true)
      staff_only = clean_document!(published, visible: false)
      staff do
        shared.update!(description: "Internal file note")
        staff_only.update!(description: "Internal worksheet")
      end
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/returns/#{published.id}", headers: headers_for(taxpayer)
      shown = response.parsed_body.fetch("return")
      list_keys = %w[id title letter headline line office_words action_needed finished steps documents_enabled papers_needed
        document_requests bill fee_for]
      expect(shown.keys).to match_array(list_keys + %w[letter_about other_returns_count])
      expect(shown.fetch("steps").flat_map(&:keys).uniq).to match_array(%w[key state])
      expect(shown.fetch("document_requests").sole.keys).to match_array(%w[id label category note needed_by status ask_round ask_again_reason
        file_problem received_at on_paper document_id])
      expect(shown).to include("bill" => nil, "fee_for" => nil, "letter_about" => nil, "office_words" => "Ask them on Friday.")
      private_facts = [ preparer.name, admin.name, "Internal", "2029", "777" ]
      expect(response.body).not_to include(*private_facts)

      get "/api/v1/tax_portal/returns", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("returns").map(&:keys)).to all(match_array(list_keys))
      expect(response.body).not_to include(*private_facts)

      get "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("documents").sole.keys).to match_array(%w[id tax_return_id category filename content_type byte_size
        scan_status downloadable upload_source uploaded_by_you created_at])
      expect(response.body).not_to include(*private_facts)

      staff { published.reload.update!(bill_shared: true) }
      get "/api/v1/tax_portal/returns/#{published.id}", headers: headers_for(taxpayer)
      expect(response.parsed_body.dig("return", "bill").keys).to match_array(%w[status fee_cents paid_cents credit_cents overpaid_cents
        balance_cents due_on how_to_pay])
      expect(response.body).not_to include(preparer.name, admin.name, "Internal", "2029")
    end

    it "opens only for the people it belongs to" do
      other_org = create(:organization, name: "Reef Tax Services")
      outsider = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_p286_outsider")
      payroll_only = create(:user, organization: org, company: company, role: :employee, clerk_id: "user_p286_payroll")
      revoked = create(:user, organization: org, company: nil, role: :tax_only, clerk_id: "user_p286_revoked")
      tax_grant!(outsider, other_org)
      tax_grant!(revoked, org).tap do |grant|
        TenantScope.as_system(reason: "Revoke a spec Tax grant") { grant.update!(status: "revoked", revoked_at: Time.current, revoked_by: admin) }
      end
      neighbor = create(:user, organization: org, company: nil, role: :tax_client, email: "synthetic.neighbor.p286@example.test", clerk_id: "user_p286_neighbor")
      active_link!(neighbor, relationship: "self", tax_client: other_client)
      enforce_as_runtime_role!

      paths = [ "/api/v1/tax_portal/returns/#{published.id}", "/api/v1/tax_portal/returns/#{published.id}/documents" ]
      paths.each do |path|
        get path, headers: headers_for(taxpayer)
        expect(response).to have_http_status(:ok), path
        [ outsider, payroll_only, revoked, neighbor ].each do |user|
          get path, headers: headers_for(user)
          expect(response).to have_http_status(:not_found), "#{user.clerk_id} #{path}: #{response.body}"
          expect(response.body).not_to include("2026 tax return", "We need")
        end
        get path, headers: { "Origin" => portal_origin }
        expect(response).to have_http_status(:unauthorized)
      end
      [ outsider, payroll_only, revoked ].each do |user|
        get "/api/v1/tax_portal/returns", headers: headers_for(user)
        expect(response).to have_http_status(:not_found)
      end
      get "/api/v1/tax_portal/returns", headers: headers_for(neighbor)
      expect(response.parsed_body.fetch("returns").pluck("id")).to eq([ other_return.id ])
    end

    it "returns an empty list when nothing is published for the active profile" do
      staff { TaxReturn.where(tax_client_id: client.id).update_all(portal_visible: false) }
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/returns", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to eq("returns" => [])
    end

    it "acknowledges a portal upload without claiming that all documents are in" do
      clean_document!(published, visible: true, status: "pending", source: "portal")
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/returns/#{published.id}", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("return")).to include("headline" => "We got what you sent", "action_needed" => false,
        "line" => "We’re looking it over. If we need anything else, it will show here. Nothing for you to do right now.")
    end

    it "keeps asking for documents if the only portal uploads were blocked" do
      clean_document!(published, visible: true, status: "infected", source: "portal")
      clean_document!(published, visible: true, status: "error", source: "portal")
      clean_document!(published, visible: true)
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/returns/#{published.id}", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("return")).to include("headline" => "We need papers from you", "papers_needed" => "any")
    end

    it "uploads into quarantine, scans, and serves a signed link only once the file is clean" do
      enforce_as_runtime_role!

      expect do
        post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer),
          params: { file: upload_file, category: "w2", description: "Synthetic employer W-2" }
      end.to have_enqueued_job(ScanTaxReturnDocumentJob)
      expect(response).to have_http_status(:created), response.body
      expect_private_no_store
      body = response.parsed_body.fetch("document")
      expect(body).to include("category" => "w2", "scan_status" => "pending", "downloadable" => false,
        "upload_source" => "portal", "uploaded_by_you" => true, "filename" => "Synthetic W-2.pdf")
      expect(body.to_json).not_to include("tax_quarantine", "tax_vault")
      stored = staff { TaxReturnDocument.find(body.fetch("id")) }
      expect(stored).to have_attributes(client_visible: true, upload_source: "portal", scan_status: "pending",
        uploaded_by_id: taxpayer.id, tax_client_id: client.id, storage_key: nil)
      upload_entry = audit_entries.find { |entry| entry.event_category == "upload" }
      expect(upload_entry).to have_attributes(outcome: "success", resource_id: stored.id.to_s, actor_type: "tax_client",
        actor_user_id: taxpayer.id, tax_client_id: client.id)
      expect(upload_entry.metadata.to_json).not_to include("Synthetic W-2")

      # Still pending: listed with its scan state, but never downloadable.
      get "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer)
      expect(response.parsed_body.fetch("documents").pluck("id", "scan_status")).to eq([ [ stored.id, "pending" ] ])
      get "/api/v1/tax_portal/returns/#{published.id}/documents/#{stored.id}/download", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "tax_document_not_clean", "scan_status" => "pending")
      expect(response.parsed_body).not_to have_key("url")
      expect(audit_entries.last).to have_attributes(event_category: "download", outcome: "denied", http_status: 409)

      perform_enqueued_jobs
      get "/api/v1/tax_portal/returns/#{published.id}/documents/#{stored.id}/download", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect_private_no_store
      expect(response.parsed_body).to include("disposition" => "attachment", "expires_in" => TaxDocumentStorage::URL_TTL.to_i)
      expect(response.parsed_body.fetch("url")).to be_present
      expect(audit_entries.last).to have_attributes(event_category: "download", outcome: "success",
        resource_id: stored.id.to_s, http_status: 200)
    end

    it "refuses downloads of any non-clean status and of documents the client can't see, auditing every attempt" do
      blocked = %w[pending not_scanned infected error].map { |status| clean_document!(published, visible: true, status: status) }
      draft = clean_document!(published, visible: false)
      on_hidden = clean_document!(hidden, visible: true)
      on_other = clean_document!(other_return, visible: true)
      enforce_as_runtime_role!

      # Staff files that haven't scanned clean are invisible to the portal: 404.
      blocked.each do |document|
        get "/api/v1/tax_portal/returns/#{published.id}/documents/#{document.id}/download", headers: headers_for(taxpayer)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).not_to have_key("url")
      end
      [ [ published, draft ], [ hidden, on_hidden ], [ other_return, on_other ], [ published, on_other ] ].each do |tax_return, document|
        get "/api/v1/tax_portal/returns/#{tax_return.id}/documents/#{document.id}/download", headers: headers_for(taxpayer)
        expect(response).to have_http_status(:not_found)
        expect(response.body).to eq({ error: "Not found" }.to_json)
      end
      downloads = audit_entries.select { |entry| entry.event_category == "download" }
      expect(downloads.size).to eq(8)
      expect(downloads).to all(have_attributes(outcome: "denied", http_status: 404))

      # A portal upload the scanner flagged stays listed but is never served.
      portal_upload = clean_document!(published, visible: true, status: "infected", source: "portal")
      get "/api/v1/tax_portal/returns/#{published.id}/documents/#{portal_upload.id}/download", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "tax_document_not_clean", "scan_status" => "infected")
    end

    it "refuses uploads to unpublished or closed returns and from view-only links" do
      enforce_as_runtime_role!

      post "/api/v1/tax_portal/returns/#{hidden.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file }
      expect(response).to have_http_status(:not_found)
      expect(response.body).to eq({ error: "Not found" }.to_json)

      post "/api/v1/tax_portal/returns/#{closed.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "documents_upload_disabled")

      post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer),
        params: { file: upload_file("MZ\x90\x00binary".b, name: "setup.exe", type: "application/octet-stream") }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_document_file_invalid")

      post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer),
        params: { file: upload_file, category: "final_return" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_document_invalid")

      uploads = audit_entries.select { |entry| entry.event_category == "upload" }
      expect(uploads.map { |entry| [ entry.outcome, entry.http_status ] }).to eq(
        [ [ "denied", 404 ], [ "denied", 403 ], [ "denied", 422 ], [ "denied", 422 ] ]
      )
      expect(staff { TaxReturnDocument.where(upload_source: "portal").count }).to eq(0)
    end
  end

  it "refuses uploads and preference changes for view-only links but still lets them read" do
    view_only = active_link!(representative, relationship: "authorized_representative", authorization_basis: "form_8821")

    get "/api/v1/tax_portal/returns", headers: headers_for(representative)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("returns").first).to include("headline" => "We’re waiting for papers")

    post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(representative), params: { file: upload_file }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "portal_view_only_link")

    patch "/api/v1/tax_portal/preferences", headers: headers_for(representative), params: { notification_preference: "none" },
      as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "portal_view_only_link")
    expect(staff { view_only.reload.notification_preference }).to eq("email")

    get "/api/v1/tax_portal/preferences", headers: headers_for(representative)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("preferences")).to include("notification_preference" => "email", "editable" => false)

    denied = audit_entries.select { |entry| entry.outcome == "denied" }
    expect(denied.map { |entry| [ entry.event_category, entry.http_status, entry.actor_user_id ] }).to eq(
      [ [ "upload", 403, representative.id ], [ "mutation", 403, representative.id ] ]
    )
  end

  it "keeps §7216 disclosure-consent links view and download only" do
    consent = tax_consent!(client, clean_tax_document!(published), purpose: "portal_third_party_access",
      recipient_name: "Synthetic Recipient Firm", created_by: admin)
    recipient = create(:user, organization: org, company: nil, role: :tax_client, name: "Synthetic Recipient",
      email: "synthetic.recipient.p303@example.test", clerk_id: "user_p303_recipient")
    active_link!(recipient, relationship: "authorized_representative", authorization_basis: "sec_7216_disclosure_consent",
      consent: consent)

    get "/api/v1/tax_portal/returns", headers: headers_for(recipient)
    expect(response).to have_http_status(:ok), response.body

    post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(recipient), params: { file: upload_file }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "portal_view_only_link")

    patch "/api/v1/tax_portal/preferences", headers: headers_for(recipient), params: { notification_preference: "none" }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "portal_view_only_link")
    expect(quarantined_files).to be_empty
  end

  describe "whether the firm's emails are on hold" do
    around do |example|
      previous = ENV[TaxPortal::EmailHold::ENV_KEY]
      example.run
    ensure
      ENV[TaxPortal::EmailHold::ENV_KEY] = previous
    end

    before do
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    end

    def release(*organizations)
      ENV[TaxPortal::EmailHold::ENV_KEY] = organizations.map(&:id).join(",").presence
    end

    def read_preferences(user)
      get "/api/v1/tax_portal/preferences", headers: headers_for(user)
    end

    def preferences = response.parsed_body.fetch("preferences")

    it "follows the setting that holds them, for this firm only" do
      other_firm = create(:organization, name: "Reef Tax Services", portal_host_label: "reef-tax")

      release
      read_preferences(taxpayer)
      expect(preferences).to include("emails_on_hold" => true)

      release(other_firm)
      read_preferences(taxpayer)
      expect(preferences).to include("emails_on_hold" => true)

      release(org)
      read_preferences(taxpayer)
      expect(preferences).to include("emails_on_hold" => false)

      patch "/api/v1/tax_portal/preferences", headers: headers_for(taxpayer), params: { notification_preference: "none" }, as: :json
      expect(preferences).to include("notification_preference" => "none", "emails_on_hold" => false)
    end

    it "is on hold for a released firm too while the site's email switch is off or no mail is set up" do
      release(org)
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(false)
      read_preferences(taxpayer)
      expect(preferences).to include("emails_on_hold" => true)

      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:configured?).and_return(false)
      read_preferences(taxpayer)
      expect(preferences).to include("emails_on_hold" => true)
      expect(response.body).not_to include("email_not_set_up")
    end

    it "tells someone who sees one of two returns only about emails" do
      view_only = active_link!(representative, relationship: "authorized_representative", authorization_basis: "form_8821")

      read_preferences(representative)
      expect(response).to have_http_status(:ok), response.body
      expect(preferences.keys).to contain_exactly("link_id", "notification_preference", "options", "editable", "emails_on_hold")
      expect(preferences).to include("link_id" => view_only.id, "emails_on_hold" => true)
      expect(response.body).not_to include("Internal staff note", "env_unset", "TAX_PORTAL")
    end

    it "says nothing to a spouse whose sharing ended, another firm's client, staff, or somebody signed out" do
      spouse = active_link!(representative, relationship: "spouse", authorization_basis: "joint_return_spouse")
      read_preferences(representative)
      expect(response).to have_http_status(:ok), response.body
      staff { spouse.update!(status: "revoked", revoked_at: Time.current, revoked_by: admin) }

      other_firm = create(:organization, name: "Reef Tax Services", portal_host_label: "reef-tax")
      outsider = create(:user, organization: other_firm, company: nil, role: :tax_client, name: "Synthetic Outsider",
        email: "synthetic.outsider.p303@example.test", clerk_id: "user_p303_outsider")

      { "ended spouse" => representative, "another firm's client" => outsider, "staff without a link" => admin }.each do |who, user|
        read_preferences(user)
        expect(response.status).to be_in([ 401, 403, 404 ]), who
        expect(response.body).not_to include("emails_on_hold"), who
      end

      get "/api/v1/tax_portal/preferences", headers: { "Origin" => portal_origin }
      expect(response).to have_http_status(:unauthorized)
      expect(response.body).not_to include("emails_on_hold")
    end
  end

  it "removes the quarantined file when the row or its audit entry can't be saved" do
    written = []
    allow_any_instance_of(TaxDocumentStorage).to receive(:put_quarantine).and_wrap_original do |original, key, *args, **options|
      written << key
      original.call(key, *args, **options)
    end
    refuse_save = true
    allow_any_instance_of(TaxReturnDocument).to receive(:save!).and_wrap_original do |original, *args|
      next original.call(*args) unless refuse_save

      original.receiver.errors.add(:base, "refused by spec")
      raise ActiveRecord::RecordInvalid, original.receiver
    end

    post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file }
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(response.parsed_body).to include("code" => "tax_document_invalid")
    expect(audit_entries.last).to have_attributes(event_category: "upload", outcome: "denied", http_status: 422)

    refuse_save = false
    allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **attributes|
      if attributes[:event_category] == "upload" && attributes[:outcome] == "success"
        raise ActiveRecord::StatementInvalid, "audit write refused by spec"
      end

      original.call(**attributes)
    end
    post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "tax_audit_unavailable")

    expect(written.size).to eq(2)
    expect(quarantined_files).to be_empty
    expect(staff { TaxReturnDocument.where(upload_source: "portal").count }).to eq(0)
  end

  it "fails closed with 503 when no real scanner is configured" do
    TaxDocumentScanner.adapter = nil
    TaxDocumentScanner.allow_noop = false

    post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "tax_document_uploads_unavailable")
    expect(audit_entries.last).to have_attributes(event_category: "upload", outcome: "error", http_status: 503)
    expect(staff { TaxReturnDocument.count }).to eq(0)
  end

  it "refuses writes during maintenance and every request without a verified second factor" do
    allow(WriteMaintenance).to receive(:enabled?).and_return(true)
    post "/api/v1/tax_portal/returns/#{published.id}/documents", headers: headers_for(taxpayer), params: { file: upload_file }
    expect(response).to have_http_status(:service_unavailable)
    patch "/api/v1/tax_portal/preferences", headers: headers_for(taxpayer), params: { notification_preference: "none" }, as: :json
    expect(response).to have_http_status(:service_unavailable)
    allow(WriteMaintenance).to receive(:enabled?).and_return(false)

    get "/api/v1/tax_portal/returns", headers: headers_for(taxpayer, fva: [ 0, -1 ])
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "mfa_required")
    expect_private_no_store
  end

  context "notification preferences under the payroll_app runtime role", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    before { allow(RlsContextGuard).to receive(:mode).and_return("raise") }

    it "updates only the acting contact's own link, never the client record or another contact's link" do
      spouse_link = active_link!(representative, relationship: "spouse", authorization_basis: "joint_return_spouse")
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/preferences", headers: headers_for(taxpayer)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("preferences")).to eq("link_id" => self_link.id, "notification_preference" => "email",
        "options" => %w[email action_needed none], "editable" => true, "emails_on_hold" => true)

      patch "/api/v1/tax_portal/preferences", headers: headers_for(taxpayer), params: { notification_preference: "action_needed" },
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(staff { self_link.reload.notification_preference }).to eq("action_needed")

      patch "/api/v1/tax_portal/preferences", headers: headers_for(taxpayer), params: { notification_preference: "none" },
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect_private_no_store
      expect(response.parsed_body.dig("preferences", "notification_preference")).to eq("none")

      expect(staff { self_link.reload.notification_preference }).to eq("none")
      expect(staff { spouse_link.reload.notification_preference }).to eq("email")
      expect(staff { client.reload.notification_preference }).to eq("email")
      mutation = audit_entries.find { |entry| entry.event_category == "mutation" }
      expect(mutation).to have_attributes(outcome: "success", resource_type: "TaxClientAccountLink",
        resource_id: self_link.id.to_s, actor_user_id: taxpayer.id)

      get "/api/v1/tax_portal/context", headers: headers_for(taxpayer)
      expect(response.parsed_body.dig("active_link", "notification_preference")).to eq("none")

      patch "/api/v1/tax_portal/preferences", headers: headers_for(taxpayer), params: { notification_preference: "sms" },
        as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "invalid_notification_preference")
      expect(audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)

      patch "/api/v1/tax_portal/preferences", headers: headers_for(representative),
        params: { preferences: { notification_preference: "none" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(staff { spouse_link.reload.notification_preference }).to eq("none")
    end
  end
end
