# frozen_string_literal: true

module CertifiedPayroll
  # Draws one weekly certified payroll report on the official Form WH-347
  # (docs/certified-payroll/BUILD_PLAN.md CP-1.6, SPEC.md §6 item 1), format
  # wh347_2025_01 in ReportFormats.
  #
  # Everything printed comes from the report's frozen calculation_snapshot
  # (ReportBuilder) and the report row itself (number, revision, status,
  # Final); nothing is recalculated and no employee, company or project
  # record is read, so a later edit to a name or address never changes a
  # report already built. A snapshot older than schema version 2, or one
  # missing the frozen display fields, is refused (SnapshotOutdated): the
  # report has to be rebuilt first. The company is read only for the demo
  # footer.
  #
  # Pages, in order:
  #   1. Page 1 of the form, eight worker rows a sheet, repeated as needed
  #      (each repeat carries the full header).
  #   2. Page 2, the Statement of Compliance, with its boxes, the hourly
  #      credit for fringe benefits table and the additional remarks.
  #   3. Continuation pages, only when needed: full labor classification
  #      names too long for column 3 (the cell shows the code and names the
  #      note), itemized "Other" deductions
  #      for workers with more items than the form's one "Other" column (the
  #      row shows the total and names the note), fringe credit rows past the
  #      table's eight, and remarks too long for their box.
  #
  # The worker identifier is the snapshot's: the last four SSN digits
  # (XXX-XX-1234) or a company-scoped worker ID (WorkerId), never the global
  # employees.id. No worker address, phone, email, date of birth or full SSN
  # is read, so none can print.
  #
  # A superseded revision carries a SUPERSEDED watermark. An unsigned report
  # carries a DRAFT watermark; the wet-signature download (wet_draft: true)
  # says it needs an ink signature. Signing (CP-1.7, SigningCeremony) draws
  # with a Stamp: the certifying official's name, title, date, phone and email
  # and the boxes they confirmed on page 2, a verification footer on every
  # page, and no watermark. The signed PDF is drawn once, stored, and every
  # later download of the signed report sends those stored bytes.
  #
  # Nothing is cut short: every string drawn is checked as printable first,
  # continuation pages are laid out by measured height (a block taller than a
  # page splits across pages), and a value that still doesn't fit its box
  # refuses the download (DoesNotFit) instead of printing part of it.
  class Wh347Pdf < OfficialPdfOverlay
    # A value or layout that can't be printed whole. The message says what to shorten.
    class DoesNotFit < StandardError; end
    # A snapshot built before the WH-347's display fields were frozen into it.
    class SnapshotOutdated < StandardError; end

    # What signing prints: the signer block on page 2 and the footer on every page.
    Stamp = Struct.new(:name, :title, :phone, :email, :signed_at, :reference, :digest, :boxes, keyword_init: true) do
      def guam_time = signed_at.in_time_zone(Reports::TIME_ZONE)

      def footer
        "Signed electronically by #{name}, #{title} on #{guam_time.strftime('%m/%d/%Y %H:%M')} Guam time " \
          "(#{signed_at.utc.strftime('%Y-%m-%d %H:%M')} UTC) · Signature ##{reference} · SHA-256 #{digest} · Auth: MFA (second factor)"
      end
    end

    MIN_SCHEMA_VERSION = 2
    REBUILD_MESSAGE = "This report was built before the WH-347 download existed. Rebuild this report to download the WH-347 " \
      "(reopen it first, or build a new revision if it was signed or submitted)."

    VERSION = "wh347-overlay-v2"
    ROWS_PER_PAGE = 8
    # The form has one "Other" deductions column; more items than this print on a continuation page.
    OTHER_COLUMNS = 1
    FRINGE_ROWS_PER_PAGE = 8
    WATERMARKS = {
      superseded: [ "SUPERSEDED", "SUPERSEDED — a later revision replaces this report. Not for submission." ],
      draft: [ "DRAFT", "DRAFT — not signed. The certifying official signs the Statement of Compliance before it is submitted." ],
      wet_draft: [ "DRAFT", "DRAFT — REQUIRES WET SIGNATURE. The certifying official signs page 2 in ink; upload the signed scan." ]
    }.freeze
    # Page 2's phone and email cells. The template prints the phone as ten blanks, ( ___ ) ___ – ____; a
    # 10-digit number is written one digit per blank (left and right edge of each blank, measured from the
    # template's underscores, which sit at y 60.25). Any other number prints small above the blanks.
    PHONE_SLOTS = [
      [ 482.0, 489.75 ], [ 491.75, 499.5 ], [ 501.5, 509.25 ], [ 521.0, 529.0 ], [ 530.75, 538.5 ], [ 540.75, 548.5 ],
      [ 558.0, 565.75 ], [ 567.75, 575.5 ], [ 577.5, 585.5 ], [ 587.25, 595.0 ]
    ].freeze
    PHONE_DIGIT_BOTTOM = 61.0
    PHONE_RECT = [ 473.3, 64.5, 616.0, 72.0 ].freeze
    EMAIL_RECT = [ 617.3, 54.72, 759.8, 72.0 ].freeze
    FOOTER_RECT = [ 24.0, 4.0, 328.0, 23.0 ].freeze
    # The continuation page's drawing area (points) and type sizes; layout and drawing share them.
    CONTINUATION_TOP = 584.0
    CONTINUATION_BOTTOM = 48.0
    CONTINUATION_LEFT = 36.0
    CONTINUATION_WIDTH = 720.0
    TITLE_SIZE = 11
    TITLE_GAP = 10
    HEADING_SIZE = 10
    HEADING_GAP = 4
    TEXT_SIZE = 9
    BLOCK_GAP = 4
    # Below this much room for blocks under the title, the title itself is the problem.
    MIN_BODY_HEIGHT = 120.0
    ZERO = BigDecimal("0")

    # Why this report's snapshot can't be printed, or nil. Read-only: no rebuild here.
    def self.unprintable_reason(report)
      snapshot = report.calculation_snapshot
      return REBUILD_MESSAGE unless snapshot.is_a?(Hash) && snapshot["schema_version"].to_i >= MIN_SCHEMA_VERSION
      return REBUILD_MESSAGE unless snapshot.key?("company_address") && snapshot["project"].is_a?(Hash)
      workers = snapshot["workers"]
      return REBUILD_MESSAGE unless workers.is_a?(Array)
      return REBUILD_MESSAGE unless workers.all? { |worker| worker.is_a?(Hash) && %w[last_name first_name middle_initial worker_identifier].all? { |key| worker.key?(key) } }

      nil
    end

    def initialize(report:, format_key: ReportFormats::CURRENT_WH347, stamp: nil, wet_draft: false)
      @report = report
      @stamp = stamp
      @wet_draft = wet_draft && stamp.nil?
      @report_format = ReportFormats.fetch(format_key)
      @snapshot = report.calculation_snapshot
      super(template_path: @report_format.template_path, page_sizes: [ @report_format.page_size ])
    end

    attr_reader :report_format

    def generate
      verify_template!
      template = load_template!
      overlay = CombinePDF.parse(build_overlay_pdf(pages.length))
      # Prawn adds a page when text runs off one; that would shift every later overlay and drop the last page.
      unless overlay.pages.length == pages.length
        raise DoesNotFit, "The WH-347 drew #{overlay.pages.length} pages for a #{pages.length}-page layout, so it was not sent. Contact Cornerstone."
      end
      bases = {}
      output = CombinePDF.new
      pages.each_with_index do |page, index|
        if page[:template_page]
          output << share(bases[page[:template_page]] ||= compose(template, page[:template_page]))
          output.pages[index] << overlay.pages[index]
        else
          output << overlay.pages[index]
        end
      end
      output.to_pdf
    rescue Errno::ENOENT
      raise TemplateUnavailableError, "The registered Form WH-347 template is unavailable."
    end

    # Every value the form prints, page by page, as plain strings. Drawing
    # reads only this, so a golden file of it pins what the PDF says.
    def field_values
      pages.map { |page| page.except(:template_page) }
    end

    def page_count
      pages.length
    end

    attr_reader :stamp

    # Unsigned: no stamp to draw.
    def draft?
      stamp.nil?
    end

    def wet_draft?
      @wet_draft
    end

    # The Statement of Compliance boxes the draft marks (see compliance_boxes).
    def draft_boxes
      compliance_boxes
    end

    def superseded?
      report.status == "superseded"
    end

    # The diagonal mark every page carries: SUPERSEDED for a replaced
    # revision (checked first, so it holds once CP-1.7 signs reports), DRAFT
    # for an unsigned one, none for a signed live report.
    def watermark
      return "SUPERSEDED" if superseded?

      "DRAFT" if draft?
    end

    def filename
      suffix = if superseded? then "_SUPERSEDED"
      elsif stamp then "_SIGNED"
      elsif wet_draft? then "_DRAFT_FOR_WET_SIGNATURE"
      else "_DRAFT"
      end
      "#{base_filename}#{suffix}.pdf"
    end

    # The file name without a status suffix or extension, e.g. WH-347_PROJ_Payroll_5_Rev1_week_ending_2026-06-13.
    # A stored signed original names itself from this whatever the report's status is now.
    def base_filename
      code = ActiveSupport::Inflector.transliterate(snapshot.dig("project", "code").to_s).gsub(/[^A-Za-z0-9-]+/, "_").gsub(/\A[_-]+|[_-]+\z/, "").first(40).presence || "Project"
      revision = @report.revision_number.positive? ? "_Rev#{@report.revision_number}" : ""
      "WH-347_#{code}_Payroll_#{@report.payroll_sequence_number}#{revision}_week_ending_#{@report.week_ending_on.iso8601}"
    end

    private

    attr_reader :report, :snapshot

    def fields
      report_format.field_map
    end

    def verify_template!
      return if Digest::SHA256.file(template_path).hexdigest == report_format.template_sha256

      raise TemplateUnavailableError, "The registered Form WH-347 template could not be verified."
    end

    # One page layout from the template; widgets and links are dropped
    # because values are painted into the page content.
    def compose(template, index)
      page = template.pages.fetch(index).copy
      page.delete(:Annots)
      page.delete(:AA)
      page.send(:insert_content, "q", 0)
      page.send(:insert_content, "Q")
      page
    end

    # A new page drawing the layout's own content streams and resources, so
    # repeated sheets don't carry repeated copies of the form. Only the
    # page's content list is its own, for the overlay.
    def share(base)
      page = base.clone
      page[:Contents] = base[:Contents].dup
      page
    end

    # ---- Layout -----------------------------------------------------------

    def ensure_printable_snapshot!
      reason = self.class.unprintable_reason(report)
      raise SnapshotOutdated, reason if reason
    end

    def pages
      @pages ||= begin
        ensure_printable_snapshot!
        # Header first, then rows in order, so notes number in reading order.
        header = laid_out_header
        rows = snapshot.fetch("rows", []).map { |row| lay_out_row(row_values(row)) }
        sheets = rows.empty? ? [ [] ] : rows.each_slice(ROWS_PER_PAGE).to_a
        fringe = fringe_rows
        table = fringe.first(FRINGE_ROWS_PER_PAGE).map { |row| lay_out_fringe_row(row) }
        remarks = remark_lines
        fringe_overflow = fringe.length > FRINGE_ROWS_PER_PAGE
        # Measured with the fringe pointer in place (page number at its widest), so the pointer never pushes remarks out of the box.
        remarks_fit = remarks_fit?(statement_remarks(remarks, fringe_page: fringe_overflow ? 999 : nil))
        blocks = continuation_blocks(fringe.drop(FRINGE_ROWS_PER_PAGE), remarks_fit ? [] : remarks)
        continuation_pages = paginate_continuation(blocks)
        first_continuation = sheets.length + 2
        refs = reference_pages(continuation_pages, first_continuation)
        total = sheets.length + 1 + continuation_pages.length

        payroll = sheets.each_with_index.map do |sheet_rows, index|
          {
            kind: "payroll", template_page: 0, page: index + 1, page_count: total,
            header: resolve_spills(header, refs), checks: payroll_checks, days: day_headers,
            no_work: snapshot["no_work_performed"] == true,
            rows: resolve_spills(sheet_rows, refs)
          }
        end
        statement = {
          kind: "statement", template_page: 1, page: sheets.length + 1, page_count: total,
          header: resolve_spills(header.slice(*STATEMENT_HEADER_KEYS), refs), boxes: compliance_boxes,
          fringe: resolve_spills(table, refs),
          remarks: statement_remarks(remarks_fit ? remarks : [], fringe_page: refs["fringe"], remarks_page: refs["remarks"]),
          certifying_official: nil, signature: nil, signed_on: nil
        }
        statement.merge!(stamped_statement) if stamp
        continued = continuation_pages.each_with_index.map do |page_blocks, index|
          { kind: "continuation", template_page: nil, page: first_continuation + index, page_count: total,
            title: continuation_title, blocks: page_blocks.map { |block| block.except(:ref) } }
        end
        (payroll + [ statement ] + continued).each { |page| ensure_printable_values!(page.except(:template_page)) }
      end
    end

    # ---- Spilling ---------------------------------------------------------
    #
    # Any snapshot ReportBuilder accepts must download. A text value too long
    # for its box (at the box's smallest legible size) prints whole in a
    # numbered note on a continuation page, and the box shows
    # "Note <number>, p. <page>". Notes are grouped by section, each with its
    # own prefix; one note serves every box that holds the same value.

    SPILL_SECTIONS = {
      header: { prefix: "H", heading: "Header entries in full" },
      worker: { prefix: "W", heading: "Worker entries in full (Columns 1B, 1C and 2, and the fringe benefits table)" },
      classification: { prefix: "C", heading: "Labor classifications in full (Column 3)" },
      other: { prefix: "", heading: "Other deductions itemized (Column 8)" }
    }.freeze
    STATEMENT_HEADER_KEYS = %i[project_name project_number payroll_number business_name project_location week_ending].freeze
    HEADER_LABELS = {
      project_name: "Project name", project_number: "Project or contract no.", payroll_number: "Certified payroll no.",
      business_name: "Contractor's business name", project_location: "Project location", wd_number: "Wage determination no.",
      week_ending: "Week ending date", business_address: "Contractor's business address"
    }.freeze
    # Columns 1B, 1C and 2: label, size, smallest size, drawn as one line.
    ROW_TEXT = {
      last_name: [ "Worker last name", 7, 4.5, false ], first_name: [ "Worker first name", 7, 4.5, false ],
      status: [ "Journeyworker or apprentice", 7, 5, true ]
    }.freeze
    # Below this a single "Other" label isn't legible; it goes to a note instead.
    OTHER_LABEL_FLOOR = 4.0
    # The widest pointer a box may have to hold, for measuring before page numbers exist.
    WIDEST_POINTER = "Note W99, p. 999"

    # A spilled value in a laid-out page; lead is text kept before the pointer (a classification's code).
    Spilled = Data.define(:number, :lead)

    def spill_notes
      @spill_notes ||= SPILL_SECTIONS.keys.index_with { {} }
    end

    def spill!(section, key, text, lead: nil)
      notes = spill_notes.fetch(section)
      note = notes[key] ||= begin
        number = "#{SPILL_SECTIONS.dig(section, :prefix)}#{notes.size + 1}"
        { number: number, text: "Note #{number}. #{text}" }
      end
      Spilled.new(number: note[:number], lead: lead)
    end

    def pointer(number, refs)
      "Note #{number}, p. #{refs.fetch("spill:#{number}")}"
    end

    def resolve_spills(value, refs)
      case value
      when Spilled then [ value.lead.presence, pointer(value.number, refs) ].compact.join(" · ")
      when Hash then value.transform_values { |child| resolve_spills(child, refs) }
      when Array then value.map { |child| resolve_spills(child, refs) }
      else value
      end
    end

    # Would the text draw whole in the box, the way draw_line (line: true)
    # or draw_text_box would draw it? Text the font can't encode is left in
    # place for ensure_printable_values! to name.
    def fits?(rect, text, size:, min:, line: false)
      return true if blank_value?(text)

      if line
        left, _bottom, right, _top = normalize_rect(rect)
        fitted = size
        fitted -= 0.25 while fitted - 0.25 >= min && scratch_pdf.width_of(text.to_s, size: fitted) > (right - left) - 3
        size = min = fitted
      end
      text_fits?(scratch_pdf, rect, text, size: size, min_font_size: min)
    rescue Prawn::Errors::IncompatibleStringEncoding
      true
    end

    # A page-1 column's cell in its shortest row (half: :top or :bottom for an ST or OT line).
    def shortest_cell(column, half: nil)
      map = fields.fetch(:payroll)
      tops = map[:row_tops]
      low, high = tops.each_index.map do |index|
        top, split, bottom = tops[index], map[:row_splits][index], tops[index + 1] || map[:row_bottom]
        { top: [ split, top ], bottom: [ bottom, split ] }.fetch(half, [ bottom, top ])
      end.min_by { |bottom, top| top - bottom }
      left, right = map[:columns].fetch(column)
      [ left, low, right, high ]
    end

    # Each header box, on page 1 and (if it's there) page 2.
    def laid_out_header
      @laid_out_header ||= payroll_header.to_h do |key, value|
        rects = [ fields.dig(:payroll, key), (fields.dig(:statement, key) if STATEMENT_HEADER_KEYS.include?(key)) ].compact
        fit = rects.all? { |rect| fits?(rect, value, size: 8.5, min: 5) }
        [ key, fit ? value : spill!(:header, key, "#{HEADER_LABELS.fetch(key)}: #{value}") ]
      end
    end

    def lay_out_row(row)
      lay_out_other(row)
      ROW_TEXT.each do |key, (label, size, min, line)|
        next if fits?(shortest_cell(key), row[key], size: size, min: min, line: line)

        row[key] = spill!(:worker, [ key, row[key] ], "#{label}: #{row[key]}")
      end
      lay_out_classification(row)
      row
    end

    # Column 3 shows the code and the note when the name doesn't fit (the pointer alone if the code doesn't either).
    def lay_out_classification(row)
      cell = shortest_cell(:classification)
      return if fits?(cell, row[:classification], size: 6, min: 4.5)

      code = row[:classification_code].presence
      lead = code if code && fits?(cell, "#{code} · #{WIDEST_POINTER}", size: 6, min: 4.5)
      row[:classification] = spill!(:classification, [ code, row[:classification] ], [ code, row[:classification] ].compact.join(": "), lead: lead)
    end

    # The "Other" column must say what the deduction is: one item prints its
    # label under the total when the label is legible there; more items, or a
    # longer label, print the total and name the note that itemizes them.
    def lay_out_other(row)
      items = row.delete(:other_items) || []
      row[:other_note] = ""
      return if items.empty?

      label = items.first[:label]
      if items.length <= OTHER_COLUMNS && fits?(shortest_cell(:other, half: :bottom), label, size: 5, min: OTHER_LABEL_FLOOR, line: true)
        row[:other_note] = label
        return
      end

      list = items.map { |item| "#{item[:label]} #{item[:amount]}" }.join("; ")
      name = [ row[:last_name], row[:first_name] ].compact_blank.join(", ")
      row[:other_note] = spill!(:other, row[:entry_number],
        "Entry #{row[:entry_number]}, #{name} (#{row[:identifying_number]}): #{list}. Total Other #{row[:other]}.")
    end

    def lay_out_fringe_row(row)
      map = fields.fetch(:statement)
      low, high = map[:fringe_rows].each_cons(2).map { |top, bottom| [ bottom, top ] }.min_by { |bottom, top| top - bottom }
      rect = [ map[:fringe_name][0], low, map[:fringe_name][1], high ]
      return row if fits?(rect, row[:name], size: 6.5, min: 4.5)

      row.merge(name: spill!(:worker, [ :fringe_name, row[:name] ], "Worker name (fringe benefits table): #{row[:name]}"))
    end

    def payroll_header
      project = snapshot.fetch("project", {})
      {
        project_name: project["name"].to_s,
        project_number: project_number(project),
        payroll_number: payroll_number,
        business_name: snapshot["company_name"].to_s,
        project_location: project["project_location"].to_s,
        wd_number: wd_text,
        week_ending: date_string(snapshot["week_ending_on"] || report.week_ending_on),
        business_address: business_address
      }.transform_values { |value| value.to_s }
    end

    def payroll_checks
      role = snapshot.dig("project", "contractor_role")
      { final: report.final_report == true, prime: role == "prime", subcontractor: role == "subcontractor" }
    end

    def project_number(project)
      contract = project["contract_number"].presence
      sub = project["subcontract_number"].presence
      [ contract, sub && "Sub #{sub}" ].compact.join(" / ")
    end

    def payroll_number
      revision = report.revision_number.positive? ? " (Revision #{report.revision_number})" : ""
      "#{report.payroll_sequence_number}#{revision}"
    end

    # "GU20260002 Mod 0, Mod 1" for each WD, in the snapshot's order. A bare
    # number reads "Mod N"; a modification already labelled (such as "Rev 27")
    # prints as it is.
    def wd_text
      Array(snapshot["wd_references"]).group_by { |ref| ref["wd_number"] }.map do |number, refs|
        labels = refs.map { |ref| modification_label(ref["modification_number"]) }.compact_blank.uniq
        [ number, labels.join(", ") ].compact_blank.join(" ")
      end.join("; ")
    end

    def modification_label(value)
      text = value.to_s.strip
      text.match?(/\A\d+\z/) ? "Mod #{text}" : text
    end

    # The contractor's business address (the company), never a worker's, as frozen at build.
    def business_address
      snapshot["company_address"].to_s
    end

    def day_headers
      Array(snapshot["days"]).map do |day|
        date = Date.iso8601(day)
        { name: date.strftime("%a")[0, 2], date: date.day.to_s }
      end
    end

    def workers
      @workers ||= Array(snapshot["workers"]).index_by { |worker| worker["employee_id"] }
    end

    def row_values(row)
      worker = workers[row["employee_id"]] || {}
      first_row = !(@seen_workers ||= Set.new).include?(row["employee_id"])
      @seen_workers << row["employee_id"]
      daily = Array(row["daily"])
      values = {
        entry_number: row["entry_number"].to_s,
        last_name: worker["last_name"].to_s,
        first_name: worker["first_name"].to_s,
        middle_initial: worker["middle_initial"].to_s,
        identifying_number: worker["worker_identifier"].to_s,
        status: status_text(row),
        classification: row["classification_name"].presence || row["classification_code"].to_s,
        classification_code: row["classification_code"].to_s,
        st_days: daily.map { |day| hours_text(day["st_hours"], blank_zero: true) },
        ot_days: daily.map { |day| hours_text(day["ot_hours"], blank_zero: true) },
        st_total: hours_text(row["st_hours"]),
        ot_total: hours_text(row["ot_hours"]),
        st_rate: row["basic_rate_display"].to_s,
        ot_rate: row["ot_rate_display"].to_s,
        fringe_credit: row["fringe_credit_total"].to_s,
        cash_in_lieu: row["cash_in_lieu_total"].to_s,
        project_gross: row["project_gross"].to_s
      }
      values.merge(first_row ? all_work_values(worker) : blank_all_work)
    end

    PRINTABLE_LABELS = {
      last_name: "Worker last name", first_name: "Worker first name", middle_initial: "Worker middle name",
      identifying_number: "Worker ID", classification: "Classification", classification_code: "Classification code",
      other_note: "Other deduction label", project_name: "Project name", project_number: "Contract number",
      business_name: "Company name", project_location: "Project location", wd_number: "Wage determination number",
      business_address: "Company address", remarks: "Additional remarks", title: "Project code", text: "Continuation text",
      name: "Worker name"
    }.freeze

    # Every string the form draws, checked before any page is drawn, so an
    # unprintable character refuses the download with the field named
    # instead of printing as an empty box.
    def ensure_printable_values!(value, key = nil)
      case value
      when Hash then value.each { |child_key, child| ensure_printable_values!(child, child_key) }
      when Array then value.each { |child| ensure_printable_values!(child, key) }
      when String
        PdfUnicodeFont.ensure_printable!(value, label: PRINTABLE_LABELS.fetch(key&.to_sym, key.to_s.humanize.presence || "Text"), cjk: false)
      end
    end

    def status_text(row)
      return "J" unless row["apprentice"]

      level = row["apprentice_level"].to_s.strip
      level.empty? ? "RA" : "RA #{level}"
    end

    # 7B, 8 and 9 print once per worker, on the worker's first row: they are
    # the whole paycheck, not this row's share.
    def all_work_values(worker)
      all_work = worker["all_work"]
      return blank_all_work unless all_work

      deductions = all_work.fetch("deductions", {})
      fica = money(deductions["social_security_tax"]) + money(deductions["medicare_tax"])
      other_items = Array(deductions["other"])
      {
        all_work_gross: all_work["gross"].to_s,
        withholding: deductions["withholding_tax"].to_s,
        fica: money_string(fica),
        other: money_string(other_items.sum(ZERO) { |item| money(item["amount"]) }),
        other_items: other_items.map { |item| { label: item["label"].to_s, amount: item["amount"].to_s } },
        total_deductions: deductions["total"].to_s,
        net: all_work["net"].to_s
      }
    end

    def blank_all_work
      { all_work_gross: "", withholding: "", fica: "", other: "", other_items: [], total_deductions: "", net: "" }
    end

    # Workers with a plan credit in Column 6B. The hourly credit is the
    # weekly total over the hours worked, for display; plan name, type and
    # number arrive with fringe benefit plans (Phase 3), so those cells stay
    # blank.
    def fringe_rows
      snapshot.fetch("rows", []).group_by { |row| row["employee_id"] }.filter_map do |employee_id, rows|
        credit = rows.sum(ZERO) { |row| money(row["fringe_credit_total"]) }
        next unless credit.positive?

        hours = rows.sum(ZERO) { |row| BigDecimal(row["st_hours"].to_s) + BigDecimal(row["ot_hours"].to_s) }
        worker = workers[employee_id] || {}
        name = [ worker["last_name"], worker["first_name"] ].compact_blank.join(", ")
        hourly = hours.positive? ? money_string((credit / hours).round(2, BigDecimal::ROUND_HALF_UP)) : ""
        { name: name, total_hourly_credit: hourly }
      end
    end

    def stamped_statement
      {
        boxes: stamp.boxes, certifying_official: "#{stamp.name}, #{stamp.title}",
        signature: "/s/ #{stamp.name} (signed electronically, signature ##{stamp.reference})",
        signed_on: stamp.guam_time.strftime("%m/%d/%Y"), phone: stamp.phone, email: stamp.email, footer: stamp.footer
      }
    end

    # Boxes 1, 2, 3 and 6 apply to every payroll; 4 when an apprentice is on
    # it; 5 whenever the wage determination carries a fringe, including one
    # paid wholly in cash (SPEC §6 item 2). The certifying official confirms
    # them when signing (CP-1.7).
    #
    # Review later (BUILD_PLAN CP-1.6 follow-ups): when excess basic cash
    # fully offsets the WD fringe (DBRA), a row can show no cash in lieu and
    # no credit, so box 5 stays unmarked on this draft even though the WD
    # carries a fringe. The draft default stands; CP-1.7 has the certifying
    # official confirm box 5 before signing.
    def compliance_boxes
      rows = snapshot.fetch("rows", [])
      apprentices = rows.any? { |row| row["apprentice"] }
      fringe = rows.any? do |row|
        money(row["cash_in_lieu_total"]).positive? || money(row["fringe_credit_total"]).positive? ||
          money(row["applied_wd_fringe_credit_total"]).positive? || Array(row["cash_in_lieu_rates"]).any? { |rate| BigDecimal(rate.to_s).positive? }
      end
      [ true, true, true, apprentices, fringe, true ]
    end

    # The additional remarks: the snapshot's notes (a late report's note),
    # the revision reason and the No Work statement.
    def remark_lines
      lines = Array(snapshot["notes"]).map(&:to_s)
      lines << "No work performed on this project during this week." if snapshot["no_work_performed"] == true
      lines << "Revision #{report.revision_number}: #{report.revision_reason}." if report.revision_number.positive? && report.revision_reason.present?
      lines << "Final certified payroll for this project." if report.final_report
      lines.compact_blank
    end

    # The box holds a few hundred characters; anything far longer can't fit, so isn't measured.
    REMARKS_MEASURE_LIMIT = 1_500

    def remarks_fit?(text)
      return true if text.blank?
      return false if text.length > REMARKS_MEASURE_LIMIT

      text_fits?(scratch_pdf, fields.dig(:statement, :remarks), text, size: 8, min_font_size: 6)
    end

    # Page 2's remarks box: the fringe table pointer, then the remarks
    # themselves or a pointer to the page they continue on.
    def statement_remarks(lines, fringe_page: nil, remarks_page: nil)
      parts = []
      parts << "Hourly credit for fringe benefits continued on page #{fringe_page}." if fringe_page
      if remarks_page
        parts << "Additional remarks continued on page #{remarks_page}."
      else
        parts.concat(lines)
      end
      parts.join(" ").presence
    end

    def continuation_title
      "Form WH-347 continuation — Project #{snapshot.dig('project', 'code')}, payroll no. #{payroll_number}, " \
        "week ending #{date_string(snapshot['week_ending_on'] || report.week_ending_on)}"
    end

    # Blocks in print order. ref names what a page reference points at:
    # "spill:<number>" for each note, and "fringe" and "remarks" for those sections.
    def continuation_blocks(fringe, remarks)
      blocks = []
      SPILL_SECTIONS.each do |section, config|
        spill_notes.fetch(section).values.each_with_index do |note, index|
          blocks << { ref: "spill:#{note[:number]}", heading: index.zero? ? config[:heading] : nil, text: note[:text] }
        end
      end
      fringe.each_with_index do |row, index|
        blocks << { ref: "fringe", heading: index.zero? ? "Hourly credit for fringe benefits (page 2), continued" : nil,
                    text: "#{row[:name]}: total hourly credit $#{row[:total_hourly_credit]}" }
      end
      remarks.each_with_index { |line, index| blocks << { ref: "remarks", heading: index.zero? ? "Additional remarks" : nil, text: line } }
      blocks
    end

    # Packs blocks onto pages by measured height. A block taller than a
    # whole page splits into pieces that each fit; later pieces start
    # "(continued)".
    def paginate_continuation(blocks)
      return [] if blocks.empty?

      available = continuation_body_height
      pages = [ [] ]
      used = 0.0
      blocks.flat_map { |block| split_block(block, available) }.each do |piece|
        height = block_height(piece)
        if used.positive? && used + height > available
          pages << []
          used = 0.0
        end
        pages.last << piece
        used += height
      end
      pages
    end

    def continuation_body_height
      title = scratch_pdf.height_of(continuation_title, width: CONTINUATION_WIDTH, size: TITLE_SIZE, style: :bold)
      available = CONTINUATION_TOP - CONTINUATION_BOTTOM - title - TITLE_GAP
      return available if available >= MIN_BODY_HEIGHT

      raise DoesNotFit, "The project code is too long for the WH-347 continuation page title. Shorten it in the project's setup."
    end

    # The most words that fit each piece, found by galloping then binary
    # search, so a long remark measures O(log n) candidates per page instead
    # of one per word.
    # A continuation page holds well under this many characters, so a longer block isn't measured whole.
    SPLIT_MEASURE_LIMIT = 10_000

    def split_block(block, available)
      return [ block ] if block[:text].length <= SPLIT_MEASURE_LIMIT && block_height(block) <= available

      words = tokens(block[:text])
      pieces = []
      heading = block[:heading]
      prefix = ""
      until words.empty?
        piece = ->(count) { block.merge(heading: heading, text: (prefix + words.first(count).join).rstrip) }
        count = words_prawn_fits(words, prefix, heading, available)
        count = nil unless count && block_height(piece.call(count)) <= available
        count ||= most_that_fit(words.length) { |candidate| block_height(piece.call(candidate)) <= available }
        pieces << piece.call(count)
        words = words.drop(count)
        words.shift while words.first&.strip&.empty?
        words[0] = words[0].lstrip if words.any?
        heading = nil
        prefix = "(continued) "
      end
      pieces
    end

    # How many of the words Prawn itself fits under the heading, from one dry
    # run (the text it leaves over), or nil when that can't be mapped back
    # to whole words; most_that_fit then finds the count by measuring.
    def words_prawn_fits(words, prefix, heading, available)
      heading_height = heading ? scratch_pdf.height_of(heading, width: CONTINUATION_WIDTH, size: HEADING_SIZE, style: :bold) + (2 * HEADING_GAP) : 0
      # Prawn's box fits one more line than height_of allows in the same height, so it gets a line less.
      room = available - heading_height - BLOCK_GAP - (TEXT_SIZE * 1.25)
      return nil unless room.positive?

      # Only about a page's worth of words can fit, so the dry run never sees the whole remark.
      window = []
      length = 0
      words.each do |word|
        break if length > SPLIT_MEASURE_LIMIT

        window << word
        length += word.length
      end
      text = prefix + window.join
      left = Prawn::Text::Box.new(text, document: scratch_pdf, at: [ 0, room ], width: CONTINUATION_WIDTH, height: room, size: TEXT_SIZE)
        .render(dry_run: true).to_s
      return window.length if left.strip.empty?

      used = text.length - left.length
      return nil unless used.positive? && text.end_with?(left)

      count = 0
      consumed = prefix.length
      window.each do |word|
        break if consumed + word.rstrip.length > used

        consumed += word.length
        count += 1
      end
      count.positive? ? count : nil
    end

    # The largest count in 1..total for which the block fits (at least 1).
    # Probes never measure more than about twice what a page holds.
    def most_that_fit(total)
      good = 0
      probe = 1
      loop do
        probe = [ probe, total ].min
        break unless yield(probe)

        good = probe
        return total if probe == total

        probe *= 2
      end
      bad = probe
      while bad - good > 1
        middle = (good + bad) / 2
        yield(middle) ? good = middle : bad = middle
      end
      [ good, 1 ].max
    end

    # Words with their trailing space; a word over 400 characters is cut into
    # pieces of at most 400 letters plus at most 400 spaces, each far shorter
    # than a page, so neither a long run of letters nor of spaces reaches
    # Prawn's dry run whole. A piece that is only spaces is dropped at a page
    # break (split_block).
    def tokens(text)
      text.scan(/\S+\s*/).flat_map { |word| word.length <= 400 ? [ word ] : word.scan(/\S{1,400}\s{0,400}|\s{1,400}/) }
    end

    def block_height(block)
      heading = block[:heading] ? scratch_pdf.height_of(block[:heading], width: CONTINUATION_WIDTH, size: HEADING_SIZE, style: :bold) + (2 * HEADING_GAP) : 0
      heading + scratch_pdf.height_of(block[:text], width: CONTINUATION_WIDTH, size: TEXT_SIZE) + BLOCK_GAP
    end

    # The page each reference starts on: a note's own page, and each section's first page.
    def reference_pages(continuation_pages, first)
      refs = {}
      continuation_pages.each_with_index do |blocks, index|
        blocks.each { |block| refs[block[:ref]] ||= first + index }
      end
      refs
    end

    def scratch_pdf
      @scratch_pdf ||= PdfUnicodeFont.document(cjk: false, page_size: report_format.page_size, margin: 0).tap { |pdf| pdf.font("Helvetica") }
    end

    # ---- Drawing ----------------------------------------------------------

    def draw_page(pdf, page_number)
      page = pages.fetch(page_number - 1)
      case page[:kind]
      when "payroll" then draw_payroll(pdf, page)
      when "statement" then draw_statement(pdf, page)
      else draw_continuation(pdf, page)
      end
    end

    def draw_document_status(pdf, page_number)
      page = pages.fetch(page_number - 1)
      draw_text_box(pdf, [ 400, 10, 767, 22 ], "Payroll no. #{payroll_number} · Page #{page[:page]} of #{page[:page_count]}", size: 7, align: :right)
      DemoPdfFooter.draw_overlay_footer(pdf, company: report.company, y: 22)
      draw_text_box(pdf, FOOTER_RECT, stamp.footer, size: 5.5, min_font_size: 3.5, valign: :bottom) if stamp
      return unless watermark

      label, note = WATERMARKS.fetch(wet_draft? && !superseded? ? :wet_draft : watermark.downcase.to_sym)
      PdfPreviewWatermark.draw_page(pdf, label: label, note: note)
    end

    # The text that doesn't fit is never dropped: the download is refused, naming it.
    def draw_text_box(pdf, rect, content, **options)
      leftover = super
      return leftover if leftover.to_s.empty?

      raise DoesNotFit, "\"#{content.to_s.squish.truncate(80)}\" is too long to print in its box on the WH-347. Shorten it, then try again."
    end

    def draw_payroll(pdf, page)
      map = fields.fetch(:payroll)
      header = page[:header]
      draw_checkbox(pdf, map[:final_box], page.dig(:checks, :final))
      draw_checkbox(pdf, map[:prime_box], page.dig(:checks, :prime))
      draw_checkbox(pdf, map[:subcontractor_box], page.dig(:checks, :subcontractor))
      %i[project_name project_number payroll_number business_name project_location wd_number week_ending business_address].each do |key|
        draw_text_box(pdf, map.fetch(key), header[key], size: 8.5, min_font_size: 5)
      end
      edges = map[:day_edges]
      page[:days].each_with_index do |day, index|
        left, right = edges[index], edges[index + 1]
        draw_line(pdf, [ left, map[:day_name_band][0], right, map[:day_name_band][1] ], day[:name], size: 6, align: :center, min_font_size: 4)
        draw_line(pdf, [ left, map[:day_date_band][0], right, map[:day_date_band][1] ], day[:date], size: 6, align: :center, min_font_size: 4)
      end
      if page[:no_work]
        draw_text_box(pdf, map[:rows_area], "NO WORK PERFORMED THIS WEEK", size: 20, align: :center)
        return
      end

      page[:rows].each_with_index { |row, index| draw_row(pdf, map, index, row) }
    end

    def draw_row(pdf, map, index, row)
      top = map[:row_tops][index]
      split = map[:row_splits][index]
      bottom = index + 1 < map[:row_tops].length ? map[:row_tops][index + 1] : map[:row_bottom]
      cols = map[:columns]
      cell = ->(key, low, high) { [ cols.fetch(key)[0], low, cols.fetch(key)[1], high ] }
      whole = ->(key) { cell.call(key, bottom, top) }

      draw_line(pdf, whole.call(:entry_number), row[:entry_number], size: 8, align: :center)
      draw_text_box(pdf, whole.call(:last_name), row[:last_name], size: 7, min_font_size: 4.5)
      draw_text_box(pdf, whole.call(:first_name), row[:first_name], size: 7, min_font_size: 4.5)
      draw_line(pdf, whole.call(:middle_initial), row[:middle_initial], size: 7, align: :center)
      draw_worker_id(pdf, whole.call(:identifying_number), row[:identifying_number])
      draw_line(pdf, whole.call(:status), row[:status], size: 7, align: :center, min_font_size: 5)
      # Fits by construction: a name that didn't became a note pointer (lay_out_classification).
      draw_text_box(pdf, whole.call(:classification), row[:classification], size: 6, min_font_size: 4.5)

      edges = map[:day_edges]
      7.times do |day|
        draw_day(pdf, [ edges[day], split, edges[day + 1], top ], row[:st_days][day])
        draw_day(pdf, [ edges[day], bottom, edges[day + 1], split ], row[:ot_days][day])
      end
      draw_line(pdf, cell.call(:total_hours, split, top), row[:st_total], size: 7, align: :center, min_font_size: 5)
      draw_line(pdf, cell.call(:total_hours, bottom, split), row[:ot_total], size: 7, align: :center, min_font_size: 5)
      draw_line(pdf, cell.call(:rate, split, top), row[:st_rate], size: 7, align: :right, min_font_size: 5)
      draw_line(pdf, cell.call(:rate, bottom, split), row[:ot_rate], size: 7, align: :right, min_font_size: 5)
      %i[fringe_credit cash_in_lieu project_gross all_work_gross withholding fica total_deductions net].each do |key|
        draw_line(pdf, whole.call(key), row[key], size: 7, align: :right, min_font_size: 4.5)
      end
      draw_line(pdf, cell.call(:other, split, top), row[:other], size: 7, align: :right, min_font_size: 4.5)
      # The same floor the fit check used (lay_out_other), so a label never prints below it.
      draw_line(pdf, cell.call(:other, bottom, split), row[:other_note], size: 5, min_font_size: OTHER_LABEL_FLOOR)
    end

    # One line, at the largest size from size down to min_font_size that fits
    # the box's width (a figure is never wrapped onto two lines unless it
    # can't fit even at the smallest size).
    def draw_line(pdf, rect, content, size:, min_font_size: size, align: :left)
      return if blank_value?(content)

      left, _bottom, right, _top = normalize_rect(rect)
      width = (right - left) - 3
      fitted = size
      fitted -= 0.25 while fitted - 0.25 >= min_font_size && pdf.width_of(content.to_s, size: fitted) > width
      draw_text_box(pdf, rect, content, size: fitted, min_font_size: fitted, align: align)
    end

    # Column 4's day cells are ~12pt wide. Hours such as "10.25" or "8.3333"
    # stay on one line: thin padding, down to 3.5pt, then slightly tighter
    # letter spacing.
    DAY_FLOOR = 3.5
    DAY_PADDING = 0.3

    def draw_day(pdf, rect, text)
      return if blank_value?(text)

      left, bottom, right, top = normalize_rect(rect)
      width = (right - left) - (2 * DAY_PADDING)
      size = 6.0
      size -= 0.25 while size - 0.25 >= DAY_FLOOR && pdf.width_of(text, size: size) > width
      gaps = [ text.length - 1, 1 ].max
      spacing = 0.0
      spacing -= 0.05 while spacing > -0.5 && pdf.width_of(text, size: size) + (spacing * gaps) > width - 0.1
      leftover = nil
      pdf.character_spacing(spacing) do
        leftover = pdf.text_box(text, at: [ left + DAY_PADDING, top - 1 ], width: width, height: [ top - bottom - 1, 1 ].max, size: size,
          align: :center, valign: :center, single_line: true, overflow: :truncate)
      end
      raise DoesNotFit, "The hours \"#{text}\" don't fit their day cell on the WH-347. Contact Cornerstone." if leftover.present?
    end

    # Box 1E is ~27pt wide. "XXX-XX-1234" fits on one line, but a WorkerId
    # heavy in wide letters ("W-WMWMWMWM") can't fit even at 4pt, so an ID
    # that doesn't fit on one line wraps instead: it breaks after its fourth
    # code character ("W-4F7K" / "2M9Q"), and the box may also break at the
    # hyphen. The lines read in order and fit the row height at 6.5pt.
    def draw_worker_id(pdf, rect, id)
      return draw_line(pdf, rect, id, size: 6.5, min_font_size: 4) if blank_value?(id)

      left, _bottom, right, _top = normalize_rect(rect)
      return draw_line(pdf, rect, id, size: 6.5, min_font_size: 4) if pdf.width_of(id.to_s, size: 4) <= (right - left) - 3

      two_lines = id.to_s.match(/\A(W-.{4})(.+)\z/) ? "#{Regexp.last_match(1)}\n#{Regexp.last_match(2)}" : id.to_s
      draw_text_box(pdf, rect, two_lines, size: 6.5, min_font_size: 4)
    end

    def draw_statement(pdf, page)
      map = fields.fetch(:statement)
      header = page[:header]
      header.each { |key, value| draw_text_box(pdf, map.fetch(key), value, size: 8.5, min_font_size: 5) }
      map[:boxes].each_with_index { |rect, index| draw_checkbox(pdf, rect, page[:boxes][index]) }
      rows = map[:fringe_rows]
      page[:fringe].each_with_index do |row, index|
        low, high = rows[index + 1], rows[index]
        draw_text_box(pdf, [ map[:fringe_name][0], low, map[:fringe_name][1], high ], row[:name], size: 6.5, min_font_size: 4.5)
        draw_line(pdf, [ map[:fringe_total][0] + 8, low, map[:fringe_total][1], high ], row[:total_hourly_credit], size: 6.5, align: :right, min_font_size: 4.5)
      end
      draw_text_box(pdf, map[:remarks], page[:remarks], size: 8, min_font_size: 6, valign: :top)
      return unless page[:signature]

      draw_text_box(pdf, map[:certifying_official], page[:certifying_official], size: 8.5, min_font_size: 5)
      draw_text_box(pdf, map[:signature], page[:signature], size: 8.5, min_font_size: 5)
      draw_text_box(pdf, map[:signed_on], page[:signed_on], size: 8.5, min_font_size: 5)
      draw_phone(pdf, page[:phone])
      draw_text_box(pdf, EMAIL_RECT, page[:email], size: 7, min_font_size: 4)
    end

    def draw_phone(pdf, phone)
      digits = phone.to_s.gsub(/\D/, "")
      digits = digits[1..] if digits.length == 11 && digits.start_with?("1")
      return draw_text_box(pdf, PHONE_RECT, phone, size: 6, min_font_size: 4) unless digits.length == PHONE_SLOTS.length

      PHONE_SLOTS.zip(digits.chars).each do |(left, right), digit|
        draw_text_box(pdf, [ left, PHONE_DIGIT_BOTTOM, right, PHONE_DIGIT_BOTTOM + 8.5 ], digit, size: 7.5, align: :center, valign: :bottom)
      end
    end

    # Drawn at fixed positions from the same measurements as the layout, so
    # Prawn never flows onto a page of its own.
    def draw_continuation(pdf, page)
      pdf.fill_color "000000"
      y = draw_flow(pdf, page[:title], CONTINUATION_TOP, size: TITLE_SIZE, style: :bold) - TITLE_GAP
      page[:blocks].each do |block|
        y = draw_flow(pdf, block[:heading], y - HEADING_GAP, size: HEADING_SIZE, style: :bold) - HEADING_GAP if block[:heading]
        y = draw_flow(pdf, block[:text], y, size: TEXT_SIZE) - BLOCK_GAP
      end
    end

    def draw_flow(pdf, text, top, size:, style: :normal)
      height = pdf.height_of(text, width: CONTINUATION_WIDTH, size: size, style: style)
      if top - height < CONTINUATION_BOTTOM - 0.5
        raise DoesNotFit, "The WH-347 continuation page ran out of room, so it was not sent. Contact Cornerstone."
      end

      left = pdf.text_box(text, at: [ CONTINUATION_LEFT, top ], width: CONTINUATION_WIDTH, height: height + 1, size: size, style: style,
        overflow: :truncate)
      raise DoesNotFit, "The WH-347 continuation page could not print all of its text, so it was not sent. Contact Cornerstone." if left.present?

      top - height
    end

    # ---- Values -----------------------------------------------------------

    def hours_text(value, blank_zero: false)
      return "" if value.nil?

      number = BigDecimal(value.to_s)
      return "" if blank_zero && number.zero?

      number.to_s("F").sub(/\.0+\z/, "").sub(/(\.\d*?)0+\z/, '\1')
    end

    def money(value)
      value.blank? ? ZERO : BigDecimal(value.to_s)
    end
  end
end
