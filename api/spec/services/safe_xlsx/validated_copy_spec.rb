# frozen_string_literal: true

require "rails_helper"

RSpec.describe SafeXlsx::ValidatedCopy do
  def workbook_bytes(**options) = sample_workbook_bytes(**options)

  def open_copy(bytes, **options, &block)
    with_workbook_file(bytes) { |path| described_class.open(path, **options, &block) }
  end

  def copy_names(bytes, **options)
    open_copy(bytes, **options) { |copy| Zip::File.open(copy.path) { |zip| zip.entries.map(&:name).sort } }
  end

  # Known sizes keep RubyZip from writing ZIP64 sizes, so understate can patch them.
  def rewrite(bytes, extra: {})
    Zip::OutputStream.write_buffer do |out|
      put = lambda do |name, content|
        out.put_next_entry(Zip::Entry.new("", name, size: content.bytesize))
        out.write(content)
      end
      Zip::InputStream.open(StringIO.new(bytes)) do |input|
        while (entry = input.get_next_entry)
          content = input.read
          content = yield(entry.name, content) if block_given?
          put.call(entry.name, content) unless content.nil?
        end
      end
      extra.each { |name, content| put.call(name, content) }
    end.string
  end

  def refusal(bytes, **options)
    open_copy(bytes, **options) { nil }
    nil
  rescue described_class::Invalid => error
    error
  end

  it "copies only the parts Roo reads values from, under fixed names, and describes each worksheet" do
    sheets = nil
    names = open_copy(workbook_bytes) do |copy|
      sheets = copy.sheets
      Zip::File.open(copy.path) { |zip| zip.entries.map(&:name).sort }
    end

    expect(names).to eq([ "[Content_Types].xml", "_rels/.rels", "xl/_rels/workbook.xml.rels", "xl/sharedStrings.xml", "xl/styles.xml",
      "xl/workbook.xml", "xl/worksheets/sheet1.xml", "xl/worksheets/sheet2.xml" ])
    expect(sheets.map(&:to_h)).to eq([
      { name: "Tips", part: "xl/worksheets/sheet1.xml", source: "xl/worksheets/sheet1.xml", rows: 3, columns: 5, formulas: true },
      { name: "Notes", part: "xl/worksheets/sheet2.xml", source: "xl/worksheets/sheet2.xml", rows: 1, columns: 2, formulas: false }
    ])
  end

  it "reads the same cells from the copy as Roo reads from an Axlsx workbook, with 1900 and 1904 dates" do
    { "Axlsx" => workbook_bytes, "Axlsx, 1904 dates" => workbook_bytes(date1904: true) }.each do |label, bytes|
      original = original_snapshot(bytes)
      expect(original.values.flatten(1)).not_to be_empty, label
      expect(copy_snapshot(bytes)).to eq(original), label
    end
    expect(open_copy(workbook_bytes(date1904: true), &:date1904)).to be(true)
    expect(open_copy(workbook_bytes, &:date1904)).to be(false)
  end

  it "reads the same cells from the copy as Roo reads from the workbook, however another tool wrote it" do
    variants = {}
    variants["LibreOffice, real formula results"] = libreoffice_resave(workbook_bytes)
    variants["Python data descriptors"] = python_rewrite(workbook_bytes, "descriptor")
    variants["Python ZIP64 local headers"] = python_rewrite(workbook_bytes, "zip64")
    variants["ZIP64 archive records"] = zip64_archive(workbook_bytes)

    variants.compact.each do |label, bytes|
      original = original_snapshot(bytes)
      expect(original.values.flatten(1)).not_to be_empty, label
      expect(copy_snapshot(bytes)).to eq(original), label
    end
    resaved = variants["LibreOffice, real formula results"]
    expect(original_snapshot(resaved).fetch("Tips").find { |cell| cell.first(2) == [ 2, 5 ] }).to include(:formula, "2469", "B2*2") if resaved
  end

  it "opens Roo with hyperlinks off, unpacking into its own directory, and removes everything afterwards" do
    made = []
    allow(Dir).to receive(:mktmpdir).and_wrap_original do |original, *args, &block|
      next original.call(*args).tap { |dir| made << dir } unless block

      original.call(*args) do |dir|
        made << dir
        block.call(dir)
      end
    end
    expect(Roo::Excelx).to receive(:new).twice.and_wrap_original do |original, path, options|
      expect(options).to include(no_hyperlinks: true, tmpdir_root: File.dirname(path))
      original.call(path, options)
    end

    with_workbook_file(workbook_bytes) do |path|
      expect(described_class.open_roo(path) { |xlsx, _copy| xlsx.sheet("Tips").cell(2, 1) }).to eq("Avery Sample")
      expect { described_class.open_roo(path) { raise "caller failed" } }.to raise_error("caller failed")
    end
    owned = made.reject { |dir| File.basename(dir).start_with?("safe-xlsx-spec") }
    expect(owned.size).to be >= 4
    expect(owned.select { |dir| File.exist?(dir) }).to be_empty
  end

  it "takes each caller's limits" do
    bytes = workbook_bytes
    expect(refusal(bytes, max_rows: 2)).to have_attributes(reason: :too_many_rows, message: "Workbook sheet Tips exceeds the maximum supported 2 rows.")
    expect(refusal(bytes, max_columns: 4)).to have_attributes(reason: :too_many_columns, message: "Workbook sheet Tips exceeds the maximum supported 4 columns.")
    expect(refusal(bytes, max_parts: 5)).to have_attributes(reason: :too_many_parts)
    expect(refusal(bytes, max_total_bytes: 1_000)).to have_attributes(reason: :too_large)
    expect(refusal(bytes, max_part_bytes: 500)).to have_attributes(reason: :too_large, message: /\AWorkbook entry .+ exceeds the maximum supported uncompressed size\.\z/)
    expect(refusal(bytes)).to be_nil
  end

  # Round 9 review of #720: a sheet the caller never reads can't refuse the workbook.
  it "applies max_rows only to the sheets row_limit_sheets names, and Excel's grid to the rest" do
    bytes = workbook_bytes
    expect(refusal(bytes, max_rows: 2, row_limit_sheets: [ "Notes" ])).to be_nil
    expect(refusal(bytes, max_rows: 2, row_limit_sheets: [ "Tips" ])).to have_attributes(reason: :too_many_rows, message: "Workbook sheet Tips exceeds the maximum supported 2 rows.")
    far = rewrite(bytes) { |name, xml| name == "xl/worksheets/sheet1.xml" ? xml.sub("</sheetData>", '<row r="1048577"><c r="A1048577"><v>1</v></c></row></sheetData>') : xml }
    expect(refusal(far, max_rows: 2, row_limit_sheets: [ "Notes" ])).to have_attributes(reason: :too_many_rows, message: "Workbook sheet Tips exceeds the maximum supported 1048576 rows.")
  end

  it "applies the limits and counts to a worksheet after rewrite_worksheet changes it" do
    bytes = workbook_bytes
    add_rows = ->(xml) { xml.sub("</sheetData>", %(<row r="4"><c r="A4"><v>1</v></c></row><row r="5"><c r="F5"><v>2</v></c></row></sheetData>)) }
    expect(refusal(bytes, rewrite_worksheet: add_rows, max_rows: 4)).to have_attributes(reason: :too_many_rows)
    expect(refusal(bytes, rewrite_worksheet: add_rows, max_columns: 5)).to have_attributes(reason: :too_many_columns)
    expect(refusal(bytes, rewrite_worksheet: ->(xml) { xml.sub("<sheetData>", "<!DOCTYPE x><sheetData>") })).to be_present

    tips = open_copy(bytes, rewrite_worksheet: add_rows) { |copy| copy.sheet("Tips") }
    expect(tips.to_h).to include(rows: 5, columns: 6, formulas: true)
  end

  # Round 9 review of #720: the size limits apply to the XML the copy holds,
  # without crediting the input budget for it.
  it "applies the part and archive size limits to a rewritten worksheet" do
    bytes = workbook_bytes
    pad = ->(xml) { xml.sub("</worksheet>", "<extLst>#{'<ext uri="x"/>' * 20_000}</extLst></worksheet>") }
    expect(refusal(bytes, rewrite_worksheet: pad)).to be_nil
    expect(refusal(bytes, rewrite_worksheet: pad, max_part_bytes: 100_000))
      .to have_attributes(reason: :too_large, message: "Workbook entry xl/worksheets/sheet1.xml exceeds the maximum supported uncompressed size.")
    total = parts_of(bytes).sum { |_name, content| content.bytesize }
    expect(refusal(bytes, max_total_bytes: total)).to be_nil
    expect(refusal(bytes, rewrite_worksheet: pad, max_total_bytes: total))
      .to have_attributes(reason: :too_large, message: "Workbook exceeds the maximum supported uncompressed size.")
  end

  it "follows the workbook's own relationships to shared strings, styles and worksheets, in Strict files too" do
    moved = rewrite(workbook_bytes) do |name, content|
      case name
      when "xl/sharedStrings.xml" then nil
      when "xl/_rels/workbook.xml.rels"
        content.gsub("http://schemas.openxmlformats.org/officeDocument/2006/relationships/", "http://purl.oclc.org/ooxml/officeDocument/relationships/")
          .sub('Target="sharedStrings.xml"', 'Target="/xl/strings/shared.xml"')
      else content
      end
    end
    shared = nil
    Zip::File.open_buffer(StringIO.new(workbook_bytes)) { |zip| shared = zip.read("xl/sharedStrings.xml") }
    moved = rewrite(moved, extra: { "xl/strings/shared.xml" => shared })

    expect(copy_snapshot(moved)).to eq(original_snapshot(workbook_bytes))
  end

  it "refuses what it can't copy safely, by reason" do
    bytes = workbook_bytes
    sheet = ->(content) { rewrite(bytes) { |name, xml| name == "xl/worksheets/sheet1.xml" ? content.call(xml) : xml } }

    expect(refusal("not a zip".b)).to have_attributes(reason: :damaged)
    expect(refusal(rewrite(bytes) { |name, xml| xml unless name == "xl/workbook.xml" })).to have_attributes(reason: :damaged)
    expect(refusal(rewrite(bytes, extra: { "xl/vbaProject.bin" => "x" }))).to have_attributes(reason: :macros)
    expect(refusal(rewrite(bytes, extra: { "XL/STYLES.XML" => "<styleSheet/>" }))).to have_attributes(reason: :damaged)
    expect(refusal(sheet.call(->(xml) { xml.sub("<sheetData>", "<sheetData><row>") }))).to have_attributes(reason: :invalid_xml)
    expect(refusal(sheet.call(->(xml) { xml.sub("?>", "?><!DOCTYPE worksheet>") }))).to have_attributes(reason: :invalid_xml)
    expect(refusal(sheet.call(->(xml) { xml.sub("</sheetData>", '<row r="2"><c r="A1B"><v>1</v></c></row></sheetData>') }))).to have_attributes(reason: :damaged)
    expect(refusal(rewrite(bytes) { |name, xml| name == "xl/workbook.xml" ? xml.sub('name="Notes"', 'name="TIPS"') : xml }))
      .to have_attributes(reason: :duplicate_sheet_names, message: "Workbook has more than one sheet named TIPS.")
  end

  # Round 4 review of #720.
  it "bounds every row and every cell with a reference wherever it sits, so a nested row can't hide a far cell" do
    sheet = ->(rows) { rewrite(workbook_bytes) { |name, xml| name == "xl/worksheets/sheet1.xml" ? xml.sub("</sheetData>", "#{rows}</sheetData>") : xml } }

    # The nested <row/> used to take over the row context, so the next cell was never counted.
    hidden = sheet.call('<row r="4"><c r="A4"><extLst><row/></extLst></c><c r="B99999999"><v>1</v></c></row>')
    expect(refusal(hidden)).to have_attributes(reason: :too_many_rows, message: "Workbook sheet Tips exceeds the maximum supported 1048576 rows.")
    expect(refusal(sheet.call('<row r="4"><c r="A4"><extLst><row></row></extLst></c><c r="XFE4"><v>1</v></c></row>'))).to have_attributes(reason: :too_many_columns)
    expect(refusal(sheet.call('<row r="4"><c r="A4"><extLst><row r="99999999"/></extLst></c></row>'))).to have_attributes(reason: :too_many_rows)
    expect(refusal(sheet.call('<row r="4"><c r="A4"><extLst><x><c r="A99999999"/></x></extLst></c></row>'))).to have_attributes(reason: :too_many_rows)
    expect(refusal(sheet.call('<extLst><c r="XFE1"/></extLst>'))).to have_attributes(reason: :too_many_columns)

    # Cells without a reference are still placed across their own row only.
    positional = sheet.call(%(<row r="4"/><row r="5"><c><v>1</v></c><c><extLst><row/></extLst></c>#{'<c><v>3</v></c>' * 4}</row>))
    expect(refusal(positional, max_columns: 6)).to be_nil
    expect(refusal(positional, max_columns: 5)).to have_attributes(reason: :too_many_columns)
  end

  # Sets a part's uncompressed size in its local and central headers.
  def understate(bytes, part, size)
    patched = bytes.b
    { "PK\x03\x04".b => [ 22, 26, 30 ], "PK\x01\x02".b => [ 24, 28, 46 ] }.each do |signature, (size_at, name_length_at, name_at)|
      offset = 0
      while (offset = patched.index(signature, offset))
        name_length = patched.byteslice(offset + name_length_at, 2).unpack1("v")
        patched[offset + size_at, 4] = [ size ].pack("V") if patched.byteslice(offset + name_at, name_length) == part
        offset += 4
      end
    end
    patched
  end

  it "stops reading a workbook list at its cap as it inflates, whatever size the zip declares" do
    padded = rewrite(workbook_bytes) { |name, xml| name == "xl/workbook.xml" ? xml + (" " * (15 << 20)) : xml }
    understated = understate(padded, "xl/workbook.xml", 100)
    Zip::File.open_buffer(StringIO.new(understated)) { |zip| expect(zip.find_entry("xl/workbook.xml").size).to eq(100) }
    inflated = 0
    allow_any_instance_of(Zlib::Inflate).to receive(:inflate).and_wrap_original do |original, *args, &block|
      original.call(*args) do |chunk|
        inflated += chunk.bytesize
        block.call(chunk)
      end
    end

    expect(refusal(understated)).to have_attributes(reason: :structure_too_large, message: "Workbook entry xl/workbook.xml exceeds the maximum supported uncompressed size.")
    expect(inflated).to be < described_class::MAX_STRUCTURE_PART_BYTES + (1100 * 1024)
  end

  it "reads a SheetJS export, whose content types declare a macro type for an extension no part has" do
    bytes = sheetjs_export_bytes
    types = nil
    Zip::File.open_buffer(StringIO.new(bytes)) { |zip| types = zip.read("[Content_Types].xml") }
    expect(types).to include('<Default Extension="bin" ContentType="application/vnd.ms-excel.sheet.binary.macroEnabled.main"/>')

    original = original_snapshot(bytes)
    expect(original.fetch("TIPS - BOH")).to include([ 5, 6, :float, "125.5", "125.5", "General", "" ])
    expect(copy_snapshot(bytes)).to eq(original)
    expect(copy_snapshot(with_sheetjs_content_types(workbook_bytes))).to eq(original_snapshot(workbook_bytes))
  end

  it "applies a macro Default to the parts with its extension and refuses every macro Override" do
    bytes = sheetjs_export_bytes
    types = ->(change) { rewrite(bytes) { |name, xml| name == "[Content_Types].xml" ? change.call(xml) : xml } }

    expect(refusal(rewrite(bytes, extra: { "xl/printerSettings/printerSettings1.bin" => "x" }))).to have_attributes(reason: :macros)
    expect(refusal(rewrite(bytes, extra: { "xl/media/image1.BIN" => "x" }))).to have_attributes(reason: :macros)
    upper = types.call(->(xml) { xml.sub('Extension="bin"', 'Extension="XML"') })
    expect(refusal(upper)).to have_attributes(reason: :macros)
    override = types.call(->(xml) { xml.sub("</Types>", '<Override PartName="/xl/unused.xml" ContentType="application/vnd.ms-excel.sheet.macroEnabled.main+xml"/></Types>') })
    expect(refusal(override)).to have_attributes(reason: :macros)
    expect(refusal(rewrite(bytes, extra: { "xl/vbaProject.bin" => "x" }))).to have_attributes(reason: :macros)
    expect(refusal(rewrite(bytes, extra: { "xl/macrosheets/sheet1.xml" => "<xm/>" }))).to have_attributes(reason: :macros)
  end

  it "refuses a relationship to a macro, macro sheet or ActiveX part in any relationships part" do
    bytes = workbook_bytes
    relate = lambda do |part, type, target = "x.xml"|
      rewrite(bytes) do |name, xml|
        name == part ? xml.sub("</Relationships>", %(<Relationship Id="rIdMacro" Type="#{type}" Target="#{target}"/></Relationships>)) : xml
      end
    end
    microsoft = "http://schemas.microsoft.com/office/2006/relationships"

    expect(refusal(relate.call("xl/_rels/workbook.xml.rels", "#{microsoft}/vbaProject"))).to have_attributes(reason: :macros)
    expect(refusal(relate.call("xl/_rels/workbook.xml.rels", "#{microsoft}/vba&#80;roject"))).to have_attributes(reason: :macros)
    expect(refusal(relate.call("xl/worksheets/_rels/sheet1.xml.rels", "#{microsoft}/xlMacrosheet"))).to have_attributes(reason: :macros)
    expect(refusal(relate.call("xl/worksheets/_rels/sheet1.xml.rels", "#{microsoft}/xlIntlMacrosheet"))).to have_attributes(reason: :macros)
    expect(refusal(relate.call("_rels/.rels", "#{microsoft}/activeXControlBinary"))).to have_attributes(reason: :macros)
    expect(refusal(relate.call("_rels/.rels", "#{microsoft}/other", "xl/vbaProject.bin"))).to have_attributes(reason: :macros)
    expect(refusal(relate.call("xl/worksheets/_rels/sheet1.xml.rels", "#{microsoft}/other"))).to be_nil
  end

  # Round 5 review of #720 and #723.
  describe "attributes Roo would read differently" do
    def change(bytes, part, &edit)
      with_crafted_part(bytes, part, &edit)
    end

    def sheet_with(rows, bytes = workbook_bytes)
      change(bytes, "xl/worksheets/sheet1.xml") do |xml|
        xml.sub("<worksheet ", '<worksheet xmlns:x="urn:x" ').sub("</sheetData>", "#{rows}</sheetData>")
      end
    end

    it "refuses a row or cell reference that is prefixed or repeated, so it can't slip past the row and column limits" do
      # The reader's attribute("r") ignored x:r, which Roo reads as r once it drops prefixes.
      expect(refusal(sheet_with('<row r="4"><c x:r="A9999999"><v>1</v></c></row>'))).to have_attributes(reason: :damaged)
      expect(refusal(sheet_with('<row r="4"><c x:r="XFE4" r="A4"><v>1</v></c></row>'))).to have_attributes(reason: :damaged)
      expect(refusal(sheet_with('<row r="4"><c r="A4" x:r="A9999999"><v>1</v></c></row>'))).to have_attributes(reason: :damaged)
      expect(refusal(sheet_with('<row x:r="9999999"><c><v>1</v></c></row>'))).to have_attributes(reason: :damaged)
      # Twice by the same name is not XML at all.
      expect(refusal(sheet_with('<row r="4"><c r="A4" r="A9999999"><v>1</v></c></row>'))).to have_attributes(reason: :invalid_xml)
      # Other prefixed attributes, as Excel writes them, are fine.
      expect(refusal(sheet_with('<row r="4" x:dyDescent="0.25"><c r="A4"><v>1</v></c></row>'))).to be_nil
    end

    it "refuses a content type whose ContentType, Extension or PartName is prefixed or repeated, so a macro type can't hide behind it" do
      bytes = workbook_bytes
      types = ->(element) { change(bytes, "[Content_Types].xml") { |xml| xml.sub("<Types ", '<Types xmlns:x="urn:x" ').sub("</Types>", "#{element}</Types>") } }
      macro = "application/vnd.ms-excel.sheet.macroEnabled.main+xml"

      # attribute_hash kept the last value by local name.
      expect(refusal(types.call(%(<Default Extension="xml" ContentType="#{macro}" x:ContentType="application/xml"/>)))).to have_attributes(reason: :damaged)
      expect(refusal(types.call(%(<Default Extension="xml" x:Extension="unused" ContentType="#{macro}"/>)))).to have_attributes(reason: :damaged)
      expect(refusal(types.call(%(<Override PartName="/xl/workbook.xml" ContentType="#{macro}" x:ContentType="application/xml"/>)))).to have_attributes(reason: :damaged)
      expect(refusal(types.call(%(<Override x:PartName="/xl/vbaProject.bin" PartName="/xl/unused.xml" ContentType="application/xml"/>)))).to have_attributes(reason: :damaged)
      expect(refusal(types.call(%(<Default Extension="unused" ContentType="application/xml" x:note="#{macro}"/>)))).to have_attributes(reason: :macros)
      expect(refusal(types.call(%(<Default Extension="unused" ContentType="application/xml" x:note="plain"/>)))).to be_nil
    end

    it "refuses a relationship whose Type or Target is prefixed or repeated, and every ActiveX or macro target however it is written" do
      bytes = workbook_bytes
      sheet_rels = "xl/worksheets/_rels/sheet1.xml.rels"
      relate = lambda do |attributes, part = sheet_rels|
        change(bytes, part) do |xml|
          xml.sub("<Relationships ", '<Relationships xmlns:x="urn:x" ').sub("</Relationships>", %(<Relationship Id="rIdNew" #{attributes}/></Relationships>))
        end
      end
      microsoft = "http://schemas.microsoft.com/office/2006/relationships"
      official = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

      expect(refusal(relate.call(%(x:Type="#{microsoft}/vbaProject" Type="#{official}/image" Target="../media/a.png")))).to have_attributes(reason: :damaged)
      expect(refusal(relate.call(%(Type="#{official}/image" x:Target="../vbaProject.bin" Target="../media/a.png")))).to have_attributes(reason: :damaged)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="../media/a.png" x:TargetMode="External")))).to have_attributes(reason: :damaged)
      # The standard ActiveX relationship from a sheet, and its relative target.
      expect(refusal(relate.call(%(Type="#{official}/control" Target="../media/a.png")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="../activeX/activeX1.xml")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="../macrosheets/sheet1.xml")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="/xl/macrosheets/sheet1.xml")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="/xl/activeX/activeX1.bin")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="../%61ctiveX/activeX1.xml")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="..\\vba\\x.bin")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="macrosheets/sheet1.xml"), "xl/_rels/workbook.xml.rels"))).to have_attributes(reason: :macros)
      # Form controls, pictures and links still read.
      expect(refusal(relate.call(%(Type="#{official}/ctrlProp" Target="../ctrlProps/ctrlProp1.xml")))).to be_nil
      expect(refusal(relate.call(%(Type="#{official}/hyperlink" Target="https://example.com/macros?x=1" TargetMode="External")))).to be_nil
      # An external link is a URL, not a package part, whatever its path says;
      # a macro relationship type is still refused there.
      expect(refusal(relate.call(%(Type="#{official}/hyperlink" Target="https://example.com/vba/guide" TargetMode="External")))).to be_nil
      expect(refusal(relate.call(%(Type="#{official}/hyperlink" Target="https://example.com/activeX/help" TargetMode="External")))).to be_nil
      expect(refusal(relate.call(%(Type="#{microsoft}/vbaProject" Target="https://example.com/a" TargetMode="External")))).to have_attributes(reason: :macros)
      expect(refusal(relate.call(%(Type="#{official}/image" Target="../activeX/activeX1.xml" TargetMode="Internal")))).to have_attributes(reason: :macros)
    end
  end

  describe "entries the copy never reads" do
    # A name alone is a folder, stored with no bytes as zip tools write one.
    def with_entries(*extra, bytes: workbook_bytes)
      with_crafted_parts(bytes, extra.map { |entry| entry.is_a?(String) ? { name: entry, content: "", method: 0 } : entry })
    end

    it "refuses a folder that declares or holds bytes, so a payload can't skip the size limits" do
      # 30 MiB of zeros, about 30 KiB deflated, behind a folder name.
      payload = { name: "hidden/", content: "\0" * (30 << 20) }
      expect(refusal(with_entries(payload))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries(payload.merge(central: { size: 0 })))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries({ name: "hidden/", content: "", method: 0, central: { size: 1 << 20 } }))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries("xl/", "xl/worksheets/", "docProps/"))).to be_nil
    end

    # Round 9 review of #720: origin/main accepted these, and Java's ZipOutputStream writes them.
    it "accepts a folder whose short DEFLATE stream inflates to nothing, and refuses one that inflates to bytes" do
      expect(refusal(with_entries({ name: "xl/", content: "" }))).to be_nil
      expect(refusal(with_entries({ name: "xl/", content: "", data: "\x01\x00\x00\xFF\xFF".b }))).to be_nil
      hidden = { name: "hidden/", content: "", data: Zlib::Deflate.deflate("MZ").byteslice(2..-5) }
      expect(hidden[:data].bytesize).to be <= described_class::MAX_EMPTY_FOLDER_STREAM_BYTES
      expect(refusal(with_entries(hidden))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries({ name: "long/", content: "", data: ("\x00\x00\x00\xFF\xFF".b * 4) + "\x03\x00".b }))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries({ name: "stored/", content: "", method: 0, data: "x" }))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries({ name: "large/", content: "", method: 0, central: { size: 0 }, data: "\x03\x00".b * 9 }))).to have_attributes(reason: :damaged)
    end

    it "places folders' headers too, so none can share or overlap a part's bytes" do
      expect(refusal(with_entries({ name: "shared/", content: "", method: 0, offset_of: "xl/workbook.xml" }))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries({ name: "inside/", content: "", method: 0, after: "x" * 10 }, "next/"))).to be_nil
    end

    it "checks every entry's name, folders included" do
      expect(refusal(with_entries("../evil/"))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries("/etc/"))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries("C:/evil/"))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries({ name: "../evil.txt", content: "x" }))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries("foo/", "FOO/"))).to have_attributes(reason: :damaged)
      expect(refusal(with_entries("xl/macrosheets/"))).to have_attributes(reason: :macros)
      expect(refusal(with_entries("xl/activeX/"))).to have_attributes(reason: :macros)
      expect(refusal(with_entries({ name: "xl/macrosheets/", content: "" }))).to have_attributes(reason: :macros)
      expect(refusal(with_entries({ name: "locked/", content: "", method: 0, local: { flags: 1 }, central: { flags: 1 } }))).to have_attributes(reason: :encrypted)
    end

    it "types a part by the text after its last dot, so a dot file or a trailing dot can't dodge a macro Default" do
      bytes = sheetjs_export_bytes
      expect(refusal(with_entries({ name: "xl/.bin", content: "x" }, bytes: bytes))).to have_attributes(reason: :macros)
      blank = with_crafted_part(bytes, "[Content_Types].xml") do |xml|
        xml.sub("</Types>", '<Default Extension="" ContentType="application/vnd.ms-excel.sheet.macroEnabled.main"/></Types>')
      end
      expect(refusal(with_entries({ name: "xl/payload.", content: "x" }, bytes: blank))).to have_attributes(reason: :macros)
      expect(refusal(blank)).to be_nil
    end
  end
end
