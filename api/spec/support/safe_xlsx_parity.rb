# frozen_string_literal: true

require "open3"
require "tmpdir"

# Compares what Roo reads from a trusted workbook with what it reads from the
# SafeXlsx clean copy of it, and re-saves workbooks the way other writers do
# (LibreOffice; Python's zipfile with data descriptors or ZIP64).
module SafeXlsxParity
  PYTHON_REWRITE = <<~PYTHON
    import io, sys, zipfile
    source, target, mode = sys.argv[1], sys.argv[2], sys.argv[3]

    class Unseekable(io.RawIOBase):
        def __init__(self, raw): self.raw = raw
        def writable(self): return True
        def write(self, data): return self.raw.write(data)

    with zipfile.ZipFile(source) as zin, open(target, "wb") as raw:
        sink = Unseekable(raw) if mode == "descriptor" else raw
        with zipfile.ZipFile(sink, "w", zipfile.ZIP_DEFLATED) as zout:
            for info in zin.infolist():
                with zout.open(info.filename, "w", force_zip64=(mode == "zip64")) as part:
                    part.write(zin.read(info.filename))
  PYTHON

  # The Defaults SheetJS writes in every workbook's [Content_Types].xml,
  # including a macro-enabled type for "bin" though it writes no .bin part.
  SHEETJS_DEFAULTS = {
    "xml" => "application/xml", "bin" => "application/vnd.ms-excel.sheet.binary.macroEnabled.main",
    "vml" => "application/vnd.openxmlformats-officedocument.vmlDrawing", "data" => "application/vnd.openxmlformats-officedocument.model+data",
    "bmp" => "image/bmp", "png" => "image/png", "gif" => "image/gif", "emf" => "image/x-emf", "wmf" => "image/x-wmf",
    "jpg" => "image/jpeg", "jpeg" => "image/jpeg", "tif" => "image/tiff", "tiff" => "image/tiff", "pdf" => "application/pdf",
    "rels" => "application/vnd.openxmlformats-package.relationships+xml"
  }.map { |extension, type| %(<Default Extension="#{extension}" ContentType="#{type}"/>) }.join.freeze

  # A workbook SheetJS 0.18.5 exported (spec/fixtures/files/safe_xlsx/sheetjs_export.js).
  def sheetjs_export_bytes
    Rails.root.join("spec/fixtures/files/safe_xlsx/sheetjs_export.xlsx").binread
  end

  # The workbook with SheetJS's content type Defaults in place of its own.
  def with_sheetjs_content_types(bytes)
    Zip::OutputStream.write_buffer do |out|
      Zip::InputStream.open(StringIO.new(bytes)) do |input|
        while (entry = input.get_next_entry)
          content = input.read
          content = content.gsub(%r{<Default [^>]*/>}, "").sub(%r{(<Types[^>]*>)}, "\\1#{SHEETJS_DEFAULTS}") if entry.name == "[Content_Types].xml"
          out.put_next_entry(entry.name)
          out.write(content)
        end
      end
    end.string
  end

  # Shared strings, styled numbers and dates, formulas, a hidden sheet, a
  # hyperlink and a comment: the kinds of parts a real workbook carries.
  def sample_workbook_bytes(date1904: false, formulas: true)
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

  def zip64_archive(bytes)
    craft_zip(parts_of(bytes).map { |name, content| { name: name, content: content } }, zip64: true).tap do |archive|
      raise "no ZIP64 end records" unless archive.include?([ 0x06064b50 ].pack("V")) && archive.include?([ 0x07064b50 ].pack("V"))
    end
  end

  def golden_change_workbooks
    Rails.root.glob("spec/fixtures/files/payroll_intake_golden/*.xlsx").sort.to_h { |path| [ path.basename.to_s, path.binread ] }
  end

  # The same workbooks as written by Axlsx, LibreOffice and Python's zipfile,
  # a SheetJS export, and the MoSa change-workbook fixtures, by label.
  # Writers that aren't installed are left out.
  def parity_workbooks
    base = sample_workbook_bytes
    variants = { "Axlsx" => base, "Axlsx, 1904 dates" => sample_workbook_bytes(date1904: true) }
    variants["LibreOffice"] = libreoffice_resave(base)
    variants["Python data descriptors"] = python_rewrite(base, "descriptor")
    # force_zip64 writes ZIP64 sizes into each entry's local header only;
    # craft_zip also writes ZIP64 central-directory fields and end records.
    variants["Python ZIP64 local headers"] = python_rewrite(base, "zip64")
    variants["ZIP64 archive records"] = zip64_archive(base)
    variants["SheetJS"] = sheetjs_export_bytes
    golden_change_workbooks.each do |name, bytes|
      variants["MoSa #{name}"] = bytes
      variants["MoSa #{name}, LibreOffice"] = libreoffice_resave(bytes) if name.in?(%w[normal.xlsx legacy.xlsx])
    end
    variants.compact
  end

  # { sheet name => [[row, column, type, value, raw, format, formula], ...] }
  def roo_snapshot(xlsx)
    xlsx.sheets.to_h do |name|
      sheet = xlsx.sheet(name)
      cells = []
      if sheet.first_row
        (sheet.first_row..sheet.last_row).each do |row|
          (sheet.first_column..sheet.last_column).each do |column|
            next if sheet.empty?(row, column)

            cells << [ row, column, sheet.celltype(row, column), sheet.cell(row, column).to_s, sheet.excelx_value(row, column).to_s,
              sheet.excelx_format(row, column).to_s, sheet.formula(row, column).to_s ]
          end
        end
      end
      [ name, cells ]
    end
  end

  # Hyperlinks are off on both sides: the copy never has them, and they only
  # turn a cell's type into :link, never change its value.
  def original_snapshot(bytes)
    with_workbook_file(bytes) do |path|
      xlsx = Roo::Excelx.new(path, no_hyperlinks: true)
      roo_snapshot(xlsx)
    ensure
      xlsx&.close
    end
  end

  def copy_snapshot(bytes, **options)
    with_workbook_file(bytes) { |path| SafeXlsx::ValidatedCopy.open_roo(path, **options) { |xlsx, _copy| roo_snapshot(xlsx) } }
  end

  def with_workbook_file(bytes)
    Dir.mktmpdir("safe-xlsx-spec") do |dir|
      path = File.join(dir, "workbook.xlsx")
      File.binwrite(path, bytes)
      yield path
    end
  end

  def soffice_command
    %w[soffice libreoffice].find { |command| system("command -v #{command} > /dev/null 2>&1") }
  end

  # The workbook as LibreOffice saves it (with recalculated formula results),
  # or nil when LibreOffice isn't installed.
  def libreoffice_resave(bytes)
    soffice = soffice_command or return nil

    Dir.mktmpdir("safe-xlsx-soffice") do |dir|
      File.binwrite(File.join(dir, "book.xlsx"), bytes)
      out_dir = File.join(dir, "out")
      converted = system(soffice, "-env:UserInstallation=file://#{dir}/profile", "--headless", "--convert-to", "xlsx",
        "--outdir", out_dir, File.join(dir, "book.xlsx"), out: File::NULL, err: File::NULL)
      raise "LibreOffice could not convert the workbook" unless converted

      File.binread(File.join(out_dir, "book.xlsx"))
    end
  end

  # mode: "descriptor" (sizes after each part) or "zip64"; nil without python3.
  def python_rewrite(bytes, mode)
    return nil unless system("command -v python3 > /dev/null 2>&1")

    Dir.mktmpdir("safe-xlsx-python") do |dir|
      source = File.join(dir, "in.xlsx")
      target = File.join(dir, "out.xlsx")
      File.binwrite(source, bytes)
      _out, error, status = Open3.capture3("python3", "-I", "-c", PYTHON_REWRITE, source, target, mode)
      raise "python3 rewrite failed: #{error}" unless status.success?

      File.binread(target)
    end
  end
end

RSpec.configure { |config| config.include SafeXlsxParity }
