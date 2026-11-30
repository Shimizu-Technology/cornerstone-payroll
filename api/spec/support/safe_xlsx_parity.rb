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
