# frozen_string_literal: true

require "rails_helper"
require "combine_pdf"
require "pdf/reader"

# The Preparer packet: one PDF per return (cover page, then the return's clean
# documents in a standard order) for the preparer's tax software. Staff only,
# scoped to the return's organization, every download in tax_audit_logs.
RSpec.describe "Api::V1::TaxPractice::TaxReturnDocuments#preparer_packet", type: :request do
  let(:organization) { create(:organization, name: "Sample Tax Firm") }
  let(:other_org) { create(:organization) }
  let(:preparer) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_packet_preparer", name: "Pat Preparer")
  end
  let(:other_staff) { create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_packet_other") }
  let!(:client) do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Avery", last_name: "Sample", spouse_name: "Jordan Sample",
        email: "avery@example.test", phone: "671-555-0100", mailing_address: "PO Box 100, Hagatna, GU 96910-0100",
        filing_status: "married_filing_jointly", has_prior_year_return: true)
    end
  end
  let!(:tax_return) do
    as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, jurisdiction: "guam")
    end
  end
  let(:packet_path) { "/api/v1/tax_practice/returns/#{tax_return.id}/documents/preparer_packet" }
  let(:base_time) { Time.zone.parse("2026-12-20 09:00") }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
    FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT)
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_workspace_on!(other_org)
    tax_grant!(preparer, organization)
    tax_grant!(other_staff, other_org)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def pdf_with_pages(*labels)
    Prawn::Document.new(page_size: "LETTER").tap do |pdf|
      labels.each_with_index do |label, index|
        pdf.start_new_page if index.positive?
        pdf.text label
      end
    end.render
  end

  def png_bytes
    require "vips"
    Vips::Image.black(40, 20).add(200).cast(:uchar).pngsave_buffer
  end

  # A document settled the way ScanTaxReturnDocumentJob settles a clean scan,
  # with its bytes in the local vault.
  def vault_document!(bytes, category:, filename:, content_type: "application/pdf", minutes: 0, scan_status: "clean",
                      description: nil)
    key = ->(prefix) { TaxDocumentStorage.key_for(prefix, organization_id: organization.id, tax_return_id: tax_return.id, filename: filename) }
    document = as_tax_staff(organization) do
      TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client: client, category: category,
        filename: filename, description: description, content_type: content_type, byte_size: bytes.bytesize,
        checksum_sha256: Digest::SHA256.hexdigest(bytes), scan_status: "pending", upload_source: "staff", uploaded_by: preparer,
        quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX), created_at: base_time + minutes.minutes)
    end
    if scan_status == "clean"
      vault_key = key.call(TaxDocumentStorage::VAULT_PREFIX)
      path = TaxDocumentStorage::LOCAL_ROOT.join("vault", vault_key)
      FileUtils.mkdir_p(path.dirname)
      File.binwrite(path, bytes)
      TenantScope.as_tax_system(reason: "Settle a spec packet document", actor: "spec") do
        TaxReturnDocument.where(id: document.id).update_all(scan_status: "clean", scanned_at: Time.current,
          storage_key: vault_key, quarantine_key: nil)
      end
    elsif scan_status != "pending"
      TenantScope.as_tax_system(reason: "Settle a spec packet document", actor: "spec") do
        TaxReturnDocument.where(id: document.id).update_all(scan_status: scan_status, scanned_at: Time.current)
      end
    end
    document
  end

  def packet_text(body)
    reader = PDF::Reader.new(StringIO.new(body))
    reader.pages.map(&:text)
  end

  it "builds one PDF: a cover page, then IDs, wages, 1099s, prior-year and other documents in order, with bookmarks" do
    vault_document!(pdf_with_pages("RECEIPT PAGE"), category: "other", filename: "receipt.pdf", minutes: 1)
    vault_document!(pdf_with_pages("INT PAGE"), category: "1099", filename: "1099-INT Sample Bank.pdf", minutes: 2)
    vault_document!(pdf_with_pages("NEC PAGE"), category: "1099", filename: "1099-NEC.pdf", minutes: 9)
    vault_document!(pdf_with_pages("W2 PAGE ONE", "W2 PAGE TWO"), category: "w2", filename: "W-2GU Sample Hotel.pdf", minutes: 3)
    vault_document!(png_bytes, category: "id", filename: "license.png", content_type: "image/png", minutes: 8)
    vault_document!(pdf_with_pages("PRIOR PAGE"), category: "prior_return", filename: "2025 return.pdf", minutes: 4)
    vault_document!(pdf_with_pages("FINAL"), category: "final_return", filename: "final.pdf", minutes: 5)
    as_tax_staff(organization) do
      tax_return.income_sources.create!(organization: organization, source_type: "w2", payer_name: "Sample Hotel")
      tax_return.income_sources.create!(organization: organization, source_type: "1099_r", payer_name: "Island Pension Plan")
      tax_return.update!(assigned_to: preparer)
    end

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    expect(response.media_type).to eq("application/pdf")
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
    expect(response.headers["Content-Disposition"]).to include("attachment", "sample-avery-2026-preparer-packet-return-#{tax_return.id}.pdf")
    pages = packet_text(response.body)
    cover = pages.first
    expect(cover).to include("Sample Tax Firm", "Preparer packet", "Avery Sample and Jordan Sample", "2026", "Guam (DRT)",
      "Married filing jointly", "Pat Preparer", "avery@example.test", "Not stored in the app", "Generated", "ChST")
    expect(cover).to include("Firm work product", "1099-R from Island Pension Plan")
    expect(cover).not_to include("W-2 from Sample Hotel")
    expect(cover).not_to include("Prior-year return (the client")
    body_pages = pages.drop(1).map(&:squish)
    expect(body_pages.size).to eq(7)
    expect(body_pages[0]).to be_empty # the ID photo, an image page
    expect(body_pages[1..]).to eq([ "W2 PAGE ONE", "W2 PAGE TWO", "NEC PAGE", "INT PAGE", "PRIOR PAGE", "RECEIPT PAGE" ])
    expect(cover).to match(/3.4\s+Wage statements/)

    outline_titles = []
    combined = CombinePDF.parse(response.body)
    node = combined.outlines[:First]
    while node
      item = node[:referenced_object] || node
      outline_titles << item[:Title]
      node = item[:Next]
    end
    expect(outline_titles.first).to eq("Cover page")
    expect(outline_titles.size).to eq(7)
    expect(outline_titles[1]).to start_with("ID documents: license.png")

    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "export", outcome: "success", actor_user_id: preparer.id,
      resource_type: "TaxReturn", resource_id: tax_return.id.to_s, tax_client_id: client.id)
    expect(entry.metadata).to include("packet" => "preparer", "document_count" => 7, "included_count" => 6, "skipped_count" => 0,
      "excluded_count" => 1, "missing_count" => 1, "page_count" => 8)
    expect(entry.metadata.to_json).not_to include("Avery", "Sample", "license", "receipt")
  end

  it "lists unsupported, unreadable and unscanned files as not included instead of failing the packet" do
    vault_document!(pdf_with_pages("GOOD PAGE"), category: "w2", filename: "w2.pdf")
    vault_document!("%PDF-1.4\nthis is not really a pdf\n".b, category: "1099", filename: "broken 1099.pdf", minutes: 1)
    vault_document!("PK\x03\x04 fake docx".b, category: "other", filename: "notes.docx", minutes: 2,
      content_type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document")
    vault_document!(pdf_with_pages("PENDING"), category: "other", filename: "pending.pdf", minutes: 3, scan_status: "pending")
    vault_document!(pdf_with_pages("INFECTED"), category: "other", filename: "bad.pdf", minutes: 4, scan_status: "infected")

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    pages = packet_text(response.body)
    cover = pages.first.squish
    expect(cover).to include("Not included", "broken 1099.pdf", "couldn't be read", "notes.docx", "A Word file can't go in a PDF",
      "pending.pdf", "Waiting on its malware scan", "bad.pdf", "found a threat")
    expect(pages.drop(1).map(&:squish)).to eq([ "GOOD PAGE" ])
    expect(tax_audit_entries.last.metadata).to include("included_count" => 1, "skipped_count" => 4)
  end

  it "shows a taxpayer ID only as its last four digits" do
    vault_document!(pdf_with_pages("W2"), category: "w2", filename: "W-2 123-45-6789.pdf", description: "EIN 98-7654321, SSN 111223333")

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    cover = packet_text(response.body).first
    expect(cover).to include("***-**-6789", "***-**-4321", "***-**-3333", "96910-0100", "671-555-0100")
    expect(cover).not_to match(/123-45-6789|98-7654321|111223333/)
  end

  it "refuses a return with no documents, and one over the size cap, with logged 422s" do
    get packet_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_preparer_packet_empty")

    vault_document!(pdf_with_pages("A"), category: "w2", filename: "w2.pdf")
    stub_const("TaxReturns::PreparerPacket::MAX_SOURCE_BYTES", 10)
    get packet_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_preparer_packet_too_large")
    expect(response.parsed_body.fetch("error")).to include("Download the documents one at a time")

    stub_const("TaxReturns::PreparerPacket::MAX_SOURCE_BYTES", 150.megabytes)
    stub_const("TaxReturns::PreparerPacket::MAX_PAGES", 0)
    get packet_path, headers: tax_sign_in(preparer)
    expect(response.parsed_body.fetch("code")).to eq("tax_preparer_packet_too_large")

    denied = tax_audit_entries.select { |entry| entry.outcome == "denied" }
    expect(denied.map(&:event_category).uniq).to eq([ "export" ])
    expect(denied.map { |entry| entry.metadata["code"] }).to eq(%w[tax_preparer_packet_empty tax_preparer_packet_too_large
      tax_preparer_packet_too_large])
  end

  it "is a logged 404 for staff of another organization and refused for a tax client account" do
    vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")

    get packet_path, headers: tax_sign_in(other_staff)
    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("%PDF")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 404, actor_user_id: other_staff.id)

    client_user = create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_packet_client")
    get packet_path, headers: tax_sign_in(client_user)
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include("%PDF")
    expect(tax_audit_entries.select { |entry| entry.event_category == "export" && entry.outcome == "success" }).to be_empty
  end

  it "reports the return's live document count on the return detail" do
    vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
    vault_document!(pdf_with_pages("X"), category: "other", filename: "x.pdf", scan_status: "pending")

    get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer)

    expect(response.parsed_body.dig("return", "document_count")).to eq(2)
  end
end
