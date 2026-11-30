# frozen_string_literal: true

require "rails_helper"

RSpec.describe SafeXlsx::ValidatedCopy do
  # Shared strings, styled numbers and dates, a formula, a hidden sheet and an
  # image: the kinds of parts a real workbook carries.
  def workbook_bytes(date1904: false, formulas: true)
    package = Axlsx::Package.new
    package.use_shared_strings = true
    workbook = package.workbook
    workbook.date1904 = date1904
    money = workbook.styles.add_style(num_fmt: 8)
    day = workbook.styles.add_style(format_code: "m/d/yyyy")
    clock = workbook.styles.add_style(format_code: "h:mm")
    workbook.add_worksheet(name: "Tips") do |sheet|
      sheet.add_row([ "Employee", "Tips", "Worked", "Clock in", "Total" ])
      sheet.add_row([ "Avery Sample", 1234.5, Date.new(2026, 11, 15), 0.375, formulas ? "=B2*2" : 2469 ], style: [ nil, money, day, clock, money ], escape_formulas: false)
      sheet.add_row([ "Blake Example", 12, Date.new(2026, 11, 16), 0.5, formulas ? "=B3*2" : 24 ], style: [ nil, money, day, clock, money ], escape_formulas: false)
      sheet.add_hyperlink(location: "https://example.com", ref: "A2")
      sheet.add_comment(ref: "B2", text: "Check this", author: "QA")
    end
    workbook.add_worksheet(name: "Notes", state: :hidden) { |sheet| sheet.add_row([ "Hidden note", 7 ]) }
    package.to_stream.read
  end

  def open_copy(bytes, **options, &block)
    with_workbook_file(bytes) { |path| described_class.open(path, **options, &block) }
  end

  def copy_names(bytes, **options)
    open_copy(bytes, **options) { |copy| Zip::File.open(copy.path) { |zip| zip.entries.map(&:name).sort } }
  end

  def rewrite(bytes, extra: {})
    Zip::OutputStream.write_buffer do |out|
      Zip::InputStream.open(StringIO.new(bytes)) do |input|
        while (entry = input.get_next_entry)
          content = input.read
          content = yield(entry.name, content) if block_given?
          next if content.nil?

          out.put_next_entry(entry.name)
          out.write(content)
        end
      end
      extra.each do |name, content|
        out.put_next_entry(name)
        out.write(content)
      end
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

  it "reads the same cells from the copy as Roo reads from the workbook, however it was written" do
    variants = { "Axlsx" => workbook_bytes, "Axlsx, 1904 dates" => workbook_bytes(date1904: true) }
    variants["LibreOffice, real formula results"] = libreoffice_resave(workbook_bytes)
    variants["Python data descriptors"] = python_rewrite(workbook_bytes, "descriptor")
    variants["Python ZIP64"] = python_rewrite(workbook_bytes, "zip64")
    skip "LibreOffice and python3 are not installed" if variants.values.compact.size < 3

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
end
