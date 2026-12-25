# frozen_string_literal: true

require "csv"
require "digest"
require "zip"

module CertifiedPayroll
  # One weekly report as a contractor-portal upload file
  # (docs/certified-payroll/BUILD_PLAN.md CP-2.2, SPEC.md §6 item 3), in the
  # portal's current format (PortalFormats) translated through the project's
  # portal mapping.
  #
  # Every figure comes from the report's frozen calculation_snapshot, as
  # printed on the WH-347; nothing is recalculated, so the files tie to the
  # report. The only values read from anywhere else are the personal
  # details a mapping has opted into (SR-14): the snapshot deliberately never
  # holds a full SSN or an address (CP-1.6), so they are read from the
  # company's own employee records by the snapshot's employee ids. Without
  # the opt-in no such column exists and workers are identified only by the
  # snapshot's worker ID (XXX-XX-#### or W-…).
  #
  # Output is deterministic: rows in report order, fixed file names, UTF-8
  # with CRLF line ends and no byte-order mark, and ZIP entries stamped with
  # the week's ending date, so the same report gives byte-identical bytes.
  # A week with more rows than the mapping's max_rows_per_file splits into
  # several files, each with the header row; rows are never split or
  # repeated. Columns (7B), (8) and (9) (All Work gross, deductions, net) are
  # on each worker's first row only, as on the WH-347, so the column totals
  # equal the report's.
  #
  # Cells a spreadsheet would read as a formula (starting with = + - @, a
  # tab, CR or LF, or their full-width forms) get a leading apostrophe;
  # plain numbers, negative ones included, are left as they are.
  class PortalExport
    VERSION = "portal-export-v1"
    CONTENT_TYPES = { "csv" => "text/csv; charset=utf-8", "zip" => "application/zip" }.freeze
    NUMBER = /\A-?\d+(?:\.\d+)?\z/
    FORMULA_START = /\A[=+\-@\t\r\n＝＋－＠]/
    EXPORTABLE_STATUSES = %w[draft ready_for_signature signed submitted].freeze

    SUPERSEDED_MESSAGE = "This report was replaced by a revision, so it can't be exported. Export the latest revision instead."
    OUTDATED_MESSAGE = "This report was built before exports existed. Rebuild it to export it " \
      "(reopen it first, or build a new revision if it was signed or submitted)."

    class Refused < StandardError; end

    # Codes the mapping doesn't translate yet; details lists each one for the page.
    class Unmapped < StandardError
      attr_reader :details

      def initialize(details)
        @details = details
        super("Map every classification and deduction on this report before exporting: " \
          "#{details.map { |detail| detail.fetch(:label) }.join('; ')}.")
      end
    end

    OutputFile = Data.define(:name, :bytes, :rows)

    # Why the report can't be exported at all (before any mapping is read), or nil.
    def self.unavailable_reason(report)
      return SUPERSEDED_MESSAGE if report.status == "superseded"
      return "This report can't be exported in its current status." unless EXPORTABLE_STATUSES.include?(report.status)
      return OUTDATED_MESSAGE if Wh347Pdf.unprintable_reason(report)

      nil
    end

    attr_reader :report, :mapping, :report_format, :exported_at

    # exported_at never reaches the file bytes. It goes in the audit entry
    # and, only when personal details are included, in the file name: those
    # values come from live employee records, so two such exports can differ.
    def initialize(report:, mapping:, exported_at: Time.current)
      @report = report
      @mapping = mapping
      @exported_at = exported_at.utc
      @snapshot = report.calculation_snapshot
      @report_format = PortalFormats.current!(mapping.portal_type)
    end

    def pii_included?
      mapping.include_pii && report_format.pii_opt_in
    end

    def headers
      pii_included? ? report_format.headers + report_format.pii_headers : report_format.headers
    end

    def files
      @files ||= build_files
    end

    # The download: the single CSV, or a ZIP holding every part.
    def bytes
      @bytes ||= files.one? ? files.first.bytes : zip_bytes
    end

    def filename
      files.one? ? files.first.name : "#{base_name}.zip"
    end

    def content_type
      CONTENT_TYPES.fetch(files.one? ? report_format.file_extension : "zip")
    end

    def row_count
      files.sum(&:rows)
    end

    # Digests and counts only: safe for the audit log (no worker data).
    def audit_metadata
      {
        format: report_format.key, renderer: VERSION, portal_type: mapping.portal_type, mapping_id: mapping.id,
        status: report.status, rows: row_count, files: files.size, max_rows_per_file: mapping.max_rows_per_file,
        pii_included: pii_included?, exported_at: exported_at.iso8601, snapshot_sha256: report.snapshot_sha256,
        file_sha256s: files.map { |file| Digest::SHA256.hexdigest(file.bytes) }, download_sha256: Digest::SHA256.hexdigest(bytes),
        project_id: report.project_id
      }
    end

    private

    attr_reader :snapshot

    def build_files
      reason = self.class.unavailable_reason(report)
      raise Refused, reason if reason
      raise Refused, "This mapping belongs to another project." unless mapping.project_id == report.project_id && mapping.company_id == report.company_id

      check_mapped!
      lines = csv_rows
      chunks = lines.empty? ? [ [] ] : lines.each_slice(mapping.max_rows_per_file).to_a
      chunks.each_with_index.map do |chunk, index|
        OutputFile.new(name: part_name(index + 1, chunks.size), bytes: csv_bytes(chunk), rows: chunk.size)
      end
    end

    def rows
      @rows ||= Array(snapshot["rows"]).sort_by { |row| row.fetch("entry_number") }
    end

    def workers
      @workers ||= Array(snapshot["workers"]).index_by { |worker| worker.fetch("employee_id") }
    end

    def other_items(worker)
      Array(worker&.dig("all_work", "deductions", "other"))
    end

    def check_mapped!
      details = []
      rows.uniq { |row| row.fetch("classification_id") }.each do |row|
        entry = mapping.classification_mapping(row.fetch("classification_id"))
        next if entry && entry["portal_craft"].to_s.strip.present?

        details << { kind: "classification", key: row.fetch("classification_id").to_s,
                     label: "Classification #{row['classification_code']} (#{row['classification_name']})" }
      end
      workers.values.flat_map { |worker| other_items(worker).map { |item| item.fetch("label") } }.uniq.sort.each do |label|
        details << { kind: "deduction", key: label, label: "Deduction “#{label}”" } unless mapping.deduction_code(label)
      end
      raise Unmapped, details if details.any?
    end

    def csv_rows
      seen = Set.new
      pii = pii_included? ? pii_by_employee : {}
      rows.map do |row|
        worker = workers[row.fetch("employee_id")]
        first = seen.add?(row.fetch("employee_id"))
        entry = mapping.classification_mapping(row.fetch("classification_id"))
        line = [
          report_format.key, mapping.portal_project_code, mapping.portal_contractor_id, snapshot.dig("project", "code"),
          report.payroll_sequence_number, report.revision_number, report.status, report.final_report ? "Yes" : "No",
          snapshot["week_starting_on"], snapshot["week_ending_on"], row.fetch("entry_number"),
          worker&.dig("worker_identifier"), worker&.dig("last_name"), worker&.dig("first_name"), worker&.dig("middle_initial"),
          row["apprentice"] ? "RA" : "J", row["apprentice"] ? row["apprentice_level"] : nil,
          entry["portal_craft"].to_s.strip, entry["portal_classification"].to_s.strip.presence, row["classification_code"]
        ]
        line.concat(day_cells(row))
        line.concat([ row["st_hours"], row["ot_hours"], row["basic_rate"], row["ot_rate"], row["fringe_credit_total"],
                      row["cash_in_lieu_total"], row["project_gross"] ])
        line.concat(first ? all_work_cells(worker) : Array.new(8))
        line.concat(pii.fetch(row.fetch("employee_id"), Array.new(report_format.pii_headers.size))) if pii_included?
        line
      end
    end

    def day_cells(row)
      days = Array(row["daily"])
      (0...7).flat_map do |index|
        day = days[index]
        day ? [ day["date"], day["st_hours"], day["ot_hours"] ] : [ nil, nil, nil ]
      end
    end

    # (7B), (8) and (9) from the frozen All Work figures. "Other Deductions" adds up the itemized amounts the
    # snapshot already holds; the detail names each with its portal code.
    def all_work_cells(worker)
      all_work = worker&.fetch("all_work", nil)
      return Array.new(8) unless all_work

      deductions = all_work.fetch("deductions")
      others = other_items(worker)
      other_total = others.sum(BigDecimal("0")) { |item| BigDecimal(item.fetch("amount")) }
      detail = others.map { |item| "#{mapping.deduction_code(item.fetch('label'))}=#{item.fetch('amount')}" }.join("; ")
      [ all_work["gross"], deductions["withholding_tax"], deductions["social_security_tax"], deductions["medicare_tax"],
        format("%.2f", other_total), detail, deductions["total"], all_work["net"] ]
    end

    # Opted in only: read by the snapshot's employee ids, within the report's own company.
    def pii_by_employee
      ids = workers.keys
      Employee.where(company_id: report.company_id, id: ids).to_h do |employee|
        digits = employee.ssn_digits.to_s
        ssn = digits.length == 9 ? "#{digits[0, 3]}-#{digits[3, 2]}-#{digits[5, 4]}" : digits
        [ employee.id, [ ssn, employee.address_line1, employee.address_line2, employee.city, employee.state, employee.zip,
                         employee.phone, employee.email ] ]
      end
    end

    def csv_bytes(chunk)
      text = CSV.generate(row_sep: "\r\n", encoding: "UTF-8") do |csv|
        csv << headers
        chunk.each { |line| csv << line.map { |value| cell(value) } }
      end
      text.encode("UTF-8").b
    end

    # nil stays an empty, unquoted cell.
    def cell(value)
      return nil if value.nil?

      text = value.to_s.encode("UTF-8")
      return text if text.match?(NUMBER)

      text.match?(FORMULA_START) ? "'#{text}" : text
    end

    def zip_bytes
      week_end = report.week_ending_on
      stamp = Zip::DOSTime.new(week_end.year, week_end.month, week_end.day, 0, 0, 0)
      Zip::OutputStream.write_buffer(StringIO.new) do |zip|
        files.each do |file|
          zip.put_next_entry(Zip::Entry.new("", file.name, time: stamp))
          zip.write(file.bytes)
        end
      end.string.b
    end

    def base_name
      code = ActiveSupport::Inflector.transliterate(snapshot.dig("project", "code").to_s).gsub(/[^A-Za-z0-9-]+/, "_")
        .gsub(/\A[_-]+|[_-]+\z/, "").first(40).presence || "Project"
      revision = report.revision_number.positive? ? "_Rev#{report.revision_number}" : ""
      suffix = %w[signed submitted].include?(report.status) ? "" : "_DRAFT"
      "Certified_#{code}_Payroll_#{report.payroll_sequence_number}#{revision}_week_ending_#{report.week_ending_on.iso8601}_" \
        "#{report_format.key}#{suffix}#{pii_stamp}"
    end

    # Personal details are read live, so each such file carries its export time.
    def pii_stamp
      pii_included? ? "_PII_exported_#{exported_at.strftime('%Y%m%dT%H%M%SZ')}" : ""
    end

    def part_name(index, count)
      part = count > 1 ? "_part_#{index}_of_#{count}" : ""
      "#{base_name}#{part}.#{report_format.file_extension}"
    end
  end
end
