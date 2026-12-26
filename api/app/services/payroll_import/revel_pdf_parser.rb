# frozen_string_literal: true

module PayrollImport
  # Parses Revel POS payroll PDF reports
  #
  # Example PDF structure (fixed-width columns):
  #      Employee                            Role               Ext. ID               Wage            Regular h.          Overtime h.        Doubletime h.                Regular            Overtime           Doubletime           Total Hours                  Total                 Fees
  #      Benson, Calra R.                        -                     -                    -               40.00                      -                     -             600.00                       -                    -              40.00               600.00                      -
  #
  # Returns array of hashes with:
  # - employee_name (string): "Benson, Calra R."
  # - regular_hours (decimal): 40.00
  # - overtime_hours (decimal): 0.0
  # - regular_pay (decimal): 600.00
  # - overtime_pay (decimal): 0.0
  # - total_hours (decimal): 40.00
  # - total_pay (decimal): 600.00
  class RevelPdfParser
    EMPLOYEE_PREFIX_WIDTH = 40
    HEADER = /Employee.*?(Role.*?)?Ext\. ID.*Wage.*Regular h\./i
    PAYROLL_COLUMNS = %i[
      regular_hours overtime_hours doubletime_hours regular_pay overtime_pay
      doubletime_pay total_hours total_pay fees
    ].freeze
    PAYROLL_VALUE = /-|(?:\d+|\d{1,3}(?:,\d{3})+)\.\d{2}/
    PAYROLL_TAIL = /(?<=\s)(#{PAYROLL_VALUE}(?:\s+#{PAYROLL_VALUE}){8})\s*\z/

    class << self
      # Parse PDF file and return array of employee records
      # @param file_path [String] path to PDF file
      # @return [Array<Hash>] parsed employee records
      def parse(file_path)
        new(file_path).parse
      end

      def parse_with_metadata(file_path, source_name: nil)
        new(file_path).parse_with_metadata(source_name: source_name)
      end

      # Parse PDF from file upload (ActiveStorage blob or Tempfile)
      # @param file [File, Tempfile, ActionDispatch::Http::UploadedFile]
      # @return [Array<Hash>] parsed employee records
      def parse_file(file)
        parse_file_with_metadata(file).fetch(:rows)
      end

      def parse_file_with_metadata(file)
        source_name = file.respond_to?(:original_filename) ? file.original_filename.to_s : nil
        return parse_with_metadata(file.path, source_name: source_name) if file.respond_to?(:path)

        tempfile = save_to_temp(file)
        begin
          parse_with_metadata(tempfile.path, source_name: source_name)
        ensure
          tempfile.unlink if tempfile
        end
      end

      # The dates the report itself prints, so a renamed file still shows its
      # real period; the file name only when the text has none. nil when
      # neither says.
      def report_period(file)
        source_name = file.respond_to?(:original_filename) ? file.original_filename.to_s : nil
        return new(file.path).report_period(source_name: source_name) if file.respond_to?(:path)

        tempfile = save_to_temp(file)
        begin
          new(tempfile.path).report_period(source_name: source_name)
        ensure
          tempfile.unlink if tempfile
        end
      end

      private

      def save_to_temp(file)
        tempfile = Tempfile.new([ "upload", ".pdf" ])
        tempfile.binmode
        tempfile.write(file.read)
        tempfile.close
        tempfile
      end
    end

    def initialize(file_path)
      @file_path = file_path
      validate_file!
    end

    def parse
      parse_with_metadata.fetch(:rows)
    end

    def parse_with_metadata(source_name: nil)
      text = extract_text
      lines = text.split("\n")

      header_index = find_header_line(lines)
      unless header_index
        raise ArgumentError, "We couldn’t find the Revel payroll table. Export the Payroll report from Revel and upload the original PDF."
      end

      employee_lines = find_employee_lines(lines, header_index)
      has_role = lines[header_index].match(HEADER)[1].present?
      {
        rows: parse_employee_lines(employee_lines, has_role: has_role),
        metadata: {
          period: detect_period(text, source_name.presence || File.basename(file_path)),
          source_name: source_name.presence || File.basename(file_path)
        }
      }
    end

    def report_period(source_name: nil)
      detect_period(extract_text, nil) || detect_period(nil, source_name)
    end

    private

    attr_reader :file_path

    def validate_file!
      raise ArgumentError, "File not found. Upload the Revel PDF again." unless File.exist?(file_path)
      raise ArgumentError, "File is not a PDF" unless file_path.match?(/\.pdf\z/i)
    end

    def extract_text
      reader = PDF::Reader.new(file_path)
      reader.pages.map(&:text).join("\n")
    end

    def detect_period(text, source_name)
      candidates = [ source_name.to_s, text.to_s ]
      candidates.each do |candidate|
        # Revel names files like payroll_2026-10-19_00-00_to_2026-11-01_23-59.pdf.
        iso_match = candidate.match(/(?<start>20\d{2}[-_]\d{2}[-_]\d{2}).{0,40}?(?:to|through|thru|[-–—])[\s_]*(?<finish>20\d{2}[-_]\d{2}[-_]\d{2})/i)
        if iso_match
          return {
            start_date: Date.parse(iso_match[:start].tr("_", "-")).iso8601,
            end_date: Date.parse(iso_match[:finish].tr("_", "-")).iso8601
          }
        end

        us_match = candidate.match(/(?<start>\d{1,2}\/\d{1,2}\/\d{2,4}).{0,40}?(?:to|through|thru|[-–—])\s*(?<finish>\d{1,2}\/\d{1,2}\/\d{2,4})/i)
        if us_match
          return {
            start_date: us_date(us_match[:start]).iso8601,
            end_date: us_date(us_match[:finish]).iso8601
          }
        end
      end

      nil
    rescue Date::Error
      nil
    end

    # Revel prints US month/day/year. Date.parse reads 10/19/2026 as day/month
    # and fails, and would silently turn 11/01/2026 into January 11.
    def us_date(value)
      Date.strptime(value, value.split("/").last.length == 2 ? "%m/%d/%y" : "%m/%d/%Y")
    end

    # Find the line containing column headers
    def find_header_line(lines)
      lines.each_with_index do |line, idx|
        return idx if line.match?(HEADER)
      end
      nil
    end

    # Find lines that look like employee data rows
    # Skip header, footer, and empty lines
    def find_employee_lines(lines, header_index)
      employee_lines = []
      i = header_index + 1

      while i < lines.length
        line = lines[i]

        # Skip empty lines
        if line.strip.empty?
          i += 1
          next
        end

        # Check if this looks like a total/footer line
        # Only break on a real totals line (has "Totals" AND multiple numbers)
        if line.match?(/^\s*Totals/i)
          # Check if it has payroll numbers (not just header)
          if line.match?(/\d+\.\d{2}/)
            break  # This is the real totals line, stop processing
          end
          # Otherwise continue (might be a header)
        end

        # Extract employee name portion
        name_part = employee_prefix(line)

        # Check if this line has payroll data
        has_numbers = line.match?(/\d+\.\d{2}/)

        # Case 1: Line has a name and numbers - could be complete or need next line's name
        if has_numbers && name_part.match?(/[A-Za-z]/)
          # Check if name ends with comma (like "Bennett,") - might need first name from next line
          if name_part.end_with?(",") && i + 1 < lines.length
            next_name = employee_prefix(lines[i+1])
            # If next line has text but no numbers, it's probably the first name
            if next_name.match?(/[A-Za-z]/) && !lines[i+1].match?(/\d+\.\d{2}/)
              # Merge: "Bennett," + "Zachary" = "Bennett, Zachary"
              combined_name = "#{name_part} #{next_name}".strip
              combined_line = replace_employee_prefix(line, combined_name)
              employee_lines << combined_line
              i += 2  # Skip both lines
              next
            end
          end

          # Regular complete line
          employee_lines << line
          i += 1

        # Case 2: Line has name but no numbers - could be first part of multi-line name
        elsif name_part.match?(/[A-Za-z]/) && !has_numbers
          # Check if this is a name containing comma (e.g., "Bennett," or "Foster, Camille")
          # Could be start of multi-line name
          if (name_part.end_with?(",") || name_part.include?(",")) && i + 1 < lines.length
            next_line = lines[i+1]
            next_has_numbers = next_line.match?(/\d+\.\d{2}/)
            next_name = employee_prefix(next_line)

            if next_has_numbers && next_name.match?(/[A-Za-z]/)
              # Next line has first name and numbers - merge
              combined_name = "#{name_part} #{next_name}".strip
              combined_line = replace_employee_prefix(next_line, combined_name)
              employee_lines << combined_line
              i += 2
              next
            end
          end

          # Couldn't determine - skip this line
          i += 1

        else
          # Doesn't look like employee data
          i += 1
        end
      end

      employee_lines
    end

    # Parse individual employee lines into structured data
    def parse_employee_lines(lines, has_role:)
      lines.filter_map do |line|
        parse_employee_line(line, has_role: has_role)
      end
    end

    def normalize_name(name)
      return "" if name.nil?

      # Remove extra whitespace
      name = name.gsub(/\s+/, " ").strip

      # Fix trailing commas: "Navarro, Hannah," -> "Navarro, Hannah"
      name = name.sub(/,\s*$/, "") if name.end_with?(",")

      # Fix double commas: "Navarro, Hannah, Ellis" -> "Navarro, Hannah Ellis"
      # Actually this might be "Last, First Middle" which is fine

      # Revel payroll rows are in "Last, First" format.
      # If comma is missing due to extraction noise, do NOT invert tokens here;
      # leave as-is and let NameMatcher fuzzy logic resolve safely.

      name
    end

    def employee_prefix(line)
      line[0...EMPLOYEE_PREFIX_WIDTH].strip.split(/\s{2,}/, 2).first.to_s
    end

    def replace_employee_prefix(line, name)
      line.sub(/\A\s*#{Regexp.escape(employee_prefix(line))}/, name)
    end

    def parse_employee_line(line, has_role:)
      parsed = parse_columns(line, has_role: has_role)
      employee = normalize_name(parsed&.fetch(:employee) || employee_prefix(line))
      return if employee.blank? || employee.match?(/\Atotals?\b/i)
      return unless employee.include?(",") || employee.include?(" ")

      return { employee_name: employee, unreadable_hours: true } unless parsed

      values = parsed.except(:employee)
      # A second independent total helps detect shifted columns. Treat a dash
      # as zero, including on rows that report hours with no pay.
      pay_gap = values[:total_pay] - values.values_at(:regular_pay, :overtime_pay, :doubletime_pay).sum
      {
        employee_name: employee,
        regular_hours: values[:regular_hours].to_f,
        overtime_hours: values[:overtime_hours].to_f,
        doubletime_hours: values[:doubletime_hours],
        regular_pay: values[:regular_pay].to_f,
        overtime_pay: values[:overtime_pay].to_f,
        doubletime_pay: values[:doubletime_pay],
        total_hours: values[:total_hours].to_f,
        total_pay: values[:total_pay].to_f,
        hourly_rate: calculate_hourly_rate(values),
        unreadable_hours: pay_gap.abs > BigDecimal("0.01")
      }
    end

    def parse_columns(line, has_role:)
      match = line.match(PAYROLL_TAIL)
      return unless match

      # PDF text spacing varies. The nine payroll cells always follow the
      # employee, optional Role, Ext. ID and Wage. Require those leading
      # fields so a missing payroll cell can't pull Wage into the hours.
      employee, *details = match.pre_match.strip.split(/\s{2,}/)
      details = details.first.split if details.one?
      expected = has_role ? 3 : 2
      return unless details.length == expected && details.last.match?(/\A(?:#{PAYROLL_VALUE})\z/)

      values = match[1].split.map { |token| token == "-" ? 0.to_d : BigDecimal(token.delete(",")) }
      PAYROLL_COLUMNS.zip(values).to_h.merge(employee: employee)
    end

    def calculate_hourly_rate(values)
      return nil if values[:total_hours].to_f.zero? || values[:total_pay].to_f.zero?
      values[:total_pay].to_f / values[:total_hours].to_f
    end
  end
end
