# frozen_string_literal: true

require "rails_helper"
require "pdf-reader"

# docs/certified-payroll/BUILD_PLAN.md CP-1.6 acceptance: the WH-347 drawn
# from a report's frozen snapshot. Golden field values for J2 and J3, no
# worker PII in the PDF text, a 30-worker week, the "Other" overflow page and
# a late report's note. Fictional data only.
#
# To rewrite a golden file after a reviewed change: WRITE_WH347_GOLDEN=1.
RSpec.describe CertifiedPayroll::Wh347Pdf do
  include ActiveSupport::Testing::TimeHelpers

  GOLDEN_ROOT = Rails.root.join("spec/fixtures/certified_payroll/golden")

  # Each page's text runs, one per line, in drawing order: a layout merge
  # would interleave the form's printed text with the values on it.
  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map { |page| page.runs(merge: true).map(&:text).join("\n") }
  end

  # The golden case pipeline of certified_payroll_report_golden_spec.rb: calculate, commit, build in week order.
  # Box 1E (identifying number) read top to bottom, one string per row: a
  # wrapped worker ID's lines interleave with other cells in pdf_text.
  def worker_ids_on_first_page(bytes)
    left, right = CertifiedPayroll::ReportFormats::WH347_2025_01_FIELDS.dig(:payroll, :columns, :identifying_number)
    tops, bottom = CertifiedPayroll::ReportFormats::WH347_2025_01_FIELDS.fetch(:payroll).values_at(:row_tops, :row_bottom)
    runs = PDF::Reader.new(StringIO.new(bytes)).pages.first.runs(merge: false)
      .select { |run| run.x >= left && run.x < right && run.y < tops.first && run.y > bottom }
    runs.group_by { |run| tops.rindex { |top| run.y < top } }.sort.map { |_row, cells| cells.sort_by { |run| -run.y }.map(&:text).join }
  end

  def golden_reports(name)
    input = YAML.safe_load_file(GOLDEN_ROOT.join(name, "input.yml"))
    expected = YAML.safe_load_file(GOLDEN_ROOT.join(name, "expected_report.yml")).fetch("reports")
    built = build_certified_golden_case(input)
    admin, employee = built.values_at(:admin, :employee)
    # Fixed fictional identity, so the golden file doesn't depend on the factory sequence.
    employee.update_columns(ssn_encrypted: "900-12-4821", middle_name: "Tun")
    built.fetch(:company).update!(address_line1: "100 Sample Way", city: "Tamuning", state: "GU", zip: "96913")
    project = built.fetch(:projects).values.first
    project.update!(name: "Sample Elementary School Repairs", contract_number: "W9128A-26-C-0001", project_location: "Sample Village, Guam")
    built.fetch(:runs).each do |key, run|
      certified_calculate!(run, employee, **built.fetch(:worksheets).fetch(key))
      certified_commit!(run, admin)
    end
    reports = expected.map do |want|
      CertifiedPayroll::Reports.build!(project: project.reload, week_starting_on: want.fetch("week_starting_on"),
        final_report: want.fetch("final_report"), actor: admin)
    end
    [ reports, built ]
  end

  def golden_values(reports)
    reports.map do |report|
      { "report" => report.label, "pages" => JSON.parse(JSON.generate(described_class.new(report: report).field_values)) }
    end
  end

  %w[j2_split_trades_private_ot j3_no_work_and_final].each do |name|
    it "#{name} matches its golden WH-347 field values and prints them" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
        reports, = golden_reports(name)
        path = GOLDEN_ROOT.join(name, "expected_wh347_fields.yml")
        actual = golden_values(reports)
        File.write(path, "# CP-1.6: what each report's WH-347 prints, page by page. Checked by hand against\n" \
          "# expected_report.yml and expected_workings.md.\n#{actual.to_yaml}") if ENV["WRITE_WH347_GOLDEN"] == "1"
        expect(actual).to eq(YAML.safe_load_file(path))

        reports.each do |report|
          renderer = described_class.new(report: report)
          text = pdf_text(renderer.generate)
          expect(text.length).to eq(renderer.page_count)
          expect(text.first).to include("Rev. January 2025", "1235-0008", "Sample Elementary School Repairs", "DRAFT")
          expect(text[1]).to include("I paid or supervised the payment")
          renderer.field_values.first[:rows].each do |row|
            expect(text.first).to include(row[:project_gross], row[:identifying_number], row[:last_name])
          end
        end
      end
    end
  end

  it "J3 marks the No Work and Final reports on the form" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      reports, = golden_reports("j3_no_work_and_final")
      no_work, final = reports[1], reports[2]
      expect(pdf_text(described_class.new(report: no_work).generate).first).to include("NO WORK PERFORMED THIS WEEK")
      values = described_class.new(report: final).field_values
      expect(values.first.dig(:checks, :final)).to be(true)
      expect(values[1][:remarks]).to include("Final certified payroll")
    end
  end

  it "prints no full SSN, address, phone, email or date of birth of a worker, nor their employees.id" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      reports, built = golden_reports("j2_split_trades_private_ot")
      employee = built.fetch(:employee)
      employee.update_columns(address_line1: "77 Quiet Lagoon Rd", address_line2: "Unit 9", city: "Yigo", zip: "96929",
        phone: "671-555-0142", email: "worker.sample@example.test", date_of_birth: Date.new(1987, 3, 14))
      text = pdf_text(described_class.new(report: reports.first).generate).join("\n")
      compact = text.gsub(/\s+/, "")

      expect(compact).not_to include("900124821")
      expect(text).not_to match(/\b900[-\s]?12[-\s]?4821\b/)
      expect(text).not_to match(/\b\d{3}[-\s]\d{2}[-\s]\d{4}\b/)
      expect(text).to include("XXX-XX-4821")
      [ "Quiet Lagoon", "Unit 9", "Yigo", "96929", "555-0142", "6715550142", "worker.sample", "@example.test",
        "03/14/1987", "1987-03-14", "3/14/1987", "March 14, 1987" ].each do |value|
        expect(compact).not_to include(value.gsub(/\s+/, ""))
      end
      # Only the contractor's own address prints (the form asks for it).
      expect(text).to include("100 Sample Way")
    end
  end

  it "identifies a worker without an SSN by a company-scoped worker ID, never the employees.id" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      input = YAML.safe_load_file(GOLDEN_ROOT.join("j2_split_trades_private_ot", "input.yml"))
      built = build_certified_golden_case(input)
      admin, employee = built.values_at(:admin, :employee)
      employee.update_columns(ssn_encrypted: nil)
      run = built.fetch(:runs).values.sole
      certified_calculate!(run, employee, **built.fetch(:worksheets).values.sole)
      certified_commit!(run, admin)
      report = CertifiedPayroll::Reports.build!(project: built.fetch(:projects).values.first.reload, week_starting_on: "2026-06-07",
        final_report: false, actor: admin)

      identifier = report.calculation_snapshot.fetch("workers").sole.fetch("worker_identifier")
      expect(identifier).to match(/\AW-[0-9A-Z]{8}\z/)
      expect(identifier).to eq(CertifiedPayroll::WorkerId.call(company_id: report.company_id, employee_id: employee.id))
      expect(report.calculation_snapshot.fetch("schema_version")).to eq(2)
      bytes = described_class.new(report: report).generate
      text = pdf_text(bytes).join("\n")
      # A wide ID wraps in box 1E, so read the box itself.
      expect(worker_ids_on_first_page(bytes).uniq).to eq([ identifier ])
      expect(text).not_to include("Employee #{employee.id}")
    end
  end

  describe CertifiedPayroll::WorkerId do
    it "is stable for a company and employee, differs across companies, and doesn't carry the id" do
      first = described_class.call(company_id: 7, employee_id: 987_654_321)
      expect(described_class.call(company_id: 7, employee_id: 987_654_321)).to eq(first)
      expect(described_class.call(company_id: 8, employee_id: 987_654_321)).not_to eq(first)
      expect(described_class.call(company_id: 7, employee_id: 987_654_322)).not_to eq(first)
      expect(first).to match(/\AW-[0-9A-Z]{8}\z/)
      expect(first).not_to include("987654321")
    end
  end

  describe "with a synthetic snapshot" do
    let(:company) { create(:company, name: "Sample Builders LLC") }
    let(:project) { CertifiedPayrollProject.new(company: company, code: "SAMPLE-1", name: "Sample Project", contractor_role: "subcontractor") }

    def row(index, employee_id, other_count: 0, fringe: "0.00")
      {
        "entry_number" => index + 1, "employee_id" => employee_id, "worker_name" => "Worker#{format('%02d', index + 1)} Sample",
        "classification_code" => "LAB", "classification_name" => "Laborer", "apprentice" => false, "apprentice_level" => nil,
        "daily" => (0..6).map { |day| { "date" => (Date.new(2026, 6, 7) + day).iso8601, "st_hours" => day.between?(1, 5) ? "8.0000" : "0.0000",
                                        "ot_hours" => day == 5 ? "1.5000" : "0.0000" } },
        "st_hours" => "40.0000", "ot_hours" => "1.5000", "basic_rate" => "15.0000", "basic_rate_display" => "15.00",
        "ot_premium_rate" => "7.5000", "ot_rate" => "22.5000", "ot_rate_display" => "22.50", "cash_in_lieu_rates" => [ "1.2500" ],
        "fringe_credit_total" => fringe, "applied_wd_fringe_credit_total" => "0.00", "cash_in_lieu_total" => "51.88",
        "st_basic_amount" => "600.00", "ot_premium_amount" => "33.75", "project_gross" => "685.63", "wd_references" => [], "line_ids" => []
      }.tap { |r| r["other_count"] = other_count }
    end

    def worker(employee_id, other, identifier: "XXX-XX-#{format('%04d', employee_id % 10_000)}")
      total = other.sum { |item| BigDecimal(item["amount"]) } + BigDecimal("60.00")
      {
        "employee_id" => employee_id, "worker_name" => "Sample", "worker_identifier" => identifier,
        "payroll_item_ids" => [ employee_id ],
        "all_work" => {
          "gross" => "685.63", "net" => format("%.2f", BigDecimal("685.63") - total), "other_net_additions" => "0.00",
          "deductions" => { "withholding_tax" => "20.00", "social_security_tax" => "30.00", "medicare_tax" => "10.00",
                            "other" => other, "total" => format("%.2f", total) }
        }
      }
    end

    def report_for(rows:, workers:, notes: nil, no_work: false, code: "SAMPLE-1", status: "draft", revision: 0, reason: nil,
                   wd_references: [ { "regime_key" => "federal_dbra", "wd_number" => "GU20260010", "modification_number" => "1" } ])
      snapshot = {
        "schema_version" => 2, "no_work_performed" => no_work, "company_name" => company.name,
        "project" => { "code" => code, "name" => "Sample Project", "contractor_role" => "subcontractor",
                       "contract_number" => "C-100", "subcontract_number" => "S-7", "project_location" => "Sample Site" },
        "week_starting_on" => "2026-06-07", "week_ending_on" => "2026-06-13",
        "days" => (0..6).map { |day| (Date.new(2026, 6, 7) + day).iso8601 },
        "wd_references" => wd_references,
        "rows" => rows.map { |r| r.except("other_count") }, "workers" => workers, "totals" => {}, "tie_out" => {}
      }
      snapshot["notes"] = notes if notes
      project.code = code
      CertifiedPayrollReport.new(company: company, project: project, payroll_sequence_number: 5, revision_number: revision, revision_reason: reason,
        week_starting_on: Date.new(2026, 6, 7), week_ending_on: Date.new(2026, 6, 13), status: status, final_report: false,
        no_work_performed: no_work, calculation_snapshot: snapshot, snapshot_sha256: "0" * 64)
    end

    it "paginates a 30-worker week onto four page 1 sheets, then page 2" do
      rows = 30.times.map { |index| row(index, 1000 + index) }
      workers = rows.map { |r| worker(r["employee_id"], [ { "label" => "Union dues", "amount" => "5.00" } ]) }
      renderer = described_class.new(report: report_for(rows: rows, workers: workers))
      values = renderer.field_values

      expect(values.map { |page| page[:kind] }).to eq(%w[payroll payroll payroll payroll statement])
      expect(values.first(4).map { |page| page[:rows].length }).to eq([ 8, 8, 8, 6 ])
      expect(values.first(4).flat_map { |page| page[:rows].map { |r| r[:entry_number] } }).to eq((1..30).map(&:to_s))
      expect(values.first(4).map { |page| page[:header][:payroll_number] }.uniq).to eq([ "5" ])
      expect(values.first.dig(:checks, :subcontractor)).to be(true)
      expect(values.first[:header][:project_number]).to eq("C-100 / Sub S-7")
      # Box 5: the WD carries a fringe, paid in cash.
      expect(values[4][:boxes]).to eq([ true, true, true, false, true, true ])

      text = pdf_text(renderer.generate)
      expect(text.length).to eq(5)
      # Each sheet carries only its own rows (template pages are not shared mutable objects).
      expect(text[0]).to include("Worker01").and(include("Worker08"))
      expect(text[0]).not_to include("Worker09")
      expect(text[3]).to include("Worker25").and(include("Worker30"))
      expect(text[3]).not_to include("Worker24")
      text.each_with_index { |page, index| expect(page).to include("Page #{index + 1} of 5") }
    end

    it "prints the widest worker ID on two lines in box 1E instead of refusing the download" do
      ids = [ "W-WWWWWWWW", "W-MWMWMWMW", "W-11111111", "XXX-XX-0000" ]
      rows = ids.each_index.map { |index| row(index, 2000 + index) }
      workers = rows.zip(ids).map { |r, id| worker(r["employee_id"], [], identifier: id) }
      expect(worker_ids_on_first_page(described_class.new(report: report_for(rows: rows, workers: workers)).generate)).to eq(ids)
    end

    it "shows the total of five Other deductions in the column and itemizes them on a continuation page" do
      items = [
        { "label" => "Union dues", "amount" => "5.00" }, { "label" => "Medical premium", "amount" => "14.01" },
        { "label" => "Tool loan", "amount" => "10.00" }, { "label" => "Retirement", "amount" => "12.50" },
        { "label" => "Vision plan", "amount" => "3.49" }
      ]
      rows = [ row(0, 2001), row(1, 2002) ]
      workers = [ worker(2001, items), worker(2002, [ { "label" => "Union dues", "amount" => "5.00" } ]) ]
      renderer = described_class.new(report: report_for(rows: rows, workers: workers))
      values = renderer.field_values

      expect(values.map { |page| page[:kind] }).to eq(%w[payroll statement continuation])
      first, second = values.first[:rows]
      expect(first[:other]).to eq("45.00")
      expect(first[:other_note]).to eq("Note 1, p. 3")
      expect(second[:other]).to eq("5.00")
      expect(second[:other_note]).to eq("Union dues")
      text = pdf_text(renderer.generate)
      expect(text[0]).to include("Note 1, p. 3")
      expect(text[2]).to include("Other deductions itemized", "Note 1. Entry 1", "XXX-XX-2001", "Medical premium 14.01",
        "Vision plan 3.49", "Total Other 45.00")
    end

    it "prints a late report's note in the additional remarks" do
      note = "Late report for the week of June 7, 2026, submitted after report #4."
      renderer = described_class.new(report: report_for(rows: [ row(0, 3001) ], workers: [ worker(3001, []) ], notes: [ note ]))
      expect(renderer.field_values[1][:remarks]).to eq(note)
      expect(pdf_text(renderer.generate)[1].gsub(/\s+/, " ")).to include(note)
    end

    it "moves remarks too long for their box to a continuation page and points to it" do
      notes = Array.new(12) { |index| "Remark #{index + 1}: #{'a long explanation of the week ' * 6}" }
      renderer = described_class.new(report: report_for(rows: [ row(0, 3002) ], workers: [ worker(3002, []) ], notes: notes))
      values = renderer.field_values
      expect(values[1][:remarks]).to eq("Additional remarks continued on page 3.")
      expect(values[2][:blocks].map { |block| block[:text] }).to eq(notes)
    end

    def five_others
      [ { "label" => "Union dues", "amount" => "5.00" }, { "label" => "Medical premium", "amount" => "14.01" },
        { "label" => "Tool loan", "amount" => "10.00" }, { "label" => "Retirement", "amount" => "12.50" },
        { "label" => "Vision plan", "amount" => "3.49" } ]
    end

    it "points each Other deduction note at the page it actually prints on, across several continuation pages" do
      rows = 40.times.map { |index| row(index, 4000 + index) }
      workers = rows.map { |r| worker(r["employee_id"], five_others) }
      renderer = described_class.new(report: report_for(rows: rows, workers: workers))
      values = renderer.field_values
      continuation = values.select { |page| page[:kind] == "continuation" }
      expect(continuation.length).to be > 1

      values.select { |page| page[:kind] == "payroll" }.flat_map { |page| page[:rows] }.each do |r|
        number, page_number = r[:other_note].match(/\ANote (\d+), p\. (\d+)\z/).captures.map(&:to_i)
        target = values.fetch(page_number - 1)
        expect(target[:kind]).to eq("continuation")
        expect(target[:blocks].map { |block| block[:text] }).to include(start_with("Note #{number}. Entry #{r[:entry_number]},"))
      end
      text = pdf_text(renderer.generate)
      expect(text.length).to eq(renderer.page_count)
      last_ref = values.first(5).flat_map { |page| page[:rows] }.last[:other_note][/p\. (\d+)/, 1].to_i
      expect(text[last_ref - 1]).to include("Note 40. Entry 40")
    end

    it "splits a remark taller than a page across continuation pages and keeps the remark after it" do
      long = "Long remark start. #{'This remark explains the week in great detail. ' * 400}Long remark end."
      renderer = described_class.new(report: report_for(rows: [ row(0, 5001) ], workers: [ worker(5001, []) ], notes: [ long, "Second remark." ]))
      values = renderer.field_values
      blocks = values.select { |page| page[:kind] == "continuation" }.flat_map { |page| page[:blocks] }
      expect(values.count { |page| page[:kind] == "continuation" }).to be > 1
      expect(blocks.map { |block| block[:text] }.join(" ").gsub("(continued) ", "").squish).to eq("#{long} Second remark.".squish)
      text = pdf_text(renderer.generate)
      expect(text.length).to eq(renderer.page_count)
      joined = text.join(" ").squish
      expect(joined).to include("Long remark end.", "Second remark.")
    end

    it "fits the continuation title for a 40-character project code and refuses one too long to title a page" do
      code = "PROJECT-CODE-AT-THE-FORTY-CHARACTER-MAX"[0, 40]
      renderer = described_class.new(report: report_for(rows: [ row(0, 5002) ], workers: [ worker(5002, five_others) ], code: code))
      text = pdf_text(renderer.generate)
      expect(text.length).to eq(renderer.page_count)
      expect(text.last.squish).to include(code, "Note 1. Entry 1")

      absurd = described_class.new(report: report_for(rows: [ row(0, 5003) ], workers: [ worker(5003, five_others) ], code: "X" * 4000))
      expect { absurd.generate }.to raise_error(described_class::DoesNotFit, /project code is too long/)
    end

    it "moves remarks to a continuation page when the fringe table pointer leaves them no room" do
      rows = 10.times.map { |index| row(index, 6000 + index, fringe: "20.75") }
      workers = rows.map { |r| worker(r["employee_id"], []) }
      probe = described_class.new(report: report_for(rows: rows, workers: workers))
      # The longest remark that fits the box on its own.
      words = 1
      words += 1 while probe.send(:remarks_fit?, "Remark #{'word ' * (words + 1)}end.")
      remark = "Remark #{'word ' * words}end."
      expect(probe.send(:remarks_fit?, remark)).to be(true)

      renderer = described_class.new(report: report_for(rows: rows, workers: workers, notes: [ remark ]))
      values = renderer.field_values
      statement = values.find { |page| page[:kind] == "statement" }
      expect(statement[:fringe].length).to eq(8)
      expect(statement[:remarks]).to match(/\AHourly credit for fringe benefits continued on page 4\. Additional remarks continued on page 4\.\z/)
      texts = values.last[:blocks].map { |block| block[:text] }
      expect(texts).to include(remark)
      expect(texts.count { |t| t.include?("total hourly credit") }).to eq(2)
      # Drawing refuses any clipped box, so a clean render proves nothing was cut.
      expect(pdf_text(renderer.generate).length).to eq(renderer.page_count)
    end

    it "marks a superseded revision SUPERSEDED, not DRAFT, and names the file so" do
      renderer = described_class.new(report: report_for(rows: [ row(0, 7001) ], workers: [ worker(7001, []) ], status: "superseded",
        revision: 1, reason: "Corrected a classification"))
      expect(renderer.watermark).to eq("SUPERSEDED")
      expect(renderer.filename).to eq("WH-347_SAMPLE-1_Payroll_5_Rev1_week_ending_2026-06-13_SUPERSEDED.pdf")
      values = renderer.field_values
      expect(values.first[:header][:payroll_number]).to eq("5 (Revision 1)")
      expect(values[1][:remarks]).to eq("Revision 1: Corrected a classification.")
      text = pdf_text(renderer.generate)
      text.each { |page| expect(page).to include("SUPERSEDED — a later revision replaces this report") }
      expect(text.join).not_to include("DRAFT")

      # It stays SUPERSEDED once CP-1.7 makes signed reports non-draft; a signed live report carries no mark.
      allow(renderer).to receive(:draft?).and_return(false)
      expect(renderer.watermark).to eq("SUPERSEDED")
      signed = described_class.new(report: report_for(rows: [ row(0, 7002) ], workers: [ worker(7002, []) ], status: "signed"))
      allow(signed).to receive(:draft?).and_return(false)
      expect(signed.watermark).to be_nil
      expect(signed.filename).to eq("WH-347_SAMPLE-1_Payroll_5_week_ending_2026-06-13.pdf")
    end

    it "names a live revision's file and payroll number with its revision and keeps it DRAFT" do
      renderer = described_class.new(report: report_for(rows: [ row(0, 7003) ], workers: [ worker(7003, []) ], revision: 2, reason: "Fixed WD number"))
      expect(renderer.filename).to eq("WH-347_SAMPLE-1_Payroll_5_Rev2_week_ending_2026-06-13_DRAFT.pdf")
      expect(renderer.field_values.first[:header][:payroll_number]).to eq("5 (Revision 2)")
      expect(pdf_text(renderer.generate).first).to include("DRAFT — not signed")
    end

    it "keeps worker PII out of every page, the document info and metadata, and the filename" do
      employee = create(:employee, id: 987_654_321, company: company, first_name: "Rosa", middle_name: "Lia", last_name: "Quintanilla",
        address_line1: "77 Quiet Lagoon Rd", address_line2: "Unit 9", city: "Yigo", zip: "96929", phone: "671-555-0142",
        email: "rosa.sample@example.test", date_of_birth: Date.new(1987, 3, 14))
      employee.update_columns(ssn_encrypted: "900-12-4821")
      other = create(:employee, company: company, first_name: "Ana", last_name: "Sample")
      other.update_columns(ssn_encrypted: nil)
      no_ssn_id = CertifiedPayroll::WorkerId.call(company_id: company.id, employee_id: other.id)
      rows = [ row(0, employee.id), row(1, other.id) ]
      workers = [ worker(employee.id, five_others, identifier: "XXX-XX-4821"), worker(other.id, five_others, identifier: no_ssn_id) ]
      renderer = described_class.new(report: report_for(rows: rows, workers: workers))
      bytes = renderer.generate
      reader = PDF::Reader.new(StringIO.new(bytes))
      expect(reader.page_count).to eq(3) # page 1, page 2 and the Other itemization
      text = pdf_text(bytes).join("\n")
      expect(text).to include("Quintanilla", "XXX-XX-4821", no_ssn_id, "Note 2. Entry 2")
      everywhere = [ text, reader.info.to_s, reader.metadata.to_s, renderer.filename ].join("\n")
      compact = everywhere.gsub(/\s+/, "")
      [ "900124821", "Quiet Lagoon", "Unit 9", "Yigo", "96929", "555-0142", "6715550142", "rosa.sample", "@example.test",
        "03/14/1987", "1987-03-14", "3/14/1987", "987654321", "Employee #{other.id}" ].each do |value|
        expect(compact).not_to include(value.gsub(/\s+/, ""))
      end
      expect(everywhere).not_to match(/\b900[-\s]?12[-\s]?4821\b/)
      expect(renderer.filename).not_to include("Quintanilla", "Rosa")
    end

    it "refuses unprintable text in any drawn field, naming the field" do
      cases = {
        "Other deduction label" => { workers: [ worker(8001, [ { "label" => "Dues \u{1F600}", "amount" => "5.00" } ]) ] },
        "Continuation text" => { workers: [ worker(8001, five_others.map { |item| item.merge("label" => "#{item['label']} \u{4E00}") }) ] },
        "Additional remarks" => { notes: [ "Late \u{1F4C5} note" ] },
        "Contract number" => { code: "SAMPLE-1", wd_references: [] }
      }
      cases.each do |label, options|
        options = options.dup
        project_override = options.delete(:code)
        report = report_for(rows: [ row(0, 8001) ], workers: options.delete(:workers) || [ worker(8001, []) ], **options)
        report.calculation_snapshot["project"]["contract_number"] = "C-\u{1F3D7}" if project_override
        expect { described_class.new(report: report).field_values }.to raise_error(PdfUnicodeFont::UnprintableName, /\A#{label} /)
      end
      revision = report_for(rows: [ row(0, 8002) ], workers: [ worker(8002, []) ], revision: 1, reason: "Fix \u{1F527}")
      expect { described_class.new(report: revision).field_values }.to raise_error(PdfUnicodeFont::UnprintableName, /\AAdditional remarks /)
      employee = create(:employee, company: company, first_name: "Ana", middle_name: "\u{1F600}x", last_name: "Sample")
      named = report_for(rows: [ row(0, employee.id) ], workers: [ worker(employee.id, []) ])
      expect { described_class.new(report: named).field_values }.to raise_error(PdfUnicodeFont::UnprintableName, /\AWorker middle name /)
    end

    it "prints a modification already labelled Rev as it is, and a bare number as Mod" do
      refs = [ { "regime_key" => "govguam_5gca_5801", "wd_number" => "GU-DOL-2026", "modification_number" => "Rev 27" },
               { "regime_key" => "federal_dbra", "wd_number" => "GU20260002", "modification_number" => "0" },
               { "regime_key" => "federal_dbra", "wd_number" => "GU20260002", "modification_number" => "1" } ]
      renderer = described_class.new(report: report_for(rows: [ row(0, 8003) ], workers: [ worker(8003, []) ], wd_references: refs))
      expect(renderer.field_values.first[:header][:wd_number]).to eq("GU-DOL-2026 Rev 27; GU20260002 Mod 0, Mod 1")
    end

    it "refuses a changed template instead of drawing on it" do
      renderer = described_class.new(report: report_for(rows: [ row(0, 3003) ], workers: [ worker(3003, []) ]))
      allow(Digest::SHA256).to receive(:file).and_return(instance_double(Digest::SHA256, hexdigest: "0" * 64))
      expect { renderer.generate }.to raise_error(OfficialPdfOverlay::TemplateUnavailableError, /could not be verified/)
    end
  end
end
