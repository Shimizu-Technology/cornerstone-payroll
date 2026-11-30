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
      parity_workbooks.each { |label, bytes| expect(errors(bytes)).to be_empty, label }
    end

    it "never reads a workbook's parts through RubyZip's stream, which trusts local headers; DOCX still does" do
      expect_any_instance_of(Zip::Entry).not_to receive(:get_input_stream)
      expect(errors(sample_workbook_bytes)).to be_empty
      RSpec::Mocks.space.reset_all

      allow_any_instance_of(Zip::Entry).to receive(:get_input_stream).and_call_original
      expect(errors(office_zip(extension: "docx"), extension: "docx")).to be_empty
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
      escaped = with_crafted_part(bytes, "[Content_Types].xml") { |types| types.sub("</Types>", '<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProj&#x65;ct"/></Types>') }
      expect(errors(escaped)).to include("macros")

      twins = with_crafted_part(bytes, "xl/workbook.xml") { |workbook| workbook.sub('name="Notes"', 'name="TIPS"') }
      expect(errors(twins)).to include("could not be read as a supported file")
    end
  end
end
