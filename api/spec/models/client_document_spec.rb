# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientDocument, type: :model do
  describe ".upload_validation_errors" do
    it "sniffs bytes even when the declared MIME matches the extension" do
      file = portal_upload("notice.pdf", "MZ\x00program", "application/pdf")
      expect(described_class.upload_validation_errors(file).join).to include("does not match")
    end

    it "rejects a valid PDF under another extension or declared content type" do
      expect(described_class.upload_validation_errors(portal_upload("notice.jpg", "%PDF-1.4\n", "image/jpeg"))).not_to be_empty
      expect(described_class.upload_validation_errors(portal_upload("notice.pdf", "%PDF-1.4\n", "image/png"))).not_to be_empty
    end

    it "accepts byte-identified PDF, UTF-8 TXT, CSV and matching Office containers" do
      [ portal_upload("notice.pdf", "%PDF-1.4\n"), portal_upload("notes.txt", "Payroll notes\n", "text/plain"),
        portal_upload("hours.csv", "name,hours\nAva,40\n", "application/vnd.ms-excel"),
        portal_upload("hours.xlsx", office_zip), portal_upload("notes.docx", office_zip(extension: "docx")) ].each do |file|
        expect(described_class.upload_validation_errors(file)).to be_empty, file.original_filename
      end
    end

    it "rejects macros even when renamed as macro-free Office files" do
      %w[xlsm docm exe zip].each do |extension|
        expect(described_class.upload_validation_errors(portal_upload("bad.#{extension}", office_zip))).not_to be_empty
      end
      expect(described_class.upload_validation_errors(portal_upload("bad.xlsx", office_zip(extra: { "xl/vbaProject.bin" => "synthetic" }))).join).to include("macros")
    end

    it "accepts a real legacy XLS and rejects renamed OLE macros and Excel 4 macro streams" do
      require "spreadsheet"
      workbook = Spreadsheet::Workbook.new
      workbook.create_worksheet.row(0).concat([ "Employee", "Hours" ])
      stream = StringIO.new
      workbook.write(stream)
      expect(described_class.upload_validation_errors(portal_upload("hours.xls", stream.string, "application/vnd.ms-excel"))).to be_empty
      malicious = StringIO.new
      Ole::Storage.open(malicious) do |ole|
        ole.file.open("Workbook", "w") { |file| file.write([ 0x0809, 4, 0x0600, 0x0040 ].pack("vvvv")) }
      end
      expect(described_class.upload_validation_errors(portal_upload("macro.xls", malicious.string)).join).to include("macros")
    end

    it "rejects malformed, mismatched and unsupported Office containers" do
      expect(described_class.upload_validation_errors(portal_upload("bad.xlsx", office_zip(extension: "docx")))).not_to be_empty
      expect(described_class.upload_validation_errors(portal_upload("bad.doc", office_zip))).not_to be_empty
      expect(described_class.upload_validation_errors(portal_upload("bad.xlsx", "PK\x03\x04broken"))).not_to be_empty
    end

    it "rejects empty, oversized and binary text files" do
      expect(described_class.upload_validation_errors(portal_upload("empty.txt", "")).join).to include("empty")
      file = portal_upload("large.txt", "small")
      allow(file).to receive(:size).and_return(described_class::MAX_FILE_SIZE + 1)
      expect(described_class.upload_validation_errors(file).join).to include("25 MB")
      expect(described_class.upload_validation_errors(portal_upload("bad.csv", "a,b\x00\n"))).not_to be_empty
    end

    it "bounds ZIP entry count and expanded bytes before conversion" do
      stub_const("ClientDocumentFileValidator::MAX_ZIP_ENTRIES", 3)
      file = portal_upload("many.xlsx", office_zip(extra: { "extra" => "harmless" }))
      expect(described_class.upload_validation_errors(file).join).to include("too many items")
      stub_const("ClientDocumentFileValidator::MAX_ZIP_ENTRIES", 1_000)
      stub_const("ClientDocumentFileValidator::MAX_EXPANDED_BYTES", 2_048)
      file = portal_upload("bomb.xlsx", office_zip(extra: { "xl/data.xml" => "x" * 4_096 }))
      expect(described_class.upload_validation_errors(file).join).to include("expands")
    end
  end

  it "uses safe disposition filenames" do
    doc = build(:client_document, file_name: "../../folder\\evil\r\n\u202E.txt")
    expect(doc.download_filename).to eq("evil.txt")
  end

  it "retains message references on archival and prevents direct hard deletion" do
    doc = create(:client_document)
    thread = create(:client_portal_thread, company: doc.company)
    message = create(:client_portal_message, company: doc.company, client_portal_thread: thread, client_document: doc)
    expect(doc.archive_or_destroy!(actor: doc.uploaded_by)).to eq(:archived)
    expect(message.reload.client_document).to eq(doc)
    expect { doc.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
    expect do
      described_class.transaction(requires_new: true) { doc.delete }
    end.to raise_error(ActiveRecord::StatementInvalid, /Retained portal/)
    expect(ClientPortalThreadSerializer.new(current_user: doc.uploaded_by).message(message)[:document]).to include(title: doc.title, archived_at: doc.archived_at)
  end

  it "prevents company deletion from bypassing message retention before any cascade" do
    doc = create(:client_document)
    thread = create(:client_portal_thread, company: doc.company)
    message = create(:client_portal_message, company: doc.company, client_portal_thread: thread, client_document: doc)
    expect { doc.company.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
    expect(message.reload.client_document).to eq(doc)
    expect(doc.reload).to be_persisted
  end

  describe "immutable compliance evidence retention (#retain_as_evidence! and DB triggers)" do
    it "marks an active usable document as evidence_retained and blocks destroy!, archive_or_destroy!, and direct SQL bypasses" do
      doc = create(:client_document, scan_status: "clean")

      expect(doc.hard_retained_evidence?).to be(false)
      expect(doc.retain_as_evidence!).to eq(doc)
      expect(doc.reload.evidence_retained?).to be(true)
      expect(doc.hard_retained_evidence?).to be(true)
      expect(doc.retained_evidence?).to be(true)
      # Idempotent on repeat calls.
      expect(doc.retain_as_evidence!).to eq(doc)

      expect { doc.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
      expect { doc.archive_or_destroy!(actor: doc.uploaded_by) }
        .to raise_error(ClientDocument::RetainedEvidenceError, /retained compliance evidence/)
      expect(doc.reload.archived_at).to be_nil

      # Direct SQL DELETE is blocked by trigger.
      expect do
        described_class.transaction(requires_new: true) { doc.delete }
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)

      # Direct SQL archival is blocked by trigger.
      expect do
        described_class.transaction(requires_new: true) do
          described_class.where(id: doc.id).update_all(archived_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)

      # Direct SQL clearing of evidence_retained is blocked by trigger.
      expect do
        described_class.transaction(requires_new: true) do
          described_class.where(id: doc.id).update_all(evidence_retained: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence flag cannot be cleared/)
    end

    it "refuses to retain an already-archived or scan-blocked document and enforces both orderings with archive_or_destroy!" do
      # Ordering 1: retain_as_evidence! first -> archive_or_destroy! raises RetainedEvidenceError.
      doc_retained_first = create(:client_document, scan_status: "clean")
      doc_retained_first.retain_as_evidence!
      expect { doc_retained_first.archive_or_destroy!(actor: doc_retained_first.uploaded_by) }
        .to raise_error(ClientDocument::RetainedEvidenceError)
      expect(doc_retained_first.reload).to have_attributes(evidence_retained: true, archived_at: nil)

      # Ordering 2: archive_or_destroy! archives first -> retain_as_evidence! raises ClientDocumentScanner::Blocked.
      doc_archived_first = create(:client_document, scan_status: "clean")
      thread = create(:client_portal_thread, company: doc_archived_first.company)
      create(:client_portal_message, company: doc_archived_first.company, client_portal_thread: thread, client_document: doc_archived_first)
      expect(doc_archived_first.archive_or_destroy!(actor: doc_archived_first.uploaded_by)).to eq(:archived)

      expect { doc_archived_first.retain_as_evidence! }
        .to raise_error(ClientDocumentScanner::Blocked, /archived/)
      expect(doc_archived_first.reload.evidence_retained?).to be(false)

      # Direct SQL marking an archived document as evidence_retained is also rejected.
      expect do
        described_class.transaction(requires_new: true) do
          described_class.where(id: doc_archived_first.id).update_all(evidence_retained: true)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Archived files cannot be marked/)

      # Infected/blocked file cannot be retained as evidence.
      infected = create(:client_document, scan_status: "infected")
      expect { infected.retain_as_evidence! }.to raise_error(ClientDocumentScanner::Blocked)
      expect(infected.reload.evidence_retained?).to be(false)
    end

    it "protects an unflagged legacy client_document (evidence_retained: false) referenced by payroll_filing_events from archival" do
      company = create(:company)
      actor = create(:user, company: company, organization: company.organization, role: "org_admin")
      doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      filing = PayrollFilingRecord.create!(
        company: company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        status: "submitted",
        submitted_at: Time.current,
        confirmation_number: "W1-LEGACY",
        source_fingerprint: "e" * 64
      )
      PayrollFilingEvent.create!(
        payroll_filing_record: filing,
        company: company,
        recorded_by: actor,
        evidence_document: doc,
        event_type: "submitted",
        to_status: "submitted",
        occurred_at: Time.current,
        reference_number: "W1-LEGACY",
        preparer_name: actor.name,
        source_fingerprint: "e" * 64,
        idempotency_key: SecureRandom.uuid
      )

      expect(doc.reload.evidence_retained?).to be(false)
      expect(doc.hard_retained_evidence?).to be(true)

      expect { doc.archive_or_destroy!(actor: doc.uploaded_by) }
        .to raise_error(ClientDocument::RetainedEvidenceError, /retained compliance evidence/)
      expect(doc.reload.archived_at).to be_nil

      expect do
        described_class.transaction(requires_new: true) do
          described_class.where(id: doc.id).update_all(archived_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)
      expect(doc.reload.archived_at).to be_nil
    end

    it "protects a client_document referenced by payroll_filing_records.external_original_document_id from archival and deletion" do
      company = create(:company)
      actor = create(:user, company: company, organization: company.organization, role: "org_admin")
      doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
      PayrollFilingRecord.create!(
        company: company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: {
          provider_label: "Prior Provider",
          confirmation_number: "PRIOR-W1",
          original_filed_on: "2026-07-15"
        },
        external_original_document: doc,
        status: "submitted",
        submitted_at: Time.current,
        confirmation_number: "W1-AMEND-EXT",
        source_fingerprint: "d" * 64
      )

      expect(doc.reload.evidence_retained?).to be(false)
      expect(doc.hard_retained_evidence?).to be(true)

      expect { doc.archive_or_destroy!(actor: actor) }
        .to raise_error(ClientDocument::RetainedEvidenceError, /retained compliance evidence/)

      expect do
        described_class.transaction(requires_new: true) do
          described_class.where(id: doc.id).update_all(archived_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)

      expect do
        described_class.transaction(requires_new: true) do
          described_class.where(id: doc.id).delete_all
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)

      # Linking an already-archived document as external_original_document_id is rejected at model and DB layers
      archived_doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean", archived_at: 1.hour.ago, archived_by: actor)
      archived_ref = PayrollFilingRecord.new(
        company: company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 4,
        filing_kind: "amendment",
        sequence_number: 1,
        lineage_preserved: true,
        external_original_reference: {
          provider_label: "Prior Provider",
          confirmation_number: "PRIOR-W1-Q4",
          original_filed_on: "2026-10-15"
        },
        external_original_document: archived_doc,
        status: "submitted",
        submitted_at: Time.current,
        confirmation_number: "W1-AMEND-ARCHIVED",
        source_fingerprint: "e" * 64
      )
      expect(archived_ref).not_to be_valid
      expect(archived_ref.errors[:external_original_document]).to include("must be active and unarchived")

      expect do
        described_class.transaction(requires_new: true) do
          PayrollFilingRecord.connection.execute(
            ApplicationRecord.sanitize_sql_array([
              "INSERT INTO payroll_filing_records (company_id, filing_type, tax_year, quarter, agency, filing_kind, sequence_number, amendment_track, lineage_preserved, external_original_reference, external_original_document_id, status, submitted_at, confirmation_number, source_fingerprint, source_snapshot, created_at, updated_at) VALUES (?, 'w1', 2026, 4, '', 'amendment', 1, '', true, '{\"provider_label\":\"Prior Provider\",\"confirmation_number\":\"PRIOR-W1-Q4\",\"original_filed_on\":\"2026-10-15\"}', ?, 'submitted', NOW(), 'W1-AMEND-ARCHIVED-SQL', ?, '{}', NOW(), NOW())",
              company.id,
              archived_doc.id,
              "e" * 64
            ])
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /External original evidence document must be active and unarchived/)
    end
  end

  describe "forced-RLS payroll_app trigger enforcement for legacy filing evidence", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    it "blocks direct SQL archival of an unflagged legacy document referenced by payroll_filing_events under payroll_app (NOBYPASSRLS)" do
      company = create(:company)
      actor = create(:user, company: company, organization: company.organization, role: "org_admin")
      doc = nil
      TenantScope.with_company(company.id) do
        doc = create(:client_document, company: company, uploaded_by: actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean")
        filing = PayrollFilingRecord.create!(
          company: company,
          filing_type: "w1",
          tax_year: 2026,
          quarter: 2,
          status: "submitted",
          submitted_at: Time.current,
          confirmation_number: "W1-RLS",
          source_fingerprint: "f" * 64
        )
        PayrollFilingEvent.create!(
          payroll_filing_record: filing,
          company: company,
          recorded_by: actor,
          evidence_document: doc,
          event_type: "submitted",
          to_status: "submitted",
          occurred_at: Time.current,
          reference_number: "W1-RLS",
          preparer_name: actor.name,
          source_fingerprint: "f" * 64,
          idempotency_key: SecureRandom.uuid
        )
      end

      enforce_as_runtime_role!
      expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

      TenantScope.with_company(company.id) do
        expect(doc.reload.evidence_retained?).to be(false)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute(
              ApplicationRecord.sanitize_sql_array([
                "UPDATE client_documents SET archived_at = NOW() WHERE id = ?",
                doc.id
              ])
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)
        expect(doc.reload.archived_at).to be_nil
      end
    end
  end
end

RSpec.describe "Payroll export compatibility" do
  def errors(name, bytes, mime = "application/octet-stream")
    ClientDocument.upload_validation_errors(portal_upload(name, bytes, mime))
  end

  it "accepts Windows-1252 CSV with Chamorro names" do
    expect(errors("hours.csv", "Name,Hours\nPeña Åda,40\n".encode("Windows-1252"))).to be_empty
  end

  it "accepts BOM-marked UTF-16LE CSV from Excel Unicode Text" do
    expect(errors("hours.csv", "\xFF\xFE".b + "Name\tHours\nPeña,40\n".encode("UTF-16LE").b)).to be_empty
  end

  it "accepts Windows-1252 TXT" do
    expect(errors("notes.txt", "Peña Åda\n".encode("Windows-1252"))).to be_empty
  end

  it "accepts POS CSV with a stray quote" do
    expect(errors("sales.csv", "Item,Count\n12 inch 5\" pizza,2\n")).to be_empty
  end

  %w[application/csv text/x-csv].each do |mime|
    it("accepts CSV declared as #{mime}") { expect(errors("hours.csv", "Name,Hours\nPeña,40\n", mime)).to be_empty }
  end

  it "allows a DOCX with a native chart's embedded workbook" do
    expect(errors("chart.docx", office_zip(extension: "docx", extra: { "word/embeddings/Microsoft_Excel_Worksheet.xlsx" => office_zip }))).to be_empty
  end

  it "rejects embedded OLE, executable and unknown binaries" do
    %w[oleObject1.bin program.exe unknown.bin].each do |name|
      expect(errors("chart.docx", office_zip(extension: "docx", extra: { "word/embeddings/#{name}" => "binary" }))).not_to be_empty
    end
  end

  it "rejects a macro workbook inside an embedded OOXML package" do
    macro = office_zip(extra: { "xl/vbaProject.bin" => "macro" })
    expect(errors("chart.docx", office_zip(extension: "docx", extra: { "word/embeddings/chart.xlsx" => macro }))).not_to be_empty
  end

  it "rejects an embedded macro declared through a Default content type under a neutral filename" do
    types = '<Types><Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/></Types>'
    workbook = office_zip(extra: { "[Content_Types].xml" => types, "xl/project.bin" => "binary" })
    expect(errors("chart.docx", office_zip(extension: "docx", extra: { "word/embeddings/chart.xlsx" => workbook }))).not_to be_empty
  end

  it "bounds embedding recursion and aggregate expansion" do
    nested = office_zip
    5.times { nested = office_zip(extra: { "xl/embeddings/child.xlsx" => nested }) }
    expect(errors("nested.xlsx", nested)).not_to be_empty
    stub_const("ClientDocumentFileValidator::MAX_EXPANDED_BYTES", 8_000)
    inner = office_zip(extra: { "xl/data.xml" => "x" * 5_000 })
    outer = office_zip(extra: { "xl/embeddings/a.xlsx" => inner, "xl/embeddings/b.xlsx" => inner })
    expect(errors("nested.xlsx", outer).join).to include("expands")
  end

  it "allows small ZIP padding but rejects large padding or an appended program" do
    expect(errors("hours.xlsx", office_zip + "\x00" * 128)).to be_empty
    expect(errors("hours.xlsx", office_zip + "\x00" * 4_097)).not_to be_empty
    expect(errors("hours.xlsx", office_zip + "MZprogram")).not_to be_empty
  end

  it "explains HTML and text disguised as XLS" do
    [ "<html><table><tr><td>Hours</td></tr></table></html>", "Name\tHours\nPeña\t40\n" ].each do |bytes|
      expect(errors("export.xls", bytes).join).to include("This file is a web page or text file named .xls. Please export as .xlsx, .csv or PDF.")
    end
  end

  it "still rejects binary and control characters in every accepted encoding" do
    [ "a,b\x00\n".b, "Peña\u0001".encode("Windows-1252"), "Peña\u007f".encode("UTF-16LE").b.prepend("\xFF\xFE".b), "MZ\x00program".b ].each do |bytes|
      expect(errors("bad.csv", bytes)).not_to be_empty
    end
  end
end
