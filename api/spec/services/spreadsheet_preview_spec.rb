# frozen_string_literal: true

require "rails_helper"

RSpec.describe SpreadsheetPreview do
  def preview(bytes, filename = "changes.xlsx")
    described_class.new(bytes: bytes, filename: filename).call
  end

  it "returns readable computed values, never formulas" do
    rows = <<~XML
      <row r="1">#{preview_text_cell('A1', 'Employee')}#{preview_text_cell('B1', 'Tips')}#{preview_text_cell('C1', 'Date')}#{preview_text_cell('D1', 'Share')}#{preview_text_cell('E1', 'Clock in')}#{preview_text_cell('F1', 'Hours')}#{preview_text_cell('G1', 'Paid')}</row>
      <row r="2">#{preview_text_cell('A2', 'Avery Sample')}<c r="B2" s="1"><v>1234.5</v></c><c r="C2" s="2"><v>46328</v></c><c r="D2" s="3"><v>0.075</v></c><c r="E2" s="4"><v>0.375</v></c><c r="F2"><v>12.5</v></c><c r="G2" t="b"><v>1</v></c></row>
      <row r="4">#{preview_text_cell('A4', 'Total')}<c r="B4" s="1"><f>SUM(B2:B3)</f><v>1234.5</v></c><c r="F4"><f>SUM(F2:F3)</f></c></row>
    XML

    result = preview(preview_workbook({ "TIPS" => rows }))

    sheet = result.fetch(:sheets).sole
    expect(sheet).to include(name: "TIPS", columns: 7, truncated_rows: false, truncated_columns: false)
    expect(sheet[:rows].map { |row| row[:number] }).to eq([ 1, 2, 4 ])
    expect(sheet[:rows][1][:cells]).to eq([ "Avery Sample", "$1,234.50", "11/02/2026", "7.50%", "9:00 AM", "12.5", "TRUE" ])
    expect(sheet[:rows][2][:cells].first(2)).to eq([ "Total", "$1,234.50" ])
    expect(sheet[:rows][2][:cells].join).not_to include("SUM")
    expect(result).to include(sheet_count: 1, truncated_sheets: false)
  end

  it "caps rows, columns and sheets and says so" do
    big = preview_grid(rows: SpreadsheetPreview::MAX_ROWS + 3, columns: SpreadsheetPreview::MAX_COLUMNS + 2)
    sheets = { "Big" => big }
    (2..SpreadsheetPreview::MAX_SHEETS + 1).each { |index| sheets["Sheet #{index}"] = preview_grid(rows: 1, columns: 1) }

    result = preview(preview_workbook(sheets))

    expect(result[:sheet_count]).to eq(SpreadsheetPreview::MAX_SHEETS + 1)
    expect(result[:sheets].length).to eq(SpreadsheetPreview::MAX_SHEETS)
    expect(result[:truncated_sheets]).to be(true)
    first = result[:sheets].first
    expect(first[:rows].length).to eq(SpreadsheetPreview::MAX_ROWS)
    expect(first[:columns]).to eq(SpreadsheetPreview::MAX_COLUMNS)
    expect(first[:rows].first[:cells].length).to eq(SpreadsheetPreview::MAX_COLUMNS)
    expect(first).to include(truncated_rows: true, truncated_columns: true)
  end

  it "places a far-right cell without padding to it, and shows elapsed hours as hours" do
    # XFD is Excel's last column.
    rows = %(<row r="1">#{preview_text_cell('A1', 'Hours')}<c r="B1" s="5"><v>1.5</v></c><c r="C1" s="5"><v>0.25</v></c>#{preview_text_cell('XFD1', 'far')}</row>)

    expect(Roo::Excelx::Cell::Empty).not_to receive(:new)
    sheet = preview(preview_workbook({ "A" => rows }))[:sheets].sole

    expect(sheet[:rows].sole[:cells]).to eq([ "Hours", "36:00", "6:00" ])
    expect(sheet).to include(columns: 3, truncated_columns: true)

    # A cell past Excel's grid can't come from Excel and isn't read.
    beyond = %(<row r="1">#{preview_text_cell('A1', 'Hours')}#{preview_text_cell('ZZZZ1', 'far')}</row>)
    expect(Roo::Excelx).not_to receive(:new)
    expect { preview(preview_workbook({ "A" => beyond })) }.to raise_error(described_class::Error, /could not be read/)
  end

  it "reads CSV as one sheet" do
    result = preview("﻿name,hours\nAvery Sample,40\n\n\"Reyes, Bo\",12.5\n", "hours.csv")

    sheet = result[:sheets].sole
    expect(sheet[:name]).to eq("hours")
    expect(sheet[:rows]).to eq([
      { number: 1, cells: %w[name hours] },
      { number: 2, cells: [ "Avery Sample", "40" ] },
      { number: 4, cells: [ "Reyes, Bo", "12.5" ] }
    ])
  end

  it "explains corrupt, macro-enabled and unsupported files instead of failing" do
    expect { preview("PK\x03\x04not really a zip") }.to raise_error(described_class::Error, /could not be read/)
    expect { preview("plain text pretending", "changes.xlsx") }.to raise_error(described_class::Error, /could not be read/)
    expect { preview(preview_workbook({ "A" => "" }, extra_entries: { "xl/vbaProject.bin" => "synthetic" })) }
      .to raise_error(described_class::Error, /contains macros/)
    expect { preview(preview_workbook({ "A" => "" }), "changes.xlsm") }.to raise_error(described_class::Error, /Macro-enabled/)
    expect { preview("\xD0\xCF\x11\xE0".b, "old.xls") }.to raise_error(described_class::Error, /Older Excel files/)
    expect { preview("\"unterminated\n", "bad.csv") }.to raise_error(described_class::Error, /CSV file could not be read/)
  end

  it "refuses archives that expand past the limit before roo unpacks them" do
    stub_const("SpreadsheetPreview::MAX_EXPANDED_BYTES", 2.kilobytes)
    bytes = preview_workbook({ "A" => "" }, extra_entries: { "xl/media/padding.bin" => "x" * 4.kilobytes })

    expect { preview(bytes) }.to raise_error(described_class::Error, /too large to preview/)
  end

  describe "reading a clean copy instead of the stored file" do
    # What the preview showed before: Roo opened on the stored file itself.
    def direct_preview(bytes)
      preview = described_class.new(bytes: bytes, filename: "book.xlsx")
      with_workbook_file(bytes) do |path|
        workbook = Roo::Excelx.new(path)
        names = workbook.sheets
        preview.send(:result, names.first(described_class::MAX_SHEETS).map { |name| preview.send(:workbook_sheet, workbook, name) }, sheet_count: names.length)
      ensure
        workbook&.close
      end
    end

    def timed
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
    end

    it "shows the same sheets as before for workbooks from Axlsx, LibreOffice, Python and MoSa's change workbooks" do
      workbooks = parity_workbooks
      expect(workbooks.keys).to include("Axlsx", "MoSa normal.xlsx")
      workbooks.each do |label, bytes|
        expected = direct_preview(bytes)
        expect(expected[:sheets].flat_map { |sheet| sheet[:rows] }).not_to be_empty, label
        expect(preview(bytes, "book.xlsx")).to eq(expected), label
      end
    end

    it "opens Roo with hyperlinks off and removes every temp directory, shown or refused" do
      made = []
      allow(Dir).to receive(:mktmpdir).and_wrap_original do |original, *args, &block|
        next original.call(*args).tap { |dir| made << dir } unless block

        original.call(*args) do |dir|
          made << dir
          block.call(dir)
        end
      end
      expect(Roo::Excelx).to receive(:new).once.and_wrap_original do |original, path, options|
        expect(options).to include(no_hyperlinks: true)
        original.call(path, options)
      end

      preview(sample_workbook_bytes)
      expect { preview(preview_workbook({ "A" => "" }, extra_entries: { "xl/vbaProject.bin" => "x" })) }.to raise_error(described_class::Error, /contains macros/)
      expect(made.size).to be >= 3
      expect(made.select { |dir| File.exist?(dir) }).to be_empty
    end

    it "reads workbooks whose numbered parts, hyperlinks or relationship targets once reached Roo, quickly" do
      bytes = sample_workbook_bytes
      numbered = with_crafted_parts(bytes, [
        { name: "xl/comments1000000000.xml", content: %(<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>) },
        { name: "xl/worksheets/_rels/sheet1000000000.xml.rels", content: %(<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>) },
        { name: "xl/drawings/_rels/drawing1000000000.xml.rels", content: %(<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>) }
      ])
      expect(timed { expect(preview(numbered)).to eq(preview(bytes)) }).to be < 3.0

      everywhere = with_crafted_part(bytes, "xl/worksheets/sheet1.xml") { |sheet| sheet.sub(/ref="A2"/, 'ref="A1:XFD1048576"') }
      expect(parts_of(everywhere).to_h.fetch("xl/worksheets/sheet1.xml")).to include('ref="A1:XFD1048576"')
      expect(timed { expect(preview(everywhere)).to eq(preview(bytes)) }).to be < 3.0

      backtracking = with_crafted_part(bytes, "xl/_rels/workbook.xml.rels") { |rels| rels.sub('Target="worksheets/sheet1.xml"', 'Target="worksheets/(a+)+\\1.xml"') }
      expect(Roo::Excelx).not_to receive(:new)
      expect { preview(backtracking) }.to raise_error(described_class::Error, /could not be read/)
    end

    it "refuses macros declared in content types however they are encoded, and archives that disagree with themselves" do
      bytes = sample_workbook_bytes
      declare = ->(content_type) { with_crafted_part(bytes, "[Content_Types].xml") { |types| types.sub("</Types>", %(<Default Extension="xml" ContentType="#{content_type}"/></Types>)) } }
      expect { preview(declare.call("application/vnd.ms-office.vbaProj&#x65;ct")) }.to raise_error(described_class::Error, /contains macros/)
      utf16 = with_crafted_part(bytes, "[Content_Types].xml") do |types|
        ("\uFEFF" + types.force_encoding(Encoding::UTF_8).sub('encoding="UTF-8"', 'encoding="UTF-16"').sub("</Types>", '<Default Extension="rels" ContentType="application/vnd.ms-office.vbaProject"/></Types>'))
          .encode(Encoding::UTF_16LE).b
      end
      expect { preview(utf16) }.to raise_error(described_class::Error, /contains macros/)

      # Two names whose central records point at the same bytes.
      parts = parts_of(bytes).map { |name, content| { name: name, content: content } }
      shared = craft_zip(parts + [ { name: "xl/media/copy.bin", content: parts.first[:content], offset_of: parts.first[:name] } ])
      expect { preview(shared) }.to raise_error(described_class::Error, /could not be read/)
    end

    # Round 4 review of #723.
    it "refuses unsafe, macro and twin folder entries, and macro relationships, before Roo reads anything" do
      bytes = sample_workbook_bytes
      expect(Roo::Excelx).not_to receive(:new)
      folders = ->(*names) { with_crafted_parts(bytes, names.map { |name| { name: name, content: "", method: 0 } }) }
      [ [ "../evil/" ], [ "/etc/" ], [ "foo/", "FOO/" ] ].each do |names|
        expect { preview(folders.call(*names)) }.to raise_error(described_class::Error, /could not be read/), names.inspect
      end
      [ "xl/vba/", "xl/macrosheets/" ].each do |name|
        expect { preview(folders.call(name)) }.to raise_error(described_class::Error, /contains macros/), name
      end
      macro = %(<Relationship Id="rIdVba" Type="http://schemas.microsoft.com/office/2006/relationships/vbaProject" Target="vbaProject.bin"/></Relationships>)
      expect { preview(with_crafted_part(bytes, "xl/_rels/workbook.xml.rels") { |rels| rels.sub("</Relationships>", macro) }) }
        .to raise_error(described_class::Error, /contains macros/)
    end

    # Round 5 review of #720 and #723.
    it "refuses attributes Roo would read differently, folders that hold bytes and ActiveX targets, before Roo reads anything" do
      bytes = sample_workbook_bytes
      expect(Roo::Excelx).not_to receive(:new)
      prefixed = lambda do |part, tag, closing, element|
        with_crafted_part(bytes, part) { |xml| xml.sub("<#{tag} ", %(<#{tag} xmlns:x="urn:x" )).sub(closing, "#{element}#{closing}") }
      end

      far_cell = prefixed.call("xl/worksheets/sheet1.xml", "worksheet", "</sheetData>", '<row r="4"><c x:r="A9999999"><v>1</v></c></row>')
      expect { preview(far_cell) }.to raise_error(described_class::Error, /could not be read/)
      shadowed = prefixed.call("[Content_Types].xml", "Types", "</Types>",
        '<Default Extension="xml" ContentType="application/vnd.ms-excel.sheet.macroEnabled.main+xml" x:ContentType="application/xml"/>')
      expect { preview(shadowed) }.to raise_error(described_class::Error, /could not be read/)
      control = prefixed.call("xl/worksheets/_rels/sheet1.xml.rels", "Relationships", "</Relationships>",
        '<Relationship Id="rIdX" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/control" Target="../activeX/activeX1.xml"/>')
      expect { preview(control) }.to raise_error(described_class::Error, /contains macros/)
      hidden = with_crafted_parts(bytes, [ { name: "hidden/", content: "\0" * (30 << 20) } ])
      expect { preview(hidden) }.to raise_error(described_class::Error, /could not be read/)
      dot_file = with_crafted_parts(sheetjs_export_bytes, [ { name: "xl/.bin", content: "x" } ])
      expect { preview(dot_file) }.to raise_error(described_class::Error, /contains macros/)
    end

    it "shows a SheetJS export, whose content types declare a macro type for an extension no part has" do
      sheet = preview(sheetjs_export_bytes, "book.xlsx")[:sheets].first
      expect(sheet[:rows].map { |row| row[:cells].compact }).to include([ "1", "Avery Sample", "Sample", "Avery", "Cook", "125.5" ])
    end
  end
end
