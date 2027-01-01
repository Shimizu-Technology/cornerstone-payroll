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

  def vault_path(document)
    key = as_tax_staff(organization) { TaxReturnDocument.find(document.id).storage_key }
    TaxDocumentStorage::LOCAL_ROOT.join("vault", key)
  end

  def outline(body)
    combined = CombinePDF.parse(body)
    items = []
    node = combined.outlines[:First]
    while node
      item = node[:referenced_object] || node
      title = item[:Title].to_s.b
      title = title.byteslice(2..).force_encoding(Encoding::UTF_16BE).encode(Encoding::UTF_8) if title.start_with?("\xFE\xFF".b)
      dest = item[:Dest].first
      items << { title: title.force_encoding(Encoding::UTF_8), page: combined.pages.index { |page| page.equal?(dest[:referenced_object] || dest) } }
      node = item[:Next]
    end
    items
  end

  def packet_text(body)
    reader = PDF::Reader.new(StringIO.new(body))
    reader.pages.map(&:text)
  end

  it "labels a Social Security letter by its agency on the packet cover" do
    as_tax_staff(organization) do
      tax_return.update!(return_type: "notice", jurisdiction: "federal", letter_agency: "ssa", letter_subject: "Benefit statement")
    end
    vault_document!(pdf_with_pages("LETTER"), category: "other", filename: "letter.pdf")

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    cover = packet_text(response.body).first
    expect(cover).to match(/Agency\s+Social Security/)
    expect(cover).not_to include("Federal (IRS)", "Filing with")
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
    expect(response.headers["Content-Disposition"]).to include("attachment", "preparer-packet-2026-return-#{tax_return.id}.pdf")
    expect(response.headers["Content-Disposition"]).not_to match(/avery|sample/i)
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

    stub_const("TaxReturns::PreparerPacket::MAX_SOURCE_BYTES", 60.megabytes)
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

  describe "taxpayer IDs" do
    it "masks every SSN, ITIN and EIN shape in file names, descriptions, contacts, bookmarks and the heading" do
      as_tax_staff(organization) do
        client.update!(last_name: "Sample 123-45-6789", mailing_address: "EIN 12 3456789, PO Box 100, Hagatna, GU 96910-0100",
          phone: "1-671-555-0100")
      end
      names = %w[W-2-123-45-6789.pdf 123-45-6789-W2.pdf w2-123456789.pdf ein-12-3456789.pdf 12-3456789-k1.pdf W2_123_45_6789.pdf]
      names.each_with_index do |name, index|
        vault_document!(pdf_with_pages("PAGE #{index}"), category: "w2", filename: name, minutes: index)
      end
      vault_document!("PK fake".b, category: "other", filename: "notes 123456789.docx", minutes: 7,
        content_type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", description: "EIN 12 3456789")
      vault_document!(pdf_with_pages("FINAL"), category: "final_return", filename: "final 123-45-6789.pdf", minutes: 8)
      vault_document!(pdf_with_pages("DATED"), category: "other", filename: "receipt.pdf", minutes: 9,
        description: "Paid 2026-12-20, call 671-555-0100 or 1-671-555-0100, ZIP 96910-0100")
      as_tax_staff(organization) do
        tax_return.income_sources.create!(organization: organization, source_type: "1099_nec", payer_name: "Client 98-7654321")
      end

      get packet_path, headers: tax_sign_in(preparer)

      expect(response).to have_http_status(:ok), response.body
      disposition = response.headers["Content-Disposition"]
      expect(disposition).to include("preparer-packet-#{tax_return.tax_year}-return-#{tax_return.id}.pdf")
      # The return's own id is the one number allowed in the file name. Once the
      # test database's ids reach four digits it would otherwise look like a TIN fragment.
      expect(disposition.gsub("-return-#{tax_return.id}.pdf", "-return-ID.pdf")).not_to match(/\d{4}(?!-return)|6789|sample/i)
      cover = packet_text(response.body).first(2).join("\n").squish
      titles = outline(response.body).map { |item| item[:title] }.join("\n")
      [ cover, titles ].each do |text|
        expect(text).not_to match(/123-45-6789|123456789|12-3456789|12 3456789|123_45_6789|98-7654321/)
      end
      expect(cover).to include("Sample ***-**-6789", "EIN ***-**-6789", "W-2-***-**-6789.pdf", "***-**-6789-W2.pdf", "w2-***-**-6789.pdf",
        "ein-***-**-6789.pdf", "***-**-6789-k1.pdf", "W2_***-**-6789.pdf", "notes ***-**-6789.docx", "final ***-**-6789.pdf",
        "1099-NEC from Client ***-**-4321")
      expect(titles).to include("W-2-***-**-6789.pdf", "W2_***-**-6789.pdf")
      expect(cover).to include("2026-12-20", "671-555-0100", "1-671-555-0100", "96910-0100")
    end

    it "leaves ZIP+4 codes, phone numbers and ISO dates alone" do
      text = "96910-0100 671-555-0100 1-671-555-0100 2026-12-20 6715550100"
      expect(TaxReturns::PreparerPacket.mask_taxpayer_ids(text)).to eq(text)
      expect(TaxReturns::PreparerPacket.mask_taxpayer_ids("EIN 12 3456789")).to eq("EIN ***-**-6789")
      unicode = "671\u2013555\u20130100 96910\u20130100 2026\u201312\u201320 671_555_0100"
      expect(TaxReturns::PreparerPacket.mask_taxpayer_ids(unicode)).to eq(unicode)
    end

    it "masks IDs typed with doubled or tripled separators, but not ZIP+4s, phones or dates typed that way" do
      {
        "SSN 123  45  6789" => "SSN ***-**-6789",
        "123 - 45 - 6789" => "***-**-6789",
        "123__45__6789.pdf" => "***-**-6789.pdf",
        "EIN 12  3456789" => "EIN ***-**-6789"
      }.each do |text, masked|
        expect(TaxReturns::PreparerPacket.mask_taxpayer_ids(text)).to eq(masked)
      end
      text = "671  555  0100 96910  0100 2026  12  20 1-671  555  0100 96910 - 0100"
      expect(TaxReturns::PreparerPacket.mask_taxpayer_ids(text)).to eq(text)
      # Four separators is past the bounded run, so it's left as typed.
      expect(TaxReturns::PreparerPacket.mask_taxpayer_ids("123    45 6789")).to eq("123    45 6789")
    end

    it "masks an underscored EIN and IDs pasted with Unicode dashes or no-break spaces" do
      {
        "EIN_12_3456789.pdf" => "EIN_***-**-6789.pdf",
        "12_3456789" => "***-**-6789",
        "123\u201345\u20136789" => "***-**-6789",
        "123\u201145\u20116789" => "***-**-6789",
        "123\u00A045\u00A06789" => "***-**-6789",
        "12\u20133456789" => "***-**-6789",
        "12\u22123456789" => "***-**-6789"
      }.each do |text, masked|
        expect(TaxReturns::PreparerPacket.mask_taxpayer_ids(text)).to eq(masked)
      end
    end
  end

  it "names a business client by its business name" do
    as_tax_staff(organization) { client.update!(client_type: "business", business_name: "Example Trading LLC") }
    vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")

    get packet_path, headers: tax_sign_in(preparer)

    cover = packet_text(response.body).first.squish
    expect(cover).to include("Example Trading LLC and Jordan Sample")
  end

  it "leaves out a document from another return in the organization and a deleted one" do
    other_return = as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025, jurisdiction: "guam")
    end
    vault_document!(pdf_with_pages("MINE"), category: "w2", filename: "mine.pdf")
    deleted = vault_document!(pdf_with_pages("DELETED"), category: "w2", filename: "deleted.pdf", minutes: 1)
    as_tax_staff(organization) { TaxReturnDocument.find(deleted.id).update!(deleted_at: Time.current, deleted_by: preparer) }
    elsewhere_bytes = pdf_with_pages("ELSEWHERE")
    as_tax_staff(organization) do
      TaxReturnDocument.create!(organization: organization, tax_return: other_return, tax_client: client, category: "w2",
        filename: "elsewhere.pdf", content_type: "application/pdf", byte_size: elsewhere_bytes.bytesize,
        checksum_sha256: Digest::SHA256.hexdigest(elsewhere_bytes), scan_status: "pending", upload_source: "staff", uploaded_by: preparer,
        quarantine_key: TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: organization.id,
          tax_return_id: other_return.id, filename: "elsewhere.pdf"))
    end

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    pages = packet_text(response.body)
    expect(pages.drop(1).map(&:squish)).to eq([ "MINE" ])
    expect(pages.first).not_to include("deleted.pdf", "elsewhere.pdf")
    expect(tax_audit_entries.last.metadata).to include("document_count" => 1)
  end

  it "drops a document from another return or a deleted one, lists one stored outside the org's vault unread, and reports each" do
    mine = vault_document!(pdf_with_pages("MINE"), category: "w2", filename: "mine.pdf")
    stray = vault_document!(pdf_with_pages("STRAY"), category: "w2", filename: "stray.pdf", minutes: 1)
    deleted = vault_document!(pdf_with_pages("GONE"), category: "w2", filename: "gone.pdf", minutes: 2)
    foreign = vault_document!(pdf_with_pages("FOREIGN"), category: "w2", filename: "foreign.pdf", minutes: 3)
    documents = as_tax_staff(organization) { TaxReturnDocument.where(id: [ mine, stray, deleted, foreign ].map(&:id)).order(:id).to_a }
    allow(documents[1]).to receive(:tax_return_id).and_return(tax_return.id + 1000)
    documents[2].deleted_at = Time.current
    documents[3].storage_key = documents[3].storage_key.sub("org/#{organization.id}/", "org/#{organization.id + 1000}/")
    allow(PayrollTelemetry).to receive(:log).and_call_original
    allow(Rails.error).to receive(:report).and_call_original
    reads = []
    allow_any_instance_of(TaxDocumentStorage).to receive(:with_tempfile).and_wrap_original do |original, key, **kwargs, &block|
      reads << key
      original.call(key, **kwargs, &block)
    end

    result = as_tax_staff(organization) do
      TaxReturns::PreparerPacket.new(tax_return: tax_return, documents: documents, generated_by: preparer, firm_name: "Sample Tax Firm")
    end.build

    pages = packet_text(result.pdf)
    expect(pages.drop(1).map(&:squish)).to eq([ "MINE" ])
    expect(pages.first).not_to include("stray.pdf", "gone.pdf")
    expect(pages.first.squish).to include("foreign.pdf", "The stored file couldn't be read")
    expect(reads).to eq([ documents[0].storage_key ])
    %w[tax_return deleted storage_key].each do |reason|
      expect(PayrollTelemetry).to have_received(:log).with(:warn, "tax_preparer_packet_document_refused", hash_including(reason: reason))
      expect(Rails.error).to have_received(:report)
        .with(an_instance_of(TaxReturns::PreparerPacket::Error), hash_including(context: hash_including(reason: reason)))
    end
  end

  it "builds outside the Tax scope without touching the database" do
    vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
    as_tax_staff(organization) { tax_return.income_sources.create!(organization: organization, source_type: "w2", payer_name: "Sample Hotel") }
    queries = []
    scopes = []
    allow_any_instance_of(TaxReturns::PreparerPacket).to receive(:build).and_wrap_original do |original|
      scopes << TenantScope.current
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        queries << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name])
      end
      begin
        original.call
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end
    end

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    expect(scopes).to eq([ nil ])
    expect(queries).to be_empty
  end

  describe "resource limits" do
    it "stops reading files as soon as the page limit is passed" do
      3.times { |index| vault_document!(pdf_with_pages("P#{index}"), category: "w2", filename: "w2 #{index}.pdf", minutes: index) }
      stub_const("TaxReturns::PreparerPacket::MAX_PAGES", 1)
      reads = 0
      allow_any_instance_of(TaxDocumentStorage).to receive(:with_tempfile).and_wrap_original do |original, *args, **kwargs, &block|
        reads += 1
        original.call(*args, **kwargs, &block)
      end

      get packet_path, headers: tax_sign_in(preparer)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("over 1 pages", "Download the documents one at a time")
      expect(reads).to eq(2)
    end

    it "refuses too many files, and a build over its time budget, with logged 422s" do
      2.times { |index| vault_document!(pdf_with_pages("P#{index}"), category: "w2", filename: "w2 #{index}.pdf", minutes: index) }

      stub_const("TaxReturns::PreparerPacket::MAX_DOCUMENTS", 1)
      get packet_path, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("2 files to add, over the 1-file packet limit")

      stub_const("TaxReturns::PreparerPacket::MAX_DOCUMENTS", 60)
      stub_const("TaxReturns::PreparerPacket::BUILD_SECONDS", -1)
      get packet_path, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("taking too long", "Download the documents one at a time")
      expect(tax_audit_entries.last(2).map { |entry| [ entry.event_category, entry.outcome, entry.metadata["code"] ] })
        .to all(eq([ "export", "denied", "tax_preparer_packet_too_large" ]))
    end

    it "stops a single slow PDF parse at the time budget" do
      vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
      stub_const("TaxReturns::PreparerPacket::BUILD_SECONDS", 0.3)
      finished_sleep = false
      allow(CombinePDF).to receive(:parse).and_wrap_original do |original, *args, **kwargs|
        sleep 10
        finished_sleep = true
        original.call(*args, **kwargs)
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      get packet_path, headers: tax_sign_in(preparer)

      expect(finished_sleep).to be(false)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("taking too long")
    end

    it "still reports a slow parse as too long when the PDF library rescues StandardError around it" do
      vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
      stub_const("TaxReturns::PreparerPacket::BUILD_SECONDS", 0.3)
      swallowed = false
      # As CombinePDF's decrypt and inflate steps do: a rescue that would turn
      # a StandardError timeout into "couldn't be read" or carry on.
      allow(CombinePDF).to receive(:parse) do
        begin
          sleep 10
        rescue StandardError
          swallowed = true
        end
        raise CombinePDF::ParsingError, "damaged"
      end

      get packet_path, headers: tax_sign_in(preparer)

      expect(swallowed).to be(false)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("taking too long")
      expect(response.parsed_body.fetch("error")).not_to include("couldn't be read")
    end

    it "gives each vault read the time left in the budget, and stops a slow download there" do
      vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
      timeouts = []
      allow_any_instance_of(TaxDocumentStorage).to receive(:with_tempfile).and_wrap_original do |original, *args, **kwargs, &block|
        timeouts << kwargs[:read_timeout]
        original.call(*args, **kwargs, &block)
      end
      get packet_path, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:ok)
      expect(timeouts.size).to eq(1)
      expect(timeouts.first).to be_between(0, TaxReturns::PreparerPacket::BUILD_SECONDS).exclusive

      allow_any_instance_of(TaxDocumentStorage).to receive(:with_tempfile)
        .and_raise(TaxDocumentStorage::ReadTimedOut, "Tax storage read ran out of time")
      get packet_path, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_preparer_packet_too_large")
      expect(response.parsed_body.fetch("error")).to include("taking too long")
    end

    it "lets one packet build at a time and refuses another with a logged 429" do
      vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
      slots = TaxReturns::PreparerPacket::BUILD_SLOTS
      expect(TaxReturns::PreparerPacket::MAX_CONCURRENT_BUILDS).to eq(1)

      allow(slots).to receive(:try_acquire).and_return(false)
      expect(slots).not_to receive(:release)
      expect(TaxReturns::PreparerPacket).not_to receive(:new)
      get packet_path, headers: tax_sign_in(preparer)

      expect(response).to have_http_status(:too_many_requests)
      expect(response.headers["Retry-After"]).to eq("60")
      expect(response.parsed_body).to eq("error" => "Another packet is being made right now. Try again in a minute.",
        "code" => "tax_preparer_packet_busy")
      expect(tax_audit_entries.last).to have_attributes(event_category: "export", outcome: "denied", http_status: 429)
      expect(tax_audit_entries.last.metadata).to include("code" => "tax_preparer_packet_busy")
    end

    it "gives its build slot back after a packet, a refusal and an error" do
      vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
      slots = TaxReturns::PreparerPacket::BUILD_SLOTS

      get packet_path, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:ok)
      expect(slots.available_permits).to eq(1)

      stub_const("TaxReturns::PreparerPacket::MAX_PAGES", 0)
      get packet_path, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:unprocessable_content)
      expect(slots.available_permits).to eq(1)

      allow_any_instance_of(TaxReturns::PreparerPacket).to receive(:build).and_raise(TaxDocumentStorage::ConfigurationError)
      get packet_path, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:service_unavailable)
      expect(slots.available_permits).to eq(1)
    end

    it "refuses a return with more files than the cover can list" do
      3.times do |index|
        vault_document!("PK fake".b, category: "other", filename: "notes #{index}.docx", minutes: index,
          content_type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document")
      end
      stub_const("TaxReturns::PreparerPacket::MAX_COVER_ROWS", 2)

      get packet_path, headers: tax_sign_in(preparer)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("3 files, over the 2-file packet limit")
    end

    it "lists a photo whose header claims too many pixels, or isn't a JPEG, PNG or WebP, without decoding it" do
      vault_document!(png_bytes, category: "id", filename: "huge.png", content_type: "image/png")
      vault_document!(Vips::Image.black(4, 4).gifsave_buffer, category: "id", filename: "animated.png", content_type: "image/png", minutes: 1)
      vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf", minutes: 2)
      stub_const("TaxReturns::PreparerPacket::IMAGE_MAX_SOURCE_PIXELS", 500)
      expect(Vips::Image).not_to receive(:thumbnail_buffer)

      get packet_path, headers: tax_sign_in(preparer)

      expect(response).to have_http_status(:ok), response.body
      pages = packet_text(response.body)
      cover = pages.first.squish
      expect(cover).to include("huge.png", "The photo is too large to add (40 by 20 pixels)", "animated.png", "This image type can't go in a PDF")
      expect(pages.drop(1).map(&:squish)).to eq([ "W2" ])
    end
  end

  it "turns an EXIF-rotated JPEG and a WebP into upright pages" do
    rotated = Vips::Image.black(40, 20).add(128).cast(:uchar).mutate { |image| image.set_type!(GObject::GINT_TYPE, "orientation", 6) }
    vault_document!(rotated.jpegsave_buffer, category: "id", filename: "license.jpg", content_type: "image/jpeg")
    vault_document!(Vips::Image.black(30, 10).add(90).cast(:uchar).webpsave_buffer, category: "id", filename: "card.webp",
      content_type: "image/webp", minutes: 1)

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    reader = PDF::Reader.new(StringIO.new(response.body))
    sizes = reader.pages.drop(1).map do |page|
      image = page.xobjects.values.find { |object| object.hash[:Subtype] == :Image }
      [ image.hash[:Width], image.hash[:Height] ]
    end
    expect(sizes).to eq([ [ 20, 40 ], [ 30, 10 ] ])
  end

  it "lists encrypted, stack-overflowing, unmergeable, tampered and missing files as not included" do
    encrypted = Prawn::Document.new.tap { |pdf| pdf.text "LOCKED" }.tap { |pdf| pdf.encrypt_document(user_password: "x", owner_password: "y") }.render
    vault_document!(encrypted, category: "w2", filename: "locked.pdf")
    vault_document!(Prawn::Document.new(info: { Title: "STACKBOMB" }).tap { |pdf| pdf.text "S" }.render, category: "w2", filename: "deep.pdf", minutes: 1)
    vault_document!(Prawn::Document.new(info: { Title: "MERGEBOMB" }).tap { |pdf| pdf.text "M" }.render, category: "w2", filename: "merge.pdf", minutes: 2)
    tampered = vault_document!(pdf_with_pages("TAMPERED"), category: "w2", filename: "tampered.pdf", minutes: 3)
    missing = vault_document!(pdf_with_pages("MISSING"), category: "w2", filename: "missing.pdf", minutes: 4)
    vault_document!(pdf_with_pages("GOOD"), category: "w2", filename: "good.pdf", minutes: 5)
    File.binwrite(vault_path(tampered), pdf_with_pages("TAMPEREX"))
    File.delete(vault_path(missing))
    allow(CombinePDF).to receive(:parse).and_wrap_original do |original, bytes, *args, **kwargs|
      raise SystemStackError, "stack level too deep" if bytes.include?("feff0053005400410043004b".b)

      original.call(bytes, *args, **kwargs)
    end
    allow_any_instance_of(CombinePDF::PDF).to receive(:<<).and_wrap_original do |original, data|
      raise ArgumentError, "unmergeable" if data.is_a?(CombinePDF::PDF) && data.info[:Title].to_s.b.include?("M\x00E\x00R\x00G\x00E".b)

      original.call(data)
    end

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    pages = packet_text(response.body)
    cover = pages.first.squish
    expect(cover).to include("locked.pdf", "deep.pdf", "couldn't be read", "merge.pdf", "couldn't be added to the packet",
      "tampered.pdf", "no longer matches the upload", "missing.pdf", "The stored file couldn't be read")
    expect(pages.drop(1).map(&:squish)).to eq([ "GOOD" ])
    expect(outline(response.body).map { |item| [ item[:title], item[:page] ] }).to eq([ [ "Cover page", 0 ], [ "Wage statements (W-2, W-2GU): good.pdf", 1 ] ])
  end

  it "numbers documents after a multi-page cover and points each bookmark at its first page, in UTF-16 when needed" do
    40.times { |index| vault_document!(pdf_with_pages("DOC #{index}"), category: "other", filename: "receipt #{index}.pdf", minutes: index) }
    vault_document!(pdf_with_pages("CAFE ONE", "CAFE TWO"), category: "other", filename: "Café receipt.pdf", description: "Lunch", minutes: 50)

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok), response.body
    pages = packet_text(response.body)
    cover_pages = pages.index { |text| text.squish == "DOC 0" }
    expect(cover_pages).to be >= 2
    cover = pages.first(cover_pages).join("\n")
    expect(cover).to match(/^\s*#{cover_pages + 1}\s+Other documents\s+receipt 0\.pdf/)
    last_first = cover_pages + 41
    expect(cover).to match(/#{last_first}.#{last_first + 1}\s+Other documents\s+Café receipt\.pdf — Lunch/)

    items = outline(response.body)
    expect(items.size).to eq(42)
    expect(items[1]).to eq(title: "Other documents: receipt 0.pdf", page: cover_pages)
    expect(items.last).to eq(title: "Other documents: Café receipt.pdf — Lunch", page: last_first - 1)
    expect(pages[last_first - 1].squish).to eq("CAFE ONE")
  end

  describe "expected but not uploaded" do
    it "matches a 1099 by payer and type, and counts an infected upload as missing" do
      vault_document!(pdf_with_pages("DIV"), category: "1099", filename: "1099-DIV Sample Bank.pdf")
      vault_document!(pdf_with_pages("W2"), category: "w2", filename: "W-2 Sample Hotel.pdf", minutes: 1, scan_status: "infected")
      as_tax_staff(organization) do
        tax_return.income_sources.create!(organization: organization, source_type: "1099_int", payer_name: "Sample Bank")
        tax_return.income_sources.create!(organization: organization, source_type: "1099_div", payer_name: "Sample Bank")
        tax_return.income_sources.create!(organization: organization, source_type: "w2", payer_name: "Sample Hotel")
      end

      get packet_path, headers: tax_sign_in(preparer)

      cover = packet_text(response.body).first.squish
      expect(cover).to include("1099-INT from Sample Bank", "W-2 from Sample Hotel")
      expect(cover).not_to include("1099-DIV from Sample Bank")
    end

    it "matches typed uploads before an untyped one that names the payer, across every source in the group" do
      vault_document!(pdf_with_pages("INT"), category: "1099", filename: "1099-INT.pdf")
      vault_document!(pdf_with_pages("Bank"), category: "1099", filename: "1099 Sample Bank.pdf", minutes: 1)
      as_tax_staff(organization) do
        tax_return.income_sources.create!(organization: organization, source_type: "1099_int", payer_name: "Sample Bank")
        tax_return.income_sources.create!(organization: organization, source_type: "1099_div", payer_name: "Sample Bank")
      end

      get packet_path, headers: tax_sign_in(preparer)

      expect(response).to have_http_status(:ok)
      cover = packet_text(response.body).first.squish
      expect(cover).not_to include("1099-INT from Sample Bank", "1099-DIV from Sample Bank")
    end

    it "prefers a typed upload naming the payer, and still reports a source with nothing left for it" do
      vault_document!(pdf_with_pages("A"), category: "1099", filename: "1099-INT First Bank.pdf")
      vault_document!(pdf_with_pages("B"), category: "1099", filename: "1099-INT Second Bank.pdf", minutes: 1)
      as_tax_staff(organization) do
        tax_return.income_sources.create!(organization: organization, source_type: "1099_int", payer_name: "Second Bank")
        tax_return.income_sources.create!(organization: organization, source_type: "1099_int", payer_name: "First Bank")
        tax_return.income_sources.create!(organization: organization, source_type: "1099_div", payer_name: "First Bank")
      end

      get packet_path, headers: tax_sign_in(preparer)

      cover = packet_text(response.body).first.squish
      expect(cover).to include("1099-DIV from First Bank")
      expect(cover).not_to include("1099-INT from First Bank", "1099-INT from Second Bank")
    end
  end

  it "sends nothing, with a logged 409, when an included document is deleted while the packet is being made" do
    w2 = vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
    vault_document!(pdf_with_pages("ID"), category: "id", filename: "id.pdf", minutes: 1)
    allow_any_instance_of(TaxReturns::PreparerPacket).to receive(:build).and_wrap_original do |original, *args|
      result = original.call(*args)
      expect(result.included_document_ids).to contain_exactly(w2.id, anything)
      TenantScope.as_tax_system(reason: "Spec: another staff member deletes a document mid-build", actor: "spec") do
        TaxReturnDocument.where(id: w2.id).update_all(deleted_at: Time.current)
      end
      result
    end

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:conflict)
    expect(response.body).not_to include("%PDF")
    expect(response.parsed_body).to eq("error" => "A document was removed while the packet was being made. Try again.",
      "code" => "tax_preparer_packet_document_removed")
    exports = tax_audit_entries.select { |entry| entry.event_category == "export" }
    expect(exports.map(&:outcome)).to eq([ "denied" ])
    expect(exports.last).to have_attributes(http_status: 409)
    expect(exports.last.metadata).to include("code" => "tax_preparer_packet_document_removed")
    expect(TaxReturns::PreparerPacket::BUILD_SLOTS.available_permits).to eq(1)
  end

  it "answers 503 with an audited export error when document storage isn't configured" do
    vault_document!(pdf_with_pages("W2"), category: "w2", filename: "w2.pdf")
    allow(TaxDocumentStorage).to receive(:new).and_raise(TaxDocumentStorage::ConfigurationError, "no bucket")

    get packet_path, headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "tax_document_storage_unavailable")
    expect(tax_audit_entries.last).to have_attributes(event_category: "export", outcome: "error", http_status: 503)
  end
end
