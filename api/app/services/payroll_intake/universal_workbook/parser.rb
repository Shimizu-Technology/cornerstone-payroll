# frozen_string_literal: true

require "bigdecimal"
require "csv"
require "nokogiri"
require "roo"
require "tempfile"
require "zip"

module PayrollIntake
  module UniversalWorkbook
    # Strictly parses both XLSX and CSV Cornerstone universal workbooks.
    #
    # Design guarantees:
    # - BigDecimal end-to-end for all hours and money (never silent Float coercion).
    # - Uses saved XLSX formula results and rejects formulas with no usable result.
    # - Rejects formula text in CSV.
    # - Strict YES/NO/blank parsing for Tips Already Paid (no truthy-string booleans).
    # - Negative hours/amounts and values beyond column precision (numeric(8,2) for
    #   hours, numeric(10,2) for money) are rejected at parse time with row errors.
    # - Malformed cells produce actionable row-level errors rather than crashing.
    class Parser
      class InvalidWorkbook < ArgumentError; end
      # Raised only when the caller requires this period's downloaded template
      # (client portal uploads): a CSV, or a workbook without START HERE.
      class TemplateRequired < InvalidWorkbook; end

      FormulaCell = Data.define(:expression)
      CachedFormula = Data.define(:expression, :type, :value) do
        def usable?
          return false if value.nil? || type == "e"
          return true if type == "str"
          return BigDecimal(value, exception: false)&.finite? if type.in?([ nil, "n" ])

          value.present?
        end
      end
      NumericXmlValue = Data.define(:raw)
      # Excel turns "7:30" typed into a cell into a clock time (and "11/15" into
      # a date). Its stored number is not hours, so it is rejected, never read.
      ClockCell = Data.define(:display)
      XLSX_FORMULA_CELLS = "//*[local-name()='sheetData']/*[local-name()='row']/*[local-name()='c'][*[local-name()='f']]"

      STRICT_NUMBER_PATTERN = /\A[+-]?(?:\d+(?:\.\d+)?|\.\d+)\z/
      CLOCK_TEXT_PATTERN = /\A(\d{1,3}):([0-5]\d)(?::([0-5]\d))?\z/
      EXCEL_EPOCH = Date.new(1899, 12, 30)
      CLOCK_CELL_TYPES = %i[time datetime date].freeze
      GROUPED_MONEY_PATTERN = /\A[+-]?\d{1,3}(?:,\d{3})+(?:\.\d+)?\z/
      MAX_HOURS_VALUE = BigDecimal("999999.99")
      MAX_MONEY_VALUE = BigDecimal("99999999.99")
      MAX_SHEET_ROWS = 10_000
      # Archive-wide limits, checked on the actual decompressed bytes before Roo
      # opens the file, so a small upload cannot expand into a large one.
      MAX_UNCOMPRESSED_SHEET_XML_BYTES = 20 * 1024 * 1024
      MAX_UNCOMPRESSED_TOTAL_BYTES = 25 * 1024 * 1024
      COMPRESSED_INPUT_SLICE_BYTES = 1024
      DAMAGED_WORKBOOK = "Workbook file is damaged. Download a fresh template and try again."
      MACROS_REFUSED = "Workbook contains macros, which Cornerstone does not accept."
      MAX_ARCHIVE_ENTRIES = 200
      CONTENT_TYPES_PART = "[Content_Types].xml"
      LOCAL_HEADER_SIGNATURE = "PK\x03\x04".b.freeze
      LOCAL_HEADER_BYTES = 30
      XML_PARSE_OPTIONS = Nokogiri::XML::ParseOptions::STRICT | Nokogiri::XML::ParseOptions::NONET
      # Macro and ActiveX parts are refused whatever the file is called.
      MACRO_PART_PATTERN = %r{(?:\A|/)(?:vbaProject|vbaProjectSignature|vbaProjectSignatureAgile|vbaData)\.(?:bin|xml)\z|\Axl/(?:macrosheets|activeX)/}i
      MACRO_CONTENT_TYPE_PATTERN = /vbaProject|macroEnabled|ms-office\.activeX/i
      MAX_CELL_TEXT = 1_000
      MAX_ECHOED_TEXT = 40
      COLUMN_LABELS = {
        employee_id: "Employee ID",
        employee_name: "Employee",
        week1_hours: "Week 1 Hours",
        week2_hours: "Week 2 Hours",
        regular_hours: "Regular Hours",
        overtime_hours: "Overtime Hours",
        pto_hours: "PTO Hours",
        holiday_hours: "Holiday Hours",
        tips: "Tips",
        tips_already_paid: "Tips Already Paid (YES/NO)",
        bonus: "Bonus",
        one_time_item_type: "One-Time Item Type",
        one_time_item_label: "One-Time Item Label",
        one_time_item_amount: "One-Time Item Amount",
        loan_deduction: "Loan Deduction",
        notes: "Notes"
      }.freeze

      HEADER_MAP = {
        "employee id" => :employee_id,
        "employee" => :employee_name,
        "week 1 hours" => :week1_hours,
        "week 2 hours" => :week2_hours,
        "regular hours" => :regular_hours,
        "overtime hours" => :overtime_hours,
        "pto hours" => :pto_hours,
        "holiday hours" => :holiday_hours,
        "tips" => :tips,
        "tips already paid (yes/no)" => :tips_already_paid,
        "tips already paid" => :tips_already_paid,
        "bonus" => :bonus,
        "one-time item type" => :one_time_item_type,
        "one-time item label" => :one_time_item_label,
        "one-time item amount" => :one_time_item_amount,
        "loan deduction" => :loan_deduction,
        "notes" => :notes
      }.freeze

      INPUT_FIELDS = %i[
        week1_hours week2_hours regular_hours overtime_hours
        pto_hours holiday_hours tips tips_already_paid bonus
        one_time_item_type one_time_item_label one_time_item_amount
        loan_deduction notes
      ].freeze

      HOUR_FIELDS = {
        week1_hours: "Week 1 Hours",
        week2_hours: "Week 2 Hours",
        regular_hours: "Regular Hours",
        overtime_hours: "Overtime Hours",
        pto_hours: "PTO Hours",
        holiday_hours: "Holiday Hours"
      }.freeze

      MONEY_FIELDS = {
        tips: "Tips",
        bonus: "Bonus",
        loan_deduction: "Loan Deduction"
      }.freeze

      COMPONENT_TYPES = PayrollImport::LoanTipExcelParser::GENERATED_COMPONENT_TYPES

      class << self
        def parse_file(file, company: nil, pay_period: nil, require_template: false)
          filename = file.respond_to?(:original_filename) ? file.original_filename.to_s : File.basename(file.path.to_s)
          ext = File.extname(filename).downcase
          unless ext.in?(%w[.xlsx .csv])
            raise InvalidWorkbook, "Cornerstone workbook must be an .xlsx or .csv file."
          end

          if file.respond_to?(:path) && file.path.present? && File.exist?(file.path)
            return new(file.path, extension: ext, company: company, pay_period: pay_period, require_template: require_template).parse
          end

          tempfile = Tempfile.new([ "cornerstone-workbook", ext ])
          begin
            tempfile.binmode
            io = file.respond_to?(:tempfile) && file.tempfile ? file.tempfile : file
            io.rewind if io.respond_to?(:rewind)
            tempfile.write(io.read)
            io.rewind if io.respond_to?(:rewind)
            tempfile.close
            new(tempfile.path, extension: ext, company: company, pay_period: pay_period, require_template: require_template).parse
          ensure
            tempfile.unlink if tempfile
          end
        end
      end

      # require_template: only this company's and this period's downloaded
      # workbook is accepted (START HERE must match). Staff intake leaves it off
      # and keeps accepting CSVs and workbooks without START HERE.
      def initialize(file_path, extension: nil, company: nil, pay_period: nil, require_template: false)
        @file_path = file_path.to_s
        @extension = (extension || File.extname(@file_path)).downcase
        @company = company
        @pay_period = pay_period
        @require_template = require_template
        raise InvalidWorkbook, "The Cornerstone workbook could not be found. Upload it again." unless File.exist?(@file_path)
        raise InvalidWorkbook, "Cornerstone workbook must be an .xlsx or .csv file." unless @extension.in?(%w[.xlsx .csv])
      end

      def parse
        raise TemplateRequired, "A CSV has no pay period or company on it." if require_template && @extension == ".csv"

        @extension == ".csv" ? parse_csv : parse_xlsx
      end

      private

      attr_reader :file_path, :extension, :company, :pay_period, :require_template

      # Roo never opens the upload. It opens a copy this parser wrote from the
      # parts it validated, so both read exactly the same bytes.
      def parse_xlsx
        Tempfile.create([ "cornerstone-validated", ".xlsx" ]) do |copy|
          copy.close
          write_validated_copy(copy.path)
          @validated_path = copy.path
          parse_xlsx_sheets(Roo::Excelx.new(copy.path))
        end
      rescue InvalidWorkbook
        raise
      rescue StandardError => error
        Rails.logger.warn("Cornerstone workbook could not be read (#{error.class.name})")
        raise InvalidWorkbook, "We couldn’t read the Excel workbook. Open it in Excel, save it as .xlsx, and upload it again."
      end

      def parse_xlsx_sheets(xlsx)
        metadata = extract_xlsx_metadata(xlsx)
        require_template_metadata!(metadata) if require_template
        validate_metadata!(metadata) if metadata.present?

        sheet_name = xlsx.sheets.find { |name| name.to_s.strip.casecmp?(Template::PAYROLL_SHEET) } ||
          xlsx.sheets.find { |name| !name.to_s.strip.casecmp?(Template::START_SHEET) }
        raise InvalidWorkbook, "Workbook is missing the #{Template::PAYROLL_SHEET} sheet." unless sheet_name

        sheet = xlsx.sheet(sheet_name)
        formula_cells = extract_xlsx_formula_cells(sheet_name)
        max_formula_row = formula_cells.keys.map(&:first).max.to_i
        last_row = [ sheet.last_row.to_i, max_formula_row ].max
        raise InvalidWorkbook, "Workbook #{sheet_name} sheet is empty." if last_row < 1
        ensure_sheet_row_bounds!(sheet_name, last_row)

        last_column = [ sheet.last_column.to_i, formula_cells.keys.select { |row, _| row == 1 }.map(&:last).max.to_i ].max
        headers = (1..last_column).map do |col|
          value = read_xlsx_cell(sheet, 1, col, formula_cells, exact_numeric: false)
          raise InvalidWorkbook, "A column heading has a formula without a saved result. Recalculate and save in Excel, then upload the workbook again." if value.is_a?(FormulaCell)
          value
        end
        column_map = resolve_headers!(headers)

        rows = []
        (2..last_row).each do |row_num|
          values = column_map.to_h do |field, col_index|
            [ field, read_xlsx_cell(sheet, row_num, col_index + 1, formula_cells, clock_check: numeric_input_field?(field)) ]
          end
          parsed = parse_row(values, row_num: row_num)
          rows << parsed if parsed
        end

        { rows: rows, metadata: metadata.merge(format: "xlsx"), warnings: metadata_warnings }
      end

      def numeric_input_field?(field)
        HOUR_FIELDS.key?(field) || MONEY_FIELDS.key?(field) || field == :one_time_item_amount
      end

      def read_xlsx_cell(sheet, row_num, col_num, formula_cells, exact_numeric: true, clock_check: false)
        if (formula = formula_cells[[ row_num, col_num ]])
          return FormulaCell.new(expression: formula.expression) unless formula.usable?
          # =OUT-IN shown as 7:30 caches 0.3125 days, not hours.
          if clock_check && (type = clock_format_type(sheet, row_num, col_num))
            return ClockCell.new(display: clock_display(formula.value, type))
          end

          resolved = sheet.cell(row_num, col_num)
          if exact_numeric && resolved.is_a?(Numeric) && formula.type.in?([ nil, "n" ])
            return NumericXmlValue.new(raw: formula.value.strip)
          end
          return resolved
        end

        return FormulaCell.new(expression: sheet.formula(row_num, col_num).to_s) if sheet.formula?(row_num, col_num)

        if clock_check && (type = clock_format_type(sheet, row_num, col_num))
          raw = sheet.excelx_value(row_num, col_num)
          return nil if raw.nil? || raw.to_s.strip.empty?

          return ClockCell.new(display: clock_display(raw, type))
        end

        if exact_numeric && sheet.celltype(row_num, col_num) == :float
          raw = sheet.excelx_value(row_num, col_num)
          return nil if raw.nil?

          return NumericXmlValue.new(raw: raw.to_s.strip)
        end

        sheet.cell(row_num, col_num)
      end

      def extract_xlsx_formula_cells(sheet_name)
        formulas = {}
        Zip::File.open(@validated_path) do |zip|
          sheet_entry = resolve_xlsx_sheet_entry(zip, sheet_name)
          return formulas unless sheet_entry

          doc = Nokogiri::XML(sheet_entry.get_input_stream(&:read))
          doc.xpath(XLSX_FORMULA_CELLS).each do |cell_node|
            ref = cell_node["r"].to_s
            coords = parse_cell_reference(ref)
            next unless coords

            formulas[coords] = cached_formula(cell_node)
          end
        end
        formulas
      end

      def cached_formula(cell)
        CachedFormula.new(
          expression: cell.at_xpath("*[local-name()='f']").text,
          type: cell["t"], value: cell.at_xpath("*[local-name()='v']")&.text
        )
      end

      # Reads each part the upload's central directory lists exactly once and
      # writes its XML parts into a fresh workbook at copy_path. The copy has one
      # entry per name, sizes in every header and no data descriptors, so Roo
      # reads exactly what was checked here, however the upload's local headers,
      # descriptors or overlapping parts would have been read:
      # - at most MAX_ARCHIVE_ENTRIES parts, no two sharing a name or bytes;
      # - no macro parts, by name or by [Content_Types].xml;
      # - every part inflated from its declared bytes, matching the central
      #   directory's size and CRC, within the per-part and archive limits;
      # - every XML part well-formed and within the row limit wherever it sits,
      #   because a workbook's relationships can point Roo at any part.
      # Other parts (images, printer settings, embedded files) are checked and
      # left out of the copy; neither Roo nor this parser reads them.
      def write_validated_copy(copy_path)
        count = Zip::File.count_entries(file_path)
        if count > MAX_ARCHIVE_ENTRIES
          raise InvalidWorkbook, "Workbook has #{count} parts, which exceeds the maximum supported #{MAX_ARCHIVE_ENTRIES}."
        end

        Zip::File.open(file_path) do |zip|
          # Parts that share a name collapse into one entry when RubyZip reads them.
          raise InvalidWorkbook, DAMAGED_WORKBOOK unless zip.size == count

          parts = zip.entries.reject(&:directory?)
          raise InvalidWorkbook, MACROS_REFUSED if parts.any? { |part| part.name.match?(MACRO_PART_PATTERN) }
          if parts.sum { |part| part.size.to_i } > MAX_UNCOMPRESSED_TOTAL_BYTES
            raise InvalidWorkbook, "Workbook exceeds the maximum supported uncompressed size."
          end

          File.open(file_path, "rb") do |io|
            data_starts = locate_part_data!(io, parts)
            budget = { used: 0 }
            # [Content_Types].xml first, so a declared macro is refused before
            # anything else is read.
            types, rest = parts.partition { |part| content_types_part?(part.name) }
            Zip::OutputStream.open(copy_path) do |out|
              (types + rest).each { |part| copy_validated_part(io, part, data_starts.fetch(part.name), budget, out) }
            end
          end
        end
      end

      # Where each part's bytes start, after its local header's name and extra
      # field. Nothing else in the local header is used. A part whose declared
      # bytes run into the next part's header is refused.
      def locate_part_data!(io, parts)
        spans = parts.map do |part|
          offset = part.local_header_offset.to_i
          io.seek(offset)
          header = io.read(LOCAL_HEADER_BYTES).to_s.b
          unless header.bytesize == LOCAL_HEADER_BYTES && header.start_with?(LOCAL_HEADER_SIGNATURE)
            raise InvalidWorkbook, DAMAGED_WORKBOOK
          end

          name_length, extra_length = header.unpack("@26vv")
          start = offset + LOCAL_HEADER_BYTES + name_length + extra_length
          [ part.name, offset, start, start + part.compressed_size.to_i ]
        end
        spans.sort_by { |span| span[1] }.each_cons(2) do |(_, _, _, finish), (_, next_offset)|
          raise InvalidWorkbook, DAMAGED_WORKBOOK if finish > next_offset
        end
        spans.to_h { |name, _, start| [ name, start ] }
      end

      # XML parts are held only until they are counted and written; other parts
      # are inflated, charged and dropped.
      def copy_validated_part(io, part, data_start, budget, out)
        xml = part.name.downcase.end_with?(".xml", ".rels") ? +"".b : nil
        read_part!(io, part, data_start, budget) { |chunk| xml << chunk if xml }
        return unless xml

        raise InvalidWorkbook, MACROS_REFUSED if content_types_part?(part.name) && xml.match?(MACRO_CONTENT_TYPE_PATTERN)

        ensure_part_rows!(part.name, xml)
        xml = without_unusable_formula_caches(xml)
        # A known size keeps RubyZip from reserving ZIP64 sizes in the local header.
        out.put_next_entry(Zip::Entry.new("", part.name, size: xml.bytesize))
        out.write(xml)
      end

      def content_types_part?(name)
        name.casecmp?(CONTENT_TYPES_PART)
      end

      # Roo converts a numeric formula cache before it exposes the cell, so an
      # empty or error-valued cache would stop it. Those caches are left out of
      # the copy. The formula stays, and a formula without a usable cache reads
      # the same either way, so its row still reports it.
      def without_unusable_formula_caches(xml)
        return xml unless xml.match?(/<(?:[\w.-]+:)?f[\s\/>]/)

        doc = Nokogiri::XML(xml, nil, nil, XML_PARSE_OPTIONS)
        caches = unusable_formula_caches(doc)
        return xml if caches.empty?

        caches.each(&:remove)
        doc.to_xml
      end

      def unusable_formula_caches(doc)
        doc.xpath(XLSX_FORMULA_CELLS).filter_map do |cell|
          cell.at_xpath("*[local-name()='v']") unless cached_formula(cell).usable?
        end
      end

      def ensure_sheet_row_bounds!(sheet_name, last_row)
        return if last_row.to_i <= MAX_SHEET_ROWS

        raise InvalidWorkbook, "Workbook #{sheet_name} sheet exceeds the maximum supported #{MAX_SHEET_ROWS} rows."
      end

      # Counts row elements as a stream (quoting, namespace prefix, and a missing
      # r attribute all count), so neither many rows nor one far-off row index
      # reaches Roo, which would otherwise build every row up to it. Only
      # worksheets hold rows, but every XML part is counted, whatever its path.
      def ensure_part_rows!(name, data)
        count = 0
        index = 0
        furthest = 0
        Nokogiri::XML::Reader(data, nil, nil, XML_PARSE_OPTIONS).each do |node|
          next unless node.node_type == Nokogiri::XML::Reader::TYPE_ELEMENT && node.local_name == "row"

          count += 1
          explicit = node.attribute("r").to_s.strip
          index = explicit.match?(/\A\d+\z/) ? explicit.to_i : index + 1
          furthest = index if index > furthest
          next if count <= MAX_SHEET_ROWS && furthest <= MAX_SHEET_ROWS

          raise InvalidWorkbook, "A workbook sheet exceeds the maximum supported #{MAX_SHEET_ROWS} rows."
        end
      rescue Nokogiri::XML::SyntaxError
        raise InvalidWorkbook, "Workbook part #{echo(name)} is not valid XML."
      end

      # Inflates one part from exactly its declared compressed bytes, a 1 KiB
      # slice at a time, and charges every inflated chunk against the per-part
      # and archive limits before passing it on. RubyZip's own reader inflates
      # 32 KiB of input per step, which a crafted part can expand to ~32 MiB
      # before control returns; a 1 KiB slice bounds that to about 1 MiB.
      # A DEFLATE stream must end exactly at the declared length, a STORED
      # part's two sizes must agree, and the bytes must match the central
      # directory's size and CRC.
      def read_part!(io, part, data_start, budget, &block)
        raise InvalidWorkbook, part_too_large(part) if part.size.to_i > MAX_UNCOMPRESSED_SHEET_XML_BYTES
        raise InvalidWorkbook, "Encrypted workbooks are not supported." if part.encrypted?

        inflater = case part.compression_method
        when Zip::Entry::DEFLATED then Zlib::Inflate.new(-Zlib::MAX_WBITS)
        when Zip::Entry::STORED
          raise InvalidWorkbook, DAMAGED_WORKBOOK unless part.compressed_size.to_i == part.size.to_i

          nil
        else raise InvalidWorkbook, "Workbook uses an unsupported compression method."
        end

        size = 0
        crc = Zlib.crc32
        charge = lambda do |chunk|
          size += chunk.bytesize
          raise InvalidWorkbook, part_too_large(part) if size > MAX_UNCOMPRESSED_SHEET_XML_BYTES

          budget[:used] += chunk.bytesize
          raise InvalidWorkbook, "Workbook exceeds the maximum supported uncompressed size." if budget[:used] > MAX_UNCOMPRESSED_TOTAL_BYTES

          crc = Zlib.crc32(chunk, crc)
          block.call(chunk)
        end

        io.seek(data_start)
        expected = part.compressed_size.to_i
        consumed = 0
        while consumed < expected
          slice = io.read([ expected - consumed, COMPRESSED_INPUT_SLICE_BYTES ].min)
          raise InvalidWorkbook, DAMAGED_WORKBOOK if slice.nil? || slice.empty?

          consumed += slice.bytesize
          inflater ? inflater.inflate(slice) { |chunk| charge.call(chunk) } : charge.call(slice)
          raise InvalidWorkbook, DAMAGED_WORKBOOK if inflater&.finished? && consumed < expected
        end
        raise InvalidWorkbook, DAMAGED_WORKBOOK if inflater && !(inflater.finished? && inflater.total_in == expected)
        raise InvalidWorkbook, DAMAGED_WORKBOOK unless size == part.size.to_i && crc == part.crc.to_i
      rescue Zlib::Error
        raise InvalidWorkbook, DAMAGED_WORKBOOK
      ensure
        inflater&.close
      end

      def part_too_large(part)
        "Workbook XML entry #{echo(part.name)} exceeds the maximum supported uncompressed size."
      end

      # Finds a sheet's part in the validated copy the way Roo does: the part
      # whose name ends in workbook.xml, the one ending in workbook.xml.rels,
      # then the one ending in the sheet's relationship target (Roo matches
      # each as a pattern and takes the first). A lookup more than one part
      # satisfies is refused, so formula caches come from the part Roo shows.
      def resolve_xlsx_sheet_entry(zip, sheet_name)
        workbook_entry = sole_part(zip) { |name| name.match?(/workbook.xml$/) }
        rels_entry = sole_part(zip) { |name| name.match?(/workbook.xml.rels$/) }
        return nil unless workbook_entry && rels_entry

        workbook_doc = Nokogiri::XML(workbook_entry.get_input_stream(&:read))
        workbook_doc.remove_namespaces!
        sheet_node = workbook_doc.xpath("//sheets/sheet").find do |node|
          node["name"].to_s.strip.casecmp?(sheet_name.to_s.strip)
        end
        rel_id = sheet_node && (sheet_node["id"] || sheet_node.attributes.values.find { |attr| attr.name == "id" }&.value)
        return nil unless rel_id

        rels_doc = Nokogiri::XML(rels_entry.get_input_stream(&:read))
        rels_doc.remove_namespaces!
        rel_node = rels_doc.xpath("//Relationship").find { |node| node["Id"] == rel_id }
        target = rel_node&.[]("Target").to_s
        return nil if target.empty?

        pattern = Regexp.new("#{target}$")
        sole_part(zip) { |name| "/#{name}".match?(pattern) }
      rescue RegexpError
        raise InvalidWorkbook, DAMAGED_WORKBOOK
      end

      def sole_part(zip)
        found = zip.entries.select { |entry| yield entry.name }
        raise InvalidWorkbook, DAMAGED_WORKBOOK if found.size > 1

        found.first
      end

      def parse_cell_reference(ref)
        match = /\A([A-Z]+)(\d+)\z/i.match(ref.strip)
        return nil unless match

        col_num = match[1].upcase.each_char.reduce(0) { |acc, ch| (acc * 26) + (ch.ord - "A".ord + 1) }
        row_num = match[2].to_i
        [ row_num, col_num ]
      end

      def parse_csv
        raw_bytes = File.binread(file_path)
        text = decode_csv_text!(raw_bytes)
        csv_rows = []
        CSV.new(text).each do |csv_row|
          csv_rows << csv_row
          ensure_sheet_row_bounds!("CSV", csv_rows.length)
        end
        raise InvalidWorkbook, "CSV file is empty." if csv_rows.empty?

        column_map = resolve_headers!(csv_rows.first)
        rows = []
        csv_rows.drop(1).each_with_index do |csv_row, offset|
          row_num = offset + 2
          next if csv_row.nil? || csv_row.all? { |cell| cell.to_s.strip.empty? }

          values = column_map.transform_values { |col_index| csv_row[col_index] }
          parsed = parse_row(values, row_num: row_num)
          rows << parsed if parsed
        end

        {
          rows: rows,
          metadata: {
            format: "csv",
            schema_version: Template::SCHEMA_VERSION,
            period_start: pay_period&.start_date&.iso8601,
            period_end: pay_period&.end_date&.iso8601,
            pay_date: pay_period&.pay_date&.iso8601
          }.compact,
          warnings: []
        }
      rescue CSV::MalformedCSVError => e
        raise InvalidWorkbook, "CSV file could not be parsed: #{e.message}"
      end

      def decode_csv_text!(bytes)
        raise InvalidWorkbook, "CSV file is empty." if bytes.empty?

        text = if bytes.start_with?("\xFF\xFE".b)
          bytes.dup.force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8)
        elsif bytes.start_with?("\xFE\xFF".b)
          bytes.dup.force_encoding(Encoding::UTF_16BE).encode(Encoding::UTF_8)
        elsif bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          bytes.dup.force_encoding(Encoding::UTF_8)
        else
          bytes.dup.force_encoding(Encoding::Windows_1252).encode(Encoding::UTF_8)
        end
        text = text.delete_prefix("\uFEFF")
        if text.match?(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/)
          raise InvalidWorkbook, "CSV file contains invalid binary or control characters."
        end

        text
      rescue EncodingError
        raise InvalidWorkbook, "CSV file encoding could not be read. Export as UTF-8 CSV or XLSX."
      end

      def extract_xlsx_metadata(xlsx)
        start_name = xlsx.sheets.find { |name| name.to_s.strip.casecmp?(Template::START_SHEET) }
        return {} unless start_name

        sheet = xlsx.sheet(start_name)
        formulas = extract_xlsx_formula_cells(start_name)
        last_row = [ sheet.last_row.to_i, formulas.keys.map(&:first).max.to_i ].max
        ensure_sheet_row_bounds!(start_name, last_row)
        values = (1..last_row).each_with_object({}) do |row_num, acc|
          raw_label = read_xlsx_cell(sheet, row_num, 1, formulas, exact_numeric: false)
          label = normalize_header(raw_label)
          value = read_xlsx_cell(sheet, row_num, 2, formulas, exact_numeric: label == "company id")
          if raw_label.is_a?(FormulaCell) || value.is_a?(FormulaCell)
            raise InvalidWorkbook, "A formula on #{Template::START_SHEET} has no saved result. Recalculate and save in Excel, then upload the workbook again."
          end
          acc[label] = value if label.present?
        end

        raw_company_id = values["company id"]
        company_id = strict_positive_integer(raw_company_id)
        if company_id.nil? && !cell_blank?(raw_company_id)
          raise InvalidWorkbook, "Company ID must be a positive whole number on #{Template::START_SHEET}. Download a fresh template for this payroll."
        end

        {
          schema_version: values["schema version"].to_s.strip.presence,
          company_id: company_id,
          company_name: values["company"].to_s.strip.presence,
          period_start: parse_date(values["pay period start"]),
          period_end: parse_date(values["pay period end"]),
          pay_date: parse_date(values["pay date"]),
          pay_schedule: values["pay schedule"].to_s.strip.presence,
          overtime_mode: values["overtime mode"].to_s.strip.presence,
          tips_default: values["tip treatment default"].to_s.strip.presence
        }
      end

      def require_template_metadata!(metadata)
        return if metadata[:schema_version].present? && metadata[:company_id].present? &&
          metadata[:period_start].present? && metadata[:period_end].present?

        raise TemplateRequired, "The workbook has no #{Template::START_SHEET} sheet with this pay period and company."
      end

      def validate_metadata!(metadata)
        schema = metadata[:schema_version]
        if schema.present? && schema != Template::SCHEMA_VERSION
          raise InvalidWorkbook, "Unsupported Cornerstone workbook schema version (#{echo(schema)}). Download a fresh template for this payroll."
        end
        if company && metadata[:company_id].present? && metadata[:company_id] != company.id
          raise InvalidWorkbook, "This Cornerstone workbook belongs to another client (Company ID #{metadata[:company_id]}). Download a fresh template for #{company.name}."
        end
        if pay_period
          validate_metadata_date!(metadata[:period_start], pay_period.start_date, "start date")
          validate_metadata_date!(metadata[:period_end], pay_period.end_date, "end date")
          note_pay_date_change(metadata[:pay_date], pay_period.pay_date)
        end
      end

      # The hours period already matched; a pay date Cornerstone moved later
      # (a holiday, say) is not a reason to refuse the workbook.
      def note_pay_date_change(actual, expected)
        return if actual.blank? || expected.blank? || actual == expected

        metadata_warnings << {
          code: "pay_date_changed",
          message: "The workbook was downloaded when the pay date was #{actual.iso8601}; this payroll now pays on #{expected.iso8601}. The hours period matches, so the workbook was accepted.",
          severity: "warning"
        }
      end

      def metadata_warnings
        @metadata_warnings ||= []
      end

      def validate_metadata_date!(actual, expected, label)
        return if actual.blank? || expected.blank?
        return if actual == expected

        raise InvalidWorkbook,
              "The Cornerstone workbook #{label} is #{actual.iso8601}, but this payroll uses #{expected.iso8601}. Download a fresh template for this pay period."
      end

      def resolve_headers!(raw_headers)
        map = {}
        duplicates = []
        Array(raw_headers).each_with_index do |header, index|
          key = HEADER_MAP[normalize_header(header)]
          next unless key

          if map.key?(key)
            duplicates << header.to_s.strip
          else
            map[key] = index
          end
        end

        raise InvalidWorkbook, "Workbook contains duplicate column header(s): #{duplicates.uniq.map { |header| echo(header) }.join(', ')}." if duplicates.any?
        raise InvalidWorkbook, "Workbook is missing the required 'Employee ID' column." unless map.key?(:employee_id)
        if (map.keys & INPUT_FIELDS).empty?
          raise InvalidWorkbook, "Workbook must include payroll input columns (hours, PTO, holiday, tips, bonuses, one-time items, or loans)."
        end

        map
      end

      def parse_row(values, row_num:)
        return nil if INPUT_FIELDS.all? { |field| cell_blank?(values[field]) }

        row_errors = []
        values = values.to_h do |field, value|
          next [ field, value ] unless overlong_text?(value)

          row_errors << row_error("cell_too_long", "Row #{row_num}: #{COLUMN_LABELS.fetch(field)} is longer than #{ActiveSupport::NumberHelper.number_to_delimited(MAX_CELL_TEXT)} characters. Shorten it.")
          [ field, nil ]
        end
        raw_employee_id = values[:employee_id]
        if formula_value?(raw_employee_id)
          employee_id = nil
          row_errors << formula_error(row_num, :employee_id)
        else
          employee_id = strict_positive_integer(raw_employee_id)
          if cell_blank?(raw_employee_id)
            row_errors << row_error("missing_employee_id", "Row #{row_num}: Employee ID is required.")
          elsif employee_id.nil?
            row_errors << row_error("invalid_employee_id", "Row #{row_num}: Employee ID must be a positive whole number (got #{display_raw(raw_employee_id)}).")
          end
        end

        if formula_value?(values[:employee_name])
          employee_name = nil
          row_errors << formula_error(row_num, :employee_name)
        else
          employee_name = values[:employee_name].to_s.strip.presence
        end

        parsed_hours = {}
        HOUR_FIELDS.each do |field, label|
          value, error_entry = parse_nonnegative_decimal(values[field], row_num: row_num, field: field, label: label, money: false)
          parsed_hours[field] = value
          row_errors << error_entry if error_entry
        end

        parsed_money = {}
        MONEY_FIELDS.each do |field, label|
          value, error_entry = parse_nonnegative_decimal(values[field], row_num: row_num, field: field, label: label, money: true)
          parsed_money[field] = value
          row_errors << error_entry if error_entry
        end

        tips_already_paid, tip_bool_error = parse_strict_yes_no(values[:tips_already_paid], row_num: row_num)
        row_errors << tip_bool_error if tip_bool_error

        components, component_errors = parse_one_time_item(values, row_num: row_num)
        row_errors.concat(component_errors)

        if formula_value?(values[:notes])
          notes = nil
          row_errors << formula_error(row_num, :notes)
        else
          notes = values[:notes].to_s.strip.presence
        end

        {
          row_number: row_num,
          employee_id: employee_id,
          raw_employee_id: normalized_raw_employee_id(raw_employee_id),
          employee_name: employee_name,
          week1_hours: parsed_hours[:week1_hours],
          week2_hours: parsed_hours[:week2_hours],
          regular_hours: parsed_hours[:regular_hours],
          overtime_hours: parsed_hours[:overtime_hours],
          pto_hours: parsed_hours[:pto_hours],
          holiday_hours: parsed_hours[:holiday_hours],
          tips: parsed_money[:tips],
          tips_already_paid: tips_already_paid,
          bonus: parsed_money[:bonus],
          loan_deduction: parsed_money[:loan_deduction],
          payroll_components: components,
          notes: notes,
          parse_errors: row_errors
        }
      end

      def parse_one_time_item(values, row_num:)
        raw_type = values[:one_time_item_type]
        raw_label = values[:one_time_item_label]
        raw_amount = values[:one_time_item_amount]
        return [ [], [] ] if cell_blank?(raw_type) && cell_blank?(raw_label) && cell_blank?(raw_amount)

        errors = []
        if formula_value?(raw_type)
          errors << formula_error(row_num, :one_time_item_type)
          rule = nil
          type_token = ""
        else
          type_token = raw_type.to_s.strip.upcase
          rule = COMPONENT_TYPES[type_token]
          if type_token.empty?
            errors << row_error("missing_one_time_item_type", "Row #{row_num}: One-Time Item Type is required when entering a one-time item.")
          elsif rule.nil?
            errors << row_error(
              "invalid_one_time_item_type",
              "Row #{row_num}: Unsupported One-Time Item Type #{display_raw(raw_type)}. Allowed: #{COMPONENT_TYPES.keys.join(', ')}."
            )
          end
        end

        if formula_value?(raw_label)
          errors << formula_error(row_num, :one_time_item_label)
        end

        amount, amount_error = parse_nonnegative_decimal(raw_amount, row_num: row_num, field: :one_time_item_amount, label: "One-Time Item Amount", money: true)
        if amount_error
          errors << amount_error
        elsif amount.nil? || !amount.positive?
          errors << row_error("invalid_one_time_item_amount", "Row #{row_num}: One-Time Item Amount must be greater than zero.")
        end

        return [ [], errors ] if errors.any?

        label = raw_label.to_s.strip.presence || rule.fetch(:default_label)
        component = {
          component_type: type_token,
          label: label,
          amount: amount,
          kind: rule.fetch(:kind),
          tax_treatment: rule.fetch(:tax_treatment),
          category: rule.fetch(:default_category),
          reporting_group: nil,
          payee_name: rule.fetch(:kind) == "deduction" ? label : nil,
          effective_pay_date: pay_period&.pay_date&.iso8601,
          source: "cornerstone_workbook",
          notes: formula_value?(values[:notes]) ? nil : values[:notes].to_s.strip.presence
        }

        [ [ component ], [] ]
      end

      def parse_nonnegative_decimal(raw, row_num:, field:, label:, money:)
        return [ nil, nil ] if cell_blank?(raw)

        if formula_value?(raw)
          return [ nil, formula_error(row_num, field, label: label) ]
        end

        if raw == true || raw == false
          return [ nil, row_error("invalid_#{field}", "Row #{row_num}: #{label} must be a non-negative number, not a boolean (#{raw.inspect}).") ]
        end
        if raw.is_a?(ClockCell)
          return [ nil, row_error("clock_value_#{field}", clock_cell_message(row_num, label, raw.display, money: money)) ]
        end

        parsed = case raw
        when Integer
          BigDecimal(raw.to_s)
        when BigDecimal
          raw
        when NumericXmlValue
          parse_numeric_xml_decimal(raw.raw)
        when String
          parse_strict_decimal_string(raw, money: money)
        else
          nil
        end

        if parsed.nil? || !parsed.finite?
          return [ nil, row_error("invalid_#{field}", invalid_number_message(row_num, label, raw, money: money)) ]
        end

        if parsed.negative?
          code = HOUR_FIELDS.key?(field) ? "negative_hours" : "negative_amount"
          return [ nil, row_error(code, "Row #{row_num}: #{label} cannot be negative (got #{parsed.to_s('F')}).") ]
        end

        rounded = parsed.round(2)
        max_value = money ? MAX_MONEY_VALUE : MAX_HOURS_VALUE
        if rounded > max_value
          return [
            nil,
            row_error(
              "value_out_of_range",
              "Row #{row_num}: #{label} exceeds the maximum allowed value of #{format('%.2f', max_value)} (got #{rounded.to_s('F')})."
            )
          ]
        end

        [ rounded, nil ]
      end

      # :time, :date or :datetime when the cell's number format shows a clock
      # time or date (h:mm, [h]:mm, h:mm:ss, m/d/yyyy, ...); nil otherwise.
      def clock_format_type(sheet, row_num, col_num)
        type = Roo::Excelx::Format.to_type(sheet.excelx_format(row_num, col_num).to_s)
        type if CLOCK_CELL_TYPES.include?(type)
      rescue StandardError
        nil
      end

      # Shows the stored day fraction the way the client typed it: 0.3125 -> "7:30",
      # 0.31285 -> "7:30:30", 1.5 -> "36:00", 46341 -> "11/15/2026".
      def clock_display(raw, type)
        value = BigDecimal(raw.to_s.strip, exception: false)
        return echo(raw.to_s.strip) unless value&.finite?

        if type == :time || (type == :datetime && value < 1)
          seconds = (value * 86_400).round
          shown = "#{seconds / 3600}:#{format('%02d', (seconds % 3600) / 60)}"
          return seconds % 60 == 0 ? shown : "#{shown}:#{format('%02d', seconds % 60)}"
        end

        (EXCEL_EPOCH + value.floor).strftime("%-m/%-d/%Y")
      end

      def clock_cell_message(row_num, label, display, money:)
        shown = display.presence ? " (#{display})" : ""
        return "Row #{row_num}: #{label}#{shown} was saved by Excel as a date or time, not an amount. Type just the amount, like 45.50." if money

        decimal = clock_text_to_decimal(display)
        example = decimal ? "type #{decimal} for #{display}" : "type 7.5 for 7 hours 30 minutes"
        "Row #{row_num}: #{label}#{shown} was saved by Excel as a clock time or date, not a number of hours. Enter hours as a decimal: #{example}."
      end

      def invalid_number_message(row_num, label, raw, money:)
        text = raw.is_a?(String) ? raw.strip : nil
        if !money && text && (decimal = clock_text_to_decimal(text))
          return "Row #{row_num}: #{label} \"#{echo(text)}\" looks like hours and minutes. Enter hours as a decimal: type #{decimal} instead."
        end

        example = money ? "an amount like 45.50" : "a number of hours like 8 or 7.5"
        "Row #{row_num}: #{label} must be #{example} (got #{display_raw(raw)})."
      end

      # "7:30" -> "7.5", "8:15" -> "8.25", "7:30:30" -> "7.51"; nil when the
      # text is not hours:minutes(:seconds).
      def clock_text_to_decimal(text)
        match = CLOCK_TEXT_PATTERN.match(text.to_s.strip)
        return nil unless match

        hours = BigDecimal(match[1]) + (BigDecimal(match[2]) / 60) + (BigDecimal(match[3] || "0") / 3600)
        hours.round(2).to_s("F").sub(/\.0\z/, "")
      end

      def parse_numeric_xml_decimal(raw)
        token = raw.to_s.strip
        return nil if token.empty?

        BigDecimal(token, exception: false)
      end

      def parse_strict_decimal_string(raw, money:)
        cleaned = raw.strip
        return nil if cleaned.empty?

        if money
          cleaned = cleaned.sub(/\A\$/, "").strip
          if cleaned.include?(",")
            return nil unless cleaned.match?(GROUPED_MONEY_PATTERN)

            cleaned = cleaned.delete(",")
          end
        end

        return nil unless cleaned.match?(STRICT_NUMBER_PATTERN)

        BigDecimal(cleaned, exception: false)
      end

      def parse_strict_yes_no(raw, row_num:)
        return [ nil, nil ] if cell_blank?(raw)
        return [ nil, formula_error(row_num, :tips_already_paid) ] if formula_value?(raw)

        if raw.is_a?(String)
          token = raw.strip.upcase
          return [ true, nil ] if token == "YES"
          return [ false, nil ] if token == "NO"
        end

        [
          nil,
          row_error(
            "invalid_tips_already_paid",
            "Row #{row_num}: Tips Already Paid must be YES, NO, or blank (got #{display_raw(raw)})."
          )
        ]
      end

      def strict_positive_integer(raw)
        return nil if cell_blank?(raw) || raw == true || raw == false || formula_value?(raw)

        case raw
        when Integer
          raw.positive? ? raw : nil
        when BigDecimal
          return nil unless raw.finite? && raw.positive? && raw.frac.zero?

          raw.to_i
        when NumericXmlValue
          decimal = parse_numeric_xml_decimal(raw.raw)
          return nil unless decimal&.finite? && decimal.positive? && decimal.frac.zero?

          decimal.to_i
        when String
          token = raw.strip
          return token.to_i if token.match?(/\A[1-9]\d*\z/)

          nil
        else
          nil
        end
      end

      def formula_value?(value)
        return true if value.is_a?(FormulaCell)
        return value.lstrip.start_with?("=") if extension == ".csv" && value.is_a?(String)

        false
      end

      def formula_error(row_num, field, label: COLUMN_LABELS[field] || field.to_s.humanize)
        if extension == ".xlsx"
          return row_error(
            "formula_value_unavailable",
            "Row #{row_num}: #{label} has a formula without a usable saved result. Recalculate and save in Excel, or enter the value directly."
          )
        end

        row_error(
          "formula_not_allowed",
          "Row #{row_num}: #{label} cannot contain a spreadsheet formula. Enter a plain value instead."
        )
      end

      def normalized_raw_employee_id(raw)
        case raw
        when FormulaCell
          "=#{raw.expression}"
        when NumericXmlValue
          raw.raw
        when String
          raw.strip
        else
          raw
        end
      end

      def display_raw(raw)
        case raw
        when FormulaCell
          "\"=#{echo(raw.expression)}\""
        when NumericXmlValue
          echo(raw.raw).inspect
        when String
          echo(raw).inspect
        else
          echo(raw.inspect)
        end
      end

      # Input repeated back in a message is kept short.
      def echo(text)
        text = text.to_s
        text.length > MAX_ECHOED_TEXT ? "#{text[0, MAX_ECHOED_TEXT]}…" : text
      end

      def overlong_text?(value)
        text = case value
        when String then value
        when NumericXmlValue then value.raw
        when FormulaCell then value.expression
        end
        text.to_s.length > MAX_CELL_TEXT
      end

      def parse_date(value)
        return nil if cell_blank?(value)
        return value if value.is_a?(Date) && !value.is_a?(DateTime)
        return value.to_date if value.respond_to?(:to_date) && !value.is_a?(String)

        Date.iso8601(value.to_s.strip)
      rescue Date::Error
        begin
          Date.parse(value.to_s.strip)
        rescue Date::Error
          nil
        end
      end

      def cell_blank?(value)
        return true if value.nil?
        return false if value.is_a?(FormulaCell) || value.is_a?(ClockCell)
        return value.raw.strip.empty? if value.is_a?(NumericXmlValue)
        return value.strip.empty? if value.is_a?(String)

        false
      end

      def normalize_header(value)
        value.to_s.strip.downcase.gsub(/\s+/, " ")
      end

      def row_error(code, message)
        { code: code, message: message, severity: "error" }
      end
    end
  end
end
