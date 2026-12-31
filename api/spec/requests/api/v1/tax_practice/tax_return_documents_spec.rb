# frozen_string_literal: true

require "rails_helper"

# p2.06 (#973): the private Tax Documents Vault behind
# TaxPractice::BaseController: 50 MB uploads into quarantine, fail-closed
# scanning, clean-only short-lived signed links, client_visible drafts and
# tombstone deletes, every request in tax_audit_logs.
RSpec.describe "Api::V1::TaxPractice::TaxReturnDocuments", type: :request do
  include ActiveJob::TestHelper

  # A real scanner's shape: starts files pending, reads the quarantined bytes.
  let(:scanner_class) do
    Class.new do
      attr_accessor :result, :scanned_bytes

      def initial_status = "pending"

      def scan(document:, storage:)
        self.scanned_bytes = storage.download(document.scan_storage_keys.first)
        result
      end
    end
  end
  let(:scanner) { scanner_class.new.tap { |adapter| adapter.result = "clean" } }
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:preparer) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_doc_preparer", name: "Pat Preparer")
  end
  let(:other_staff) { create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_doc_other") }
  let!(:client) { as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Avery", last_name: "Sample") } }
  let!(:tax_return) { as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) } }
  let(:documents_path) { "/api/v1/tax_practice/returns/#{tax_return.id}/documents" }
  let(:pdf_bytes) { "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n".b }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
    TaxDocumentScanner.adapter = nil
    TaxDocumentScanner.allow_noop = true
    FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT)
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    TaxDocumentScanner.adapter = scanner
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def upload_file(bytes = pdf_bytes, name: "W-2 Avery.pdf", type: "application/pdf")
    file = Tempfile.new([ "tax-doc", File.extname(name) ], binmode: true)
    file.write(bytes)
    file.flush
    Rack::Test::UploadedFile.new(file.path, type, true, original_filename: name)
  end

  def upload!(file = upload_file, **params)
    post documents_path, headers: tax_sign_in(preparer), params: { file: file, category: "w2" }.merge(params)
  end

  def stored(id)
    as_tax_staff(organization) { TaxReturnDocument.find(id) }
  end

  def local_path(key, target)
    TaxDocumentStorage::LOCAL_ROOT.join(target, key)
  end

  def download_url(id, disposition: nil)
    post "#{documents_path}/#{id}/download_url", headers: tax_sign_in(preparer), as: :json,
      params: { disposition: disposition }.compact
  end

  it "uploads into quarantine as a hidden, pending draft, then a clean scan moves it to the vault" do
    expect { upload! }.to have_enqueued_job(ScanTaxReturnDocumentJob)
    expect(response).to have_http_status(:created), response.body
    body = response.parsed_body.fetch("document")
    expect(body).to include("category" => "w2", "client_visible" => false, "scan_status" => "pending", "downloadable" => false,
      "filename" => "W-2 Avery.pdf", "content_type" => "application/pdf", "byte_size" => pdf_bytes.bytesize,
      "checksum_sha256" => Digest::SHA256.hexdigest(pdf_bytes), "upload_source" => "staff")
    expect(body.to_json).not_to include("tax_quarantine", "tax_vault")

    document = stored(body.fetch("id"))
    expect(document).to have_attributes(uploaded_by_id: preparer.id, tax_client_id: client.id, storage_key: nil)
    expect(document.quarantine_key).to start_with("tax_quarantine/org/#{organization.id}/tax_returns/#{tax_return.id}/")
    expect(File.binread(local_path(document.quarantine_key, "quarantine"))).to eq(pdf_bytes)
    upload_entry = tax_audit_entries.last
    expect(upload_entry).to have_attributes(event_category: "upload", outcome: "success", resource_type: "TaxReturnDocument",
      resource_id: document.id.to_s, tax_client_id: client.id, actor_user_id: preparer.id)
    expect(upload_entry.metadata).to include("category" => "w2", "client_visible" => false, "scan_status" => "pending")
    expect(upload_entry.metadata.to_json).not_to include("Avery")

    perform_enqueued_jobs
    document = stored(document.id)
    expect(scanner.scanned_bytes).to eq(pdf_bytes)
    expect(document).to have_attributes(scan_status: "clean", quarantine_key: nil)
    expect(document.scanned_at).to be_present
    expect(document.storage_key).to start_with("tax_vault/org/#{organization.id}/tax_returns/#{tax_return.id}/")
    expect(File.binread(local_path(document.storage_key, "vault"))).to eq(pdf_bytes)
    expect(Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", "**", "*")).select { |path| File.file?(path) }).to be_empty
    results = TenantScope.as_tax_system(reason: "Read the spec scan audit", actor: "spec") do
      TaxAuditLog.where(event_category: "system_scope", action: "tax_document_scan_result").to_a
    end
    expect(results.map { |entry| entry.metadata["result"] }).to eq([ "clean" ])
    # The scan keeps the uploader's address and request, by id only.
    expect(results.sole).to have_attributes(ip_address: "127.0.0.1", user_agent: upload_entry.user_agent)
    expect(results.sole.metadata["started_by"]).to eq("type" => "staff_user", "id" => preparer.id.to_s, "request_id" => upload_entry.request_id)
    expect(payroll_audit_actions.grep(/tax_practice|tax_document/)).to be_empty
  end

  it "accepts files up to 50 MB and refuses larger or disallowed files before storing anything, with logged 422s" do
    big = pdf_bytes + ("0" * (26.megabytes - pdf_bytes.bytesize))
    upload!(upload_file(big, name: "prior-return.pdf"), category: "prior_return")
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("document", "byte_size")).to eq(26.megabytes)

    upload!(upload_file(pdf_bytes + ("0" * (50.megabytes + 1 - pdf_bytes.bytesize))))
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_document_file_invalid", "error" => "The file must be 50 MB or smaller")

    upload!(upload_file("MZ\x90\x00binary".b, name: "setup.exe", type: "application/octet-stream"))
    expect(response.parsed_body.fetch("code")).to eq("tax_document_file_invalid")
    upload!(upload_file("plain text".b, name: "statement.pdf"))
    expect(response.parsed_body.fetch("code")).to eq("tax_document_file_invalid")
    upload!(category: "passport_scan")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_document_invalid")
    upload!(client_visible: "maybe")
    expect(response.parsed_body.fetch("code")).to eq("tax_document_invalid")
    post documents_path, headers: tax_sign_in(preparer), params: { category: "w2" }
    expect(response.parsed_body.fetch("code")).to eq("tax_document_file_required")

    expect(as_tax_staff(organization) { TaxReturnDocument.count }).to eq(1)
    expect(Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", "**", "*")).count { |path| File.file?(path) }).to eq(1)
    denied = tax_audit_entries.select { |entry| entry.outcome == "denied" }
    expect(denied.size).to eq(6)
    expect(denied).to all(have_attributes(event_category: "mutation", http_status: 422))
  end

  it "names the 50 MB limit in the refusal even when the byte limit is shrunk" do
    stub_const("TaxReturnDocument::MAX_BYTES", 10)
    upload!
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("error")).to eq("The file must be 50 MB or smaller")
  end

  it "accepts every category and keeps client_visible false unless staff send true" do
    TaxReturnDocument::CATEGORIES.each do |category|
      upload!(category: category)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("document", "client_visible")).to be(false)
    end
    upload!(client_visible: "true", category: "final_return")
    expect(response.parsed_body.dig("document", "client_visible")).to be(true)
  end

  it "refuses uploads and scans without a real malware scanner, outside the test environment" do
    TaxDocumentScanner.allow_noop = false
    TaxDocumentScanner.adapter = ClientDocumentScanner::Noop.new
    upload!
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("tax_document_uploads_unavailable")
    expect(tax_audit_entries.last).to have_attributes(event_category: "upload", outcome: "error", http_status: 503)
    expect(as_tax_staff(organization) { TaxReturnDocument.count }).to eq(0)
    expect(Dir.exist?(TaxDocumentStorage::LOCAL_ROOT.join("quarantine"))).to be(false)

    TaxDocumentScanner.adapter = scanner
    upload!
    id = response.parsed_body.dig("document", "id")
    TaxDocumentScanner.adapter = ClientDocumentScanner::Noop.new
    expect { ScanTaxReturnDocumentJob.perform_now(id, organization.id) }.to raise_error(TaxDocumentScanner::Unavailable)
    expect(stored(id).scan_status).to eq("pending")
  end

  it "still fails closed (503 uploads, scan job refusal, and clean-only downloads) on an immutable demo organization" do
    demo_org = create(:organization, demo: true)
    demo_staff = create(:user, organization: demo_org, company: nil, role: :tax_only, clerk_id: "user_demo_doc_staff", name: "Demo Preparer")
    tax_workspace_on!(demo_org)
    tax_grant!(demo_staff, demo_org)
    demo_client = as_tax_staff(demo_org) { TaxClient.create!(organization: demo_org, first_name: "Demo", last_name: "Taxpayer") }
    demo_return = as_tax_staff(demo_org) { TaxReturn.create!(organization: demo_org, tax_client: demo_client, tax_year: 2026) }
    demo_docs_path = "/api/v1/tax_practice/returns/#{demo_return.id}/documents"

    # Without a real scanner, demo uploads return 503 and write nothing.
    TaxDocumentScanner.allow_noop = false
    TaxDocumentScanner.adapter = ClientDocumentScanner::Noop.new
    post demo_docs_path, headers: tax_sign_in(demo_staff), params: { file: upload_file, category: "w2" }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("tax_document_uploads_unavailable")
    expect(as_tax_staff(demo_org) { TaxReturnDocument.count }).to eq(0)

    # Without dedicated Tax storage (even with a real scanner), demo uploads still return 503.
    TaxDocumentScanner.adapter = scanner
    allow(TaxDocumentStorage).to receive(:configuration_failure).and_return("Tax document storage isn't configured")
    post demo_docs_path, headers: tax_sign_in(demo_staff), params: { file: upload_file, category: "w2" }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("tax_document_uploads_unavailable")
    expect(as_tax_staff(demo_org) { TaxReturnDocument.count }).to eq(0)

    # Even if a pending row exists on a demo org, ScanTaxReturnDocumentJob and download_url both fail closed.
    allow(TaxDocumentStorage).to receive(:configuration_failure).and_call_original
    post demo_docs_path, headers: tax_sign_in(demo_staff), params: { file: upload_file, category: "w2" }
    expect(response).to have_http_status(:created), response.body
    doc_id = response.parsed_body.dig("document", "id")

    post "#{demo_docs_path}/#{doc_id}/download_url", headers: tax_sign_in(demo_staff), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_document_not_clean", "scan_status" => "pending")
    expect(as_tax_staff(demo_org) { TaxReturnDocument.find(doc_id).downloadable? }).to be(false)

    TaxDocumentScanner.adapter = ClientDocumentScanner::Noop.new
    expect { ScanTaxReturnDocumentJob.perform_now(doc_id, demo_org.id) }.to raise_error(TaxDocumentScanner::Unavailable)
    expect(as_tax_staff(demo_org) { TaxReturnDocument.find(doc_id).scan_status }).to eq("pending")
  end

  it "refuses preview and download links for every status but clean, logged as 409s" do
    upload!
    id = response.parsed_body.dig("document", "id")
    download_url(id)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_document_not_clean", "scan_status" => "pending")
    expect(response.parsed_body).not_to have_key("url")

    %w[not_scanned infected error].each do |status|
      scanner.result = status
      upload!
      other = response.parsed_body.dig("document", "id")
      perform_enqueued_jobs
      expect(stored(other).scan_status).to eq(status)
      %w[attachment inline].each do |disposition|
        download_url(other, disposition: disposition)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body.fetch("scan_status")).to eq(status)
      end
    end
    infected = as_tax_staff(organization) { TaxReturnDocument.find_by!(scan_status: "infected") }
    expect(infected.quarantine_key).to be_nil
    errored = as_tax_staff(organization) { TaxReturnDocument.find_by!(scan_status: "error") }
    expect(File.exist?(local_path(errored.quarantine_key, "quarantine"))).to be(true)

    refusals = tax_audit_entries.select { |entry| entry.event_category == "download" }
    expect(refusals.size).to eq(7)
    expect(refusals).to all(have_attributes(outcome: "denied", http_status: 409))
    expect(refusals.map { |entry| entry.metadata["purpose"] }.uniq).to contain_exactly("download", "preview")
  end

  it "returns a short-lived signed link bound to the clean vault copy, and withholds it if the audit fails" do
    upload!
    id = response.parsed_body.dig("document", "id")
    perform_enqueued_jobs
    document = stored(id)

    download_url(id, disposition: "inline")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("disposition" => "inline", "expires_in" => 300)
    expect(response.parsed_body.fetch("url")).to eq("local-tax-vault://#{document.storage_key}?expires_in=300&disposition=inline")
    expect(tax_audit_entries.last).to have_attributes(event_category: "download", outcome: "success", http_status: 200,
      resource_id: id.to_s)
    expect(tax_audit_entries.last.metadata).to include("purpose" => "preview", "expires_in" => 300)

    allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **attributes|
      raise ActiveRecord::StatementInvalid, "audit down" if attributes[:event_category] == "download"

      original.call(**attributes)
    end
    download_url(id)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq(TaxAuditable::UNAVAILABLE.stringify_keys)
    expect(response.body).not_to include("tax_vault")
  end

  it "toggles client visibility and recategorizes with logged field names, and logs a no-op edit as a read" do
    upload!
    id = response.parsed_body.dig("document", "id")
    patch "#{documents_path}/#{id}", headers: tax_sign_in(preparer), as: :json,
      params: { document: { client_visible: true, category: "final_return", description: "Signed copy" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("document")).to include("client_visible" => true, "category" => "final_return")
    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "mutation", outcome: "success")
    expect(entry.metadata).to include("changed_fields" => %w[category client_visible description], "client_visible" => true)
    expect(entry.metadata.to_json).not_to include("Signed copy")

    patch "#{documents_path}/#{id}", headers: tax_sign_in(preparer), as: :json, params: { document: { client_visible: true } }
    expect(response).to have_http_status(:ok)
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success")
    expect(tax_audit_entries.last.metadata).to include("unchanged" => true)

    patch "#{documents_path}/#{id}", headers: tax_sign_in(preparer), as: :json, params: { document: { client_visible: "yes" } }
    expect(response).to have_http_status(:unprocessable_content)
    patch "#{documents_path}/#{id}", headers: tax_sign_in(preparer), as: :json, params: { document: { scan_status: "clean" } }
    expect(stored(id).scan_status).to eq("pending")
    expect(tax_audit_entries.last.metadata).to include("unchanged" => true)
  end

  it "lists and shows documents with keyset pages and logs each read" do
    3.times { upload! }
    get documents_path, headers: tax_sign_in(preparer), params: { per_page: 2 }
    expect(response).to have_http_status(:ok)
    first_page = response.parsed_body
    expect(first_page.fetch("documents").size).to eq(2)
    get documents_path, headers: tax_sign_in(preparer), params: { per_page: 2, after_id: first_page.dig("meta", "next_after_id") }
    expect(response.parsed_body.fetch("documents").size).to eq(1)
    expect(response.parsed_body.dig("meta", "next_after_id")).to be_nil
    get documents_path, headers: tax_sign_in(preparer), params: { after_id: "-1" }
    expect(response).to have_http_status(:unprocessable_content)

    id = first_page.fetch("documents").first.fetch("id")
    get "#{documents_path}/#{id}", headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("document", "id")).to eq(id)
    reads = tax_audit_entries.select { |entry| entry.event_category == "read" }
    expect(reads.size).to eq(4)
    expect(reads.last).to have_attributes(resource_id: id.to_s, tax_client_id: client.id)
  end

  it "tombstones a deleted document, removes its stored file and hides it from every read" do
    upload!
    id = response.parsed_body.dig("document", "id")
    perform_enqueued_jobs
    vault_key = stored(id).storage_key
    patch "#{documents_path}/#{id}", headers: tax_sign_in(preparer), as: :json, params: { document: { client_visible: true } }

    delete "#{documents_path}/#{id}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("storage_purged" => true)
    expect(File.exist?(local_path(vault_key, "vault"))).to be(false)
    document = stored(id)
    expect(document).to have_attributes(client_visible: false, deleted_by_id: preparer.id, storage_key: nil, quarantine_key: nil)
    expect(document.deleted_at).to be_present
    mutations = tax_audit_entries.select { |entry| entry.event_category == "mutation" }.last(2)
    expect(mutations.map(&:metadata)).to match([ include("deleted" => true), include("storage_purged" => true) ])

    [ -> { get "#{documents_path}/#{id}", headers: tax_sign_in(preparer) },
      -> { download_url(id) },
      -> { delete "#{documents_path}/#{id}", headers: tax_sign_in(preparer) } ].each do |request|
      request.call
      expect(response).to have_http_status(:not_found)
    end
    get documents_path, headers: tax_sign_in(preparer)
    expect(response.parsed_body.fetch("documents")).to be_empty
  end

  it "drops a scan result for a document deleted mid-scan and never promotes it" do
    upload!
    id = response.parsed_body.dig("document", "id")
    scanner.define_singleton_method(:scan) do |document:, storage:|
      TenantScope.as_tax_system(reason: "Delete during the spec scan", actor: "spec") do
        TaxReturnDocument.where(id: document.id).update_all(deleted_at: Time.current)
      end
      "clean"
    end
    ScanTaxReturnDocumentJob.perform_now(id, organization.id)
    expect(stored(id)).to have_attributes(scan_status: "pending", storage_key: nil)
    expect(Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("vault", "**", "*")).select { |path| File.file?(path) }).to be_empty
  end

  it "never hands the scanner a quarantined file that was replaced or grew after upload, and marks it error" do
    { "%PDF-1.4 swapped".b => TaxDocumentStorage::ChecksumMismatch,
      (pdf_bytes + "appended") => TaxDocumentStorage::ObjectTooLarge }.each do |bytes, error|
      upload!
      id = response.parsed_body.dig("document", "id")
      File.binwrite(local_path(stored(id).quarantine_key, "quarantine"), bytes)
      scanner.scanned_bytes = nil
      expect { ScanTaxReturnDocumentJob.perform_now(id, organization.id) }.to raise_error(error)
      expect(scanner.scanned_bytes).to be_nil
      expect(stored(id)).to have_attributes(scan_status: "error", storage_key: nil)
    end
    expect(Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("vault", "**", "*")).select { |path| File.file?(path) }).to be_empty
  end

  it "removes the vault copy when recording a clean result fails, and keeps the file pending in quarantine" do
    upload!
    id = response.parsed_body.dig("document", "id")
    allow_any_instance_of(ScanTaxReturnDocumentJob).to receive(:settle!).and_wrap_original do |original, document, status, **rest|
      raise ActiveRecord::StatementInvalid, "result write failed" if status == "clean"

      original.call(document, status, **rest)
    end
    expect { ScanTaxReturnDocumentJob.perform_now(id, organization.id) }.to raise_error(ActiveRecord::StatementInvalid)
    document = stored(id)
    expect(document).to have_attributes(scan_status: "pending", storage_key: nil)
    expect(File.exist?(local_path(document.quarantine_key, "quarantine"))).to be(true)
    expect(Dir.glob(TaxDocumentStorage::LOCAL_ROOT.join("vault", "**", "*")).select { |path| File.file?(path) }).to be_empty
  end

  it "keeps an infected file's quarantine key when its removal fails, so it can be cleaned up later" do
    scanner.result = "infected"
    upload!
    id = response.parsed_body.dig("document", "id")
    key = stored(id).quarantine_key
    allow_any_instance_of(TaxDocumentStorage).to receive(:delete).and_raise(TaxDocumentStorage::StorageError, "delete failed")
    ScanTaxReturnDocumentJob.perform_now(id, organization.id)
    expect(stored(id)).to have_attributes(scan_status: "infected", quarantine_key: key)
  end

  # Another request's delete commits between set_document and lock!.
  def delete_concurrently_before_lock(id)
    allow_any_instance_of(TaxReturnDocument).to receive(:lock!).and_wrap_original do |original, *args|
      TaxReturnDocument.where(id: id).update_all(deleted_at: Time.current, deleted_by_id: preparer.id, client_visible: false)
      original.call(*args)
    end
  end

  it "answers a logged 404, never a 500 or a change, when a delete lands first (DELETE+DELETE and DELETE+PATCH)" do
    upload!
    first = response.parsed_body.dig("document", "id")
    upload!
    second = response.parsed_body.dig("document", "id")

    delete_concurrently_before_lock(first)
    delete "#{documents_path}/#{first}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:not_found)
    expect(stored(first).quarantine_key).to be_present

    delete_concurrently_before_lock(second)
    patch "#{documents_path}/#{second}", headers: tax_sign_in(preparer), as: :json,
      params: { document: { client_visible: true, category: "final_return" } }
    expect(response).to have_http_status(:not_found)
    expect(stored(second)).to have_attributes(client_visible: false, category: "w2")

    denials = tax_audit_entries.last(2)
    expect(denials).to all(have_attributes(outcome: "denied", http_status: 404, event_category: "security"))
    expect(denials.map { |entry| entry.metadata["deleted_concurrently"] }).to eq([ true, true ])
    expect(tax_audit_entries.count { |entry| entry.event_category == "mutation" }).to eq(0)
  end

  it "logs an edit that only normalizes to the stored values as one read, never also a mutation" do
    upload!(description: "Employer copy")
    id = response.parsed_body.dig("document", "id")
    before = tax_audit_entries.size
    patch "#{documents_path}/#{id}", headers: tax_sign_in(preparer), as: :json,
      params: { document: { category: " W2 ", description: "  Employer copy  " } }
    expect(response).to have_http_status(:ok)
    added = tax_audit_entries.drop(before)
    expect(added.map(&:event_category)).to eq([ "read" ])
    expect(added.sole.metadata).to include("unchanged" => true)
  end

  it "keeps another organization's documents and returns out of reach with logged 404s" do
    upload!
    id = response.parsed_body.dig("document", "id")
    tax_workspace_on!(other_org)
    tax_grant!(other_staff, other_org)
    get documents_path, headers: tax_sign_in(other_staff)
    expect(response).to have_http_status(:not_found)
    get "#{documents_path}/#{id}", headers: tax_sign_in(other_staff)
    expect(response).to have_http_status(:not_found)
    other_return = as_tax_staff(other_org) do
      TaxReturn.create!(organization: other_org, tax_year: 2026,
        tax_client: TaxClient.create!(organization: other_org, first_name: "Blake", last_name: "Sample"))
    end
    post "/api/v1/tax_practice/returns/#{other_return.id}/documents/#{id}/download_url", headers: tax_sign_in(other_staff)
    expect(response).to have_http_status(:not_found)
    expect(tax_audit_entries.last(3)).to all(have_attributes(outcome: "denied", http_status: 404))
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "allows staff to rescan an errored document back to pending, and refuses rescanning clean, pending, infected, or unavailable rows" do
    scanner.result = "error"
    upload!
    errored_id = response.parsed_body.dig("document", "id")
    perform_enqueued_jobs
    expect(stored(errored_id)).to have_attributes(scan_status: "error", storage_key: nil)

    # Rescan resets error -> pending and enqueues a forced upload scan.
    expect do
      post "#{documents_path}/#{errored_id}/rescan", headers: tax_sign_in(preparer), as: :json
    end.to have_enqueued_job(ScanTaxReturnDocumentJob).with(errored_id, organization.id, force_upload: true)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("document")).to include("id" => errored_id, "scan_status" => "pending", "downloadable" => false)
    expect(stored(errored_id)).to have_attributes(scan_status: "pending", scanned_at: nil)

    # Pending document cannot be rescanned again (409).
    post "#{documents_path}/#{errored_id}/rescan", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_document_not_rescanable", "scan_status" => "pending")

    # Subsequent clean scan promotes it to the vault.
    scanner.result = "clean"
    perform_enqueued_jobs
    expect(stored(errored_id)).to have_attributes(scan_status: "clean", quarantine_key: nil)

    # Clean document cannot be rescanned (409).
    post "#{documents_path}/#{errored_id}/rescan", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_document_not_rescanable", "scan_status" => "clean")

    # Infected document cannot be rescanned (409).
    scanner.result = "infected"
    upload!
    infected_id = response.parsed_body.dig("document", "id")
    perform_enqueued_jobs
    post "#{documents_path}/#{infected_id}/rescan", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_document_not_rescanable", "scan_status" => "infected")

    # Unavailable scanner refuses rescan with 503.
    scanner.result = "error"
    upload!
    second_error_id = response.parsed_body.dig("document", "id")
    perform_enqueued_jobs
    TaxDocumentScanner.allow_noop = false
    TaxDocumentScanner.adapter = ClientDocumentScanner::Noop.new
    post "#{documents_path}/#{second_error_id}/rescan", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("tax_document_uploads_unavailable")
    expect(stored(second_error_id).scan_status).to eq("error")
  end
end
