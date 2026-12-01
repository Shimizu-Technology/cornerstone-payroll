# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientDocumentFileValidator do
  def errors(bytes, extension: "xlsx")
    ClientDocument.upload_validation_errors(portal_upload("synthetic.#{extension}", bytes)).join
  end

  it "rejects program extensions anywhere in Office packages" do
    %w[exe DLL com scr msi bat cmd ps1 sh py rb js jar].each do |extension|
      expect(errors(office_zip(extra: { "xl/payload.#{extension}" => "synthetic" }))).to include("programs"), extension
    end
  end

  it "rejects executable signatures under neutral names in XLSX and DOCX" do
    signatures = [ "MZprogram", "\x7FELFprogram", "#!/bin/sh\necho synthetic", "\xFE\xED\xFA\xCE", "\xCE\xFA\xED\xFE",
      "\xFE\xED\xFA\xCF", "\xCF\xFA\xED\xFE", "\xCA\xFE\xBA\xBE", "\xBE\xBA\xFE\xCA", "\xCA\xFE\xBA\xBF", "\xBF\xBA\xFE\xCA" ]
    signatures.each do |signature|
      %w[xlsx docx].each do |extension|
        expect(errors(office_zip(extension: extension, extra: { "custom/payload.dat" => signature.b }), extension: extension)).to include("programs"), signature.inspect
      end
    end
  end

  def relationship(type, mode: "External", target: "http://127.0.0.1/private")
    %(<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/#{type}" Target="#{target}" TargetMode="#{mode}"/></Relationships>)
  end

  it "rejects external resources, including in embedded packages" do
    %w[image oleObject externalLink attachedTemplate].each do |type|
      workbook = office_zip(extra: { "xl/_rels/workbook.xml.rels" => relationship(type) })
      expect(errors(workbook)).to include("external resources")
      expect(errors(office_zip(extension: "docx", extra: { "word/embeddings/chart.xlsx" => workbook }), extension: "docx")).to include("external resources")
    end
  end

  it "rejects online and network-share targets however they are written" do
    [ "https://example.com/template.dotm", "file://server/share/a.xlsx", "file:////server/share/a.xlsx",
      "\\\\server\\share\\a.xlsx", "//server/share/a.xlsx", "%5C%5Cserver%5Cshare%5Ca.xlsx", "mhtml:file://x" ].each do |target|
      workbook = office_zip(extra: { "xl/_rels/workbook.xml.rels" => relationship("attachedTemplate", target: target) })
      expect(errors(workbook)).to include("external resources"), target
    end
  end

  it "accepts workbook links and templates on the uploader's own disk" do
    [ "file:///C:\\Users\\mosa\\Templates\\Payroll.dotx", "C:\\Users\\mosa\\Desktop\\Hours.xlsx", "file://localhost/C:/x.xlsx",
      "/Users/mosa/Desktop/Hours.xlsx", "Hours%20Oct.xlsx", "../Timesheets/Hours.xlsx" ].each do |target|
      %w[externalLinkPath attachedTemplate].each do |type|
        workbook = office_zip(extra: { "xl/_rels/workbook.xml.rels" => relationship(type, target: target) })
        expect(errors(workbook)).to be_empty, "#{type} #{target}"
      end
    end
  end

  it "accepts ordinary hyperlinks and internal images" do
    expect(errors(office_zip(extension: "docx", extra: { "word/_rels/document.xml.rels" => relationship("hyperlink") }), extension: "docx")).to be_empty
    expect(errors(office_zip(extra: { "xl/_rels/workbook.xml.rels" => relationship("image", mode: "Internal", target: "media/image1.png") }))).to be_empty
  end

  describe "reading workbook parts through SafeXlsx" do
    it "accepts the workbooks it accepted before: Axlsx, LibreOffice, Python-written and MoSa's change workbooks" do
      workbooks = parity_workbooks
      # origin/main refused ZIP64 archive records before reading any part (validate_zip_directory!), and still does.
      expect(errors(workbooks.delete("ZIP64 archive records"))).to include("too many items")
      workbooks.each { |label, bytes| expect(errors(bytes)).to be_empty, label }
    end

    it "never reads a workbook's parts through RubyZip's stream, which trusts local headers" do
      expect_any_instance_of(Zip::Entry).not_to receive(:get_input_stream)
      expect(errors(sample_workbook_bytes)).to be_empty
    end

    def docx_stream_reads
      read = []
      allow_any_instance_of(Zip::Entry).to receive(:get_input_stream).and_wrap_original do |original, *args, &block|
        read << original.receiver.name
        original.call(*args, &block)
      end
      [ read, yield ]
    end

    it "reads each DOCX part through RubyZip's stream" do
      read, result = docx_stream_reads { errors(office_zip(extension: "docx"), extension: "docx") }
      expect(result).to be_empty
      expect(read).to eq([ "[Content_Types].xml", "_rels/.rels", "word/document.xml" ])
    end

    # Round 9 review of #720: origin/main checked one embedding before reading the next.
    it "checks each DOCX embedding before it reads the next entry" do
      embedded = { "word/embeddings/a.xlsx" => "not a workbook", "word/embeddings/b.xlsx" => office_zip }
      read, result = docx_stream_reads { errors(office_zip(extension: "docx", extra: embedded), extension: "docx") }
      expect(result).to include("does not match its file extension")
      expect(read).to include("word/embeddings/a.xlsx")
      expect(read).not_to include("word/embeddings/b.xlsx")
    end

    # Round 9 review of #720: a workbook list past its own 5 MiB cap is not a workbook past 100 MB.
    it "says which limit an oversized workbook list met" do
      padded = with_crafted_part(sample_workbook_bytes, "[Content_Types].xml") { |types| types.sub("</Types>", "#{' ' * (6 << 20)}</Types>") }
      expect(errors(padded)).to include(described_class::SECTION_TOO_LARGE)
      stub_const("ClientDocumentFileValidator::MAX_EXPANDED_BYTES", 1.megabyte)
      expect(errors(sample_workbook_bytes)).to be_empty
      expect(errors(with_crafted_parts(sample_workbook_bytes, [ { name: "xl/media/big.bin", content: "\0" * 2.megabytes } ]))).to include("expands to more than 100 MB")
    end

    it "checks each part's real bytes: shared or overrunning parts, headers that disagree, and understated sizes" do
      bytes = sample_workbook_bytes
      parts = parts_of(bytes).map { |name, content| { name: name, content: content } }
      unreadable = "could not be read as a supported file"

      shared = craft_zip(parts + [ { name: "xl/media/copy.bin", content: parts.first[:content], offset_of: parts.first[:name] } ])
      expect(errors(shared)).to include(unreadable)

      # A program behind a local header that claims the part is stored and short.
      hidden = craft_zip(parts + [ { name: "xl/media/a.bin", content: "MZ#{'x' * 2_000}", local: { method: 0, csize: 4, size: 4 } } ])
      expect(errors(hidden)).to include("embedded programs")

      # Declared as 1 byte; the shared budget, not the declaration, stops it.
      stub_const("ClientDocumentFileValidator::MAX_EXPANDED_BYTES", 1.megabyte)
      understated = craft_zip(parts + [ { name: "xl/media/b.bin", content: "\0" * 6.megabytes, local: { size: 1 }, central: { size: 1 } } ])
      expect(errors(understated)).to include("expands to more than 100 MB")
    end

    it "refuses macro content types however they are encoded, and workbooks Roo would misread" do
      bytes = sample_workbook_bytes
      escaped = with_crafted_part(bytes, "[Content_Types].xml") { |types| types.sub("</Types>", '<Default Extension="xml" ContentType="application/vnd.ms-office.vbaProj&#x65;ct"/></Types>') }
      expect(errors(escaped)).to include("macros")

      twins = with_crafted_part(bytes, "xl/workbook.xml") { |workbook| workbook.sub('name="Notes"', 'name="TIPS"') }
      expect(errors(twins)).to include("could not be read as a supported file")
    end

    # Round 4 review of #723: origin/main refused all of these; folders were
    # briefly skipped when SafeXlsx took over reading the parts.
    it "checks folder entries like files: names, macros, case twins, encryption and the entry count" do
      bytes = sample_workbook_bytes
      folders = ->(*names, **fields) { with_crafted_parts(bytes, names.map { |name| { name: name, content: "", method: 0, **fields } }) }
      refused = "could not be read as a supported file"

      expect(errors(folders.call("../evil/"))).to include(refused)
      expect(errors(folders.call("/etc/"))).to include(refused)
      expect(errors(folders.call("C:/evil/"))).to include(refused)
      # RubyZip reads a backslash as "/", so these arrive as the names above.
      [ "..\\evil\\", "\\etc\\", "C:\\evil\\" ].each { |name| expect(errors(folders.call(name))).to include(refused), name }
      expect(errors(folders.call("xl/vba/"))).to include("macros")
      expect(errors(folders.call("xl/macrosheets/"))).to include("macros")
      expect(errors(folders.call("foo/", "FOO/"))).to include(refused)
      expect(errors(folders.call("locked/", local: { flags: 1 }, central: { flags: 1 }))).to include("does not match its file extension")

      expect(errors(folders.call("xl/", "xl/worksheets/", "docProps/"))).to be_empty
      stub_const("ClientDocumentFileValidator::MAX_ZIP_ENTRIES", parts_of(bytes).size + 1)
      expect(errors(folders.call("a/", "b/"))).to include("too many items")
    end

    # Round 5 review of #720 and #723.
    it "refuses folders that hold bytes, attributes Roo would read differently, and ActiveX or dot-file macros" do
      bytes = sample_workbook_bytes
      refused = "could not be read as a supported file"
      # No part check ever read a folder's bytes, so a program could sit behind one.
      expect(errors(with_crafted_parts(bytes, [ { name: "hidden/", content: "MZ#{"\0" * 2_000}" } ]))).to include(refused)
      expect(errors(with_crafted_parts(bytes, [ { name: "hidden/", content: "", method: 0, central: { size: 150 << 20 } } ]))).to include(refused)

      prefixed = lambda do |part, tag, closing, element|
        with_crafted_part(bytes, part) { |xml| xml.sub("<#{tag} ", %(<#{tag} xmlns:x="urn:x" )).sub(closing, "#{element}#{closing}") }
      end
      expect(errors(prefixed.call("xl/worksheets/sheet1.xml", "worksheet", "</sheetData>", '<row r="4"><c x:r="A9999999"><v>1</v></c></row>'))).to include(refused)
      control = prefixed.call("xl/worksheets/_rels/sheet1.xml.rels", "Relationships", "</Relationships>",
        '<Relationship Id="rIdX" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/control" Target="../activeX/activeX1.xml"/>')
      expect(errors(control)).to include("macros")
      expect(errors(with_crafted_parts(sheetjs_export_bytes, [ { name: "xl/.bin", content: "x" } ]))).to include("macros")
    end

    it "accepts a SheetJS export, whose content types declare a macro type for an extension no part has" do
      expect(errors(sheetjs_export_bytes)).to be_empty
      expect(errors(with_crafted_parts(sheetjs_export_bytes, [ { name: "xl/printerSettings/printerSettings1.bin", content: "x" } ]))).to include("macros")
    end

    it "refuses a macro relationship in any relationships part, so the stored original carries none" do
      macro = %(<Relationship Id="rIdVba" Type="http://schemas.microsoft.com/office/2006/relationships/vbaProject" Target="vbaProject.bin"/></Relationships>)
      %w[xl/_rels/workbook.xml.rels xl/worksheets/_rels/sheet1.xml.rels _rels/.rels].each do |part|
        expect(errors(with_crafted_part(sample_workbook_bytes, part) { |rels| rels.sub("</Relationships>", macro) })).to include("macros"), part
      end
    end
  end
end
