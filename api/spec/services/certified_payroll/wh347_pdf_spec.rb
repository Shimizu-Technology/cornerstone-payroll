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

  it "prints the names and address frozen at build, not the employee or company as edited later" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      reports, built = golden_reports("j2_split_trades_private_ot")
      report = reports.first
      before_values = described_class.new(report: report).field_values
      before_text = pdf_text(described_class.new(report: report).generate)
      digest = report.snapshot_sha256

      built.fetch(:employee).update!(first_name: "Renamed", middle_name: "Zed", last_name: "Changedname")
      built.fetch(:company).update!(address_line1: "999 Moved Ave", city: "Hagatna", zip: "96910")
      built.fetch(:projects).values.first.update!(name: "Renamed Project", project_location: "Elsewhere")

      fresh = CertifiedPayrollReport.find(report.id)
      expect(fresh.snapshot_sha256).to eq(digest)
      expect(described_class.new(report: fresh).field_values).to eq(before_values)
      after_text = pdf_text(described_class.new(report: fresh).generate)
      expect(after_text).to eq(before_text)
      joined = after_text.join("\n")
      expect(joined).to include("Cruz", "100 Sample Way")
      %w[Changedname Renamed 999\ Moved Elsewhere].each { |edited| expect(joined).not_to include(edited) }
      # The page flags it: a rebuild would freeze the new details.
      expect(CertifiedPayroll::Reports.freshness(fresh)).to include(stale: true)
    end
  end

  describe ".unprintable_reason" do
    let(:report) { CertifiedPayrollReport.new(calculation_snapshot: snapshot) }
    let(:good) do
      { "schema_version" => 2, "company_address" => "100 Sample Way", "project" => { "code" => "P" },
        "workers" => [ { "last_name" => "Cruz", "first_name" => "Joaquin", "middle_initial" => "", "worker_identifier" => "XXX-XX-0001" } ] }
    end

    context "with a version 2 snapshot holding the frozen fields" do
      let(:snapshot) { good }

      it { expect(described_class.unprintable_reason(report)).to be_nil }
    end

    {
      "a version 1 snapshot (may hold \"Employee <id>\")" => ->(s) { s.merge("schema_version" => 1, "workers" => [ s["workers"].first.merge("worker_identifier" => "Employee 12") ]) },
      "no schema version" => ->(s) { s.except("schema_version") },
      "no frozen company address" => ->(s) { s.except("company_address") },
      "a worker without frozen name parts" => ->(s) { s.merge("workers" => [ s["workers"].first.except("last_name", "first_name", "middle_initial") ]) },
      "workers missing (nil)" => ->(s) { s.merge("workers" => nil) },
      "workers that aren't a list" => ->(s) { s.merge("workers" => { "1" => s["workers"].first }) },
      "a worker that isn't a record" => ->(s) { s.merge("workers" => [ "Cruz" ]) }
    }.each do |label, change|
      context "with #{label}" do
        let(:snapshot) { change.call(good) }

        it "refuses to render, asking for a rebuild, without touching the database" do
          expect(described_class.unprintable_reason(report)).to eq(described_class::REBUILD_MESSAGE)
          expect(described_class::REBUILD_MESSAGE).to include("Rebuild this report to download the WH-347", "if it was signed or submitted")
          renderer = described_class.new(report: report)
          expect { renderer.generate }.to raise_error(described_class::SnapshotOutdated, described_class::REBUILD_MESSAGE)
          expect { renderer.field_values }.to raise_error(described_class::SnapshotOutdated)
        end
      end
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

    # The frozen name columns, from the row's "Worker01 Sample" unless the worker sets its own.
    def with_name_parts(worker, rows)
      last, first = rows.find { |r| r["employee_id"] == worker["employee_id"] }&.fetch("worker_name").to_s.split(" ", 2)
      worker.reverse_merge("last_name" => last.to_s, "first_name" => first.to_s, "middle_initial" => "")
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
        "company_address" => "100 Sample Way, Tamuning, GU 96913",
        "rows" => rows.map { |r| r.except("other_count") }, "workers" => workers.map { |w| with_name_parts(w, rows) },
        "totals" => {}, "tie_out" => {}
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

    it "fits the longest name and title a certifying official can sign with (#{CertifiedPayroll::SigningCeremony::MAX_NAME_LENGTH} characters each)" do
      limit = CertifiedPayroll::SigningCeremony::MAX_NAME_LENGTH
      name = ("Maria Example " * 20).strip.first(limit)
      title = ("Senior Payroll Compliance Officer " * 10).strip.first(limit)
      stamp = described_class::Stamp.new(name: name, title: title, phone: "(555) 555-0100", email: "#{'o' * 60}@example.test",
        signed_at: Time.utc(2026, 6, 20, 2), reference: 1_234_567, digest: "b" * 12, boxes: [ true, true, true, false, true, true ])
      renderer = described_class.new(report: report_for(rows: [ row(0, 7003) ], workers: [ worker(7003, []) ], status: "signed"), stamp: stamp)
      # Drawing refuses any clipped box, so a clean render proves the stamp fits.
      text = pdf_text(renderer.generate)
      expect(text.length).to eq(renderer.page_count)
      expect(text.join.gsub(/\s+/, " ")).to include("Signature #1234567")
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

      # It stays SUPERSEDED once signed (CP-1.7); a signed live report, rendered with its signature stamp, carries no mark.
      allow(renderer).to receive(:draft?).and_return(false)
      expect(renderer.watermark).to eq("SUPERSEDED")
      stamp = described_class::Stamp.new(name: "Pat Example", title: "Payroll Manager", phone: "(555) 555-0100", email: "official@example.test",
        signed_at: Time.utc(2026, 6, 20, 2), reference: 77, digest: "b" * 12, boxes: [ true, true, true, false, false, true ])
      signed = described_class.new(report: report_for(rows: [ row(0, 7002) ], workers: [ worker(7002, []) ], status: "signed"), stamp: stamp)
      expect(signed.watermark).to be_nil
      expect(signed.filename).to eq("WH-347_SAMPLE-1_Payroll_5_week_ending_2026-06-13_SIGNED.pdf")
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
      workers = [ worker(employee.id, five_others, identifier: "XXX-XX-4821").merge("last_name" => "Quintanilla", "first_name" => "Rosa", "middle_initial" => "L"),
                  worker(other.id, five_others, identifier: no_ssn_id).merge("last_name" => "Sample", "first_name" => "Ana", "middle_initial" => "") ]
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
      named = report_for(rows: [ row(0, 8004) ], workers: [ worker(8004, []).merge("middle_initial" => "\u{1F600}") ])
      expect { described_class.new(report: named).field_values }.to raise_error(PdfUnicodeFont::UnprintableName, /\AWorker middle name /)
    end

    # Realistic words, heavy in wide letters, cut to exactly length characters.
    def wide_text(length, seed)
      words = %w[Mwangi-Whitmore Wollomombi Westmoreland Maximilian Wawrzyniak McWhorter Wimmera Woomera Mumbwa Hamamatsu]
      text = +"#{seed} "
      index = 0
      while text.length < length
        text << words[index % words.length] << " "
        index += 1
      end
      text.first(length).rstrip.ljust(length, "M")
    end

    def compact(text)
      text.gsub(/\s+/, "")
    end

    def all_strings(value)
      case value
      when Hash then value.values.flat_map { |child| all_strings(child) }
      when Array then value.flat_map { |child| all_strings(child) }
      when String then [ value ]
      else []
      end
    end

    it "downloads every drawn free-text field at its model's maximum length, printing each in full" do
      # Model limits: CertifiedPayrollProject (code 40, name 160, contract/subcontract 80, location 240),
      # CertifiedPayrollClassification (code 40, name 160), CertifiedPayrollWageDetermination (number 80, mod 40),
      # payroll_item_certified_lines.apprentice_level 40, certified_payroll_reports.revision_reason 500. Employee
      # names, company name and address and deduction labels have no limit; 255 stands in for theirs.
      values = {
        project_name: wide_text(160, "Project"), contract: wide_text(80, "Contract"), subcontract: wide_text(80, "Sub"),
        location: wide_text(240, "Location"), company: wide_text(255, "Company"), address: wide_text(255, "Address"),
        class_code: wide_text(40, "CC"), class_name: wide_text(160, "Classification"), last: wide_text(255, "Last"),
        first: wide_text(255, "First"), level: wide_text(40, "Level"), label: wide_text(255, "Deduction"),
        reason: wide_text(500, "Reason"), note: wide_text(500, "Late")
      }
      refs = 10.times.map do |index|
        { "regime_key" => "federal_dbra", "wd_number" => wide_text(80, "WD#{index}"), "modification_number" => wide_text(40, "Mod#{index}") }
      end
      code = wide_text(40, "P")
      rows = [ row(0, 9201, fringe: "40.00"), row(1, 9201, fringe: "40.00") ]
      rows.each do |r|
        r.merge!("classification_code" => values[:class_code], "classification_name" => values[:class_name], "apprentice" => true,
          "apprentice_level" => values[:level])
      end
      worker = worker(9201, [ { "label" => values[:label], "amount" => "25.00" } ])
        .merge("last_name" => values[:last], "first_name" => values[:first], "middle_initial" => "W")
      report = report_for(rows: rows, workers: [ worker ], notes: [ values[:note] ], code: code, revision: 1, reason: values[:reason],
        wd_references: refs)
      snapshot = report.calculation_snapshot
      snapshot["project"].merge!("name" => values[:project_name], "contract_number" => values[:contract],
        "subcontract_number" => values[:subcontract], "project_location" => values[:location])
      snapshot.merge!("company_name" => values[:company], "company_address" => values[:address])

      renderer = described_class.new(report: report)
      bytes = renderer.generate # draw_text_box refuses leftover text, so every value drawn in a box is drawn whole
      pages = renderer.field_values
      # Each value prints whole: in its box (wrapped to fit) or in a continuation note.
      printed = all_strings(pages).map { |str| compact(str) }
      (values.values + refs.flat_map { |ref| ref.values_at("wd_number", "modification_number") } + [ code ]).each do |value|
        expect(printed.any? { |str| str.include?(compact(value)) }).to be(true), "not printed in full: #{value.first(30)}…"
      end
      # Every note is in the PDF itself, whole.
      # Body text only: the large watermark letters would interleave with it.
      continuation_text = compact(PDF::Reader.new(StringIO.new(bytes)).pages.last(pages.count { |page| page[:kind] == "continuation" })
        .flat_map { |page| page.runs(merge: true).select { |run| run.font_size < 14 }.map(&:text) }.join)
      pages.select { |page| page[:kind] == "continuation" }.flat_map { |page| page[:blocks] }.each do |block|
        expect(continuation_text).to include(compact(block[:text]))
      end
      notes = pages.select { |page| page[:kind] == "continuation" }.flat_map { |page| page[:blocks].map { |block| block[:text] } }
      %i[contract location last first label class_name].each do |key|
        expect(notes.grep(/\ANote [A-Z]*\d+\. .*#{Regexp.escape(values[key])}/)).not_to be_empty, "#{key} not in a note"
      end
      header = pages.first[:header]
      expect(header.values_at(:project_number, :project_location, :wd_number)).to all(match(/\ANote H\d+, p\. \d+\z/))
      expect(pages[1][:header].values_at(:project_number, :project_location)).to eq(header.values_at(:project_number, :project_location))
    end

    it "moves a single Other deduction label too long for its cell to a note instead of refusing" do
      label = "Child Support Garnishment - Case #2026-00418"
      rows = [ row(0, 9301) ]
      renderer = described_class.new(report: report_for(rows: rows, workers: [ worker(9301, [ { "label" => label, "amount" => "125.00" } ]) ]))
      values = renderer.field_values
      expect(values.first[:rows].first).to include(other: "125.00", other_note: "Note 1, p. 3")
      expect(values.last[:blocks].map { |block| block[:text] }).to include(a_string_including("#{label} 125.00. Total Other 125.00."))
      expect(pdf_text(renderer.generate).length).to eq(3)
      short = described_class.new(report: report_for(rows: rows, workers: [ worker(9301, [ { "label" => "Union dues", "amount" => "5.00" } ]) ]))
      expect(short.field_values.first[:rows].first[:other_note]).to eq("Union dues")
    end

    it "prints a single Other label no smaller than the floor its fit was measured at" do
      label = "Health plan premium"
      bytes = described_class.new(report: report_for(rows: [ row(0, 9701) ], workers: [ worker(9701, [ { "label" => label, "amount" => "18.40" } ]) ])).generate
      map = CertifiedPayroll::ReportFormats::WH347_2025_01_FIELDS.fetch(:payroll)
      left, right = map[:columns].fetch(:other)
      runs = PDF::Reader.new(StringIO.new(bytes)).pages.first.runs(merge: false)
        .select { |run| run.x >= left && run.x < right && run.y < map[:row_splits][0] && run.y > map[:row_tops][1] }
      expect(compact(runs.sort_by { |run| [ -run.y.round, run.x ] }.map(&:text).join)).to eq(compact(label))
      expect(runs.map(&:font_size).min).to be >= described_class::OTHER_LABEL_FLOOR
    end

    it "wraps a money figure too wide for one line in its cell instead of refusing" do
      wide = worker(9801, [ { "label" => "Union dues", "amount" => "100000.00" } ])
      renderer = described_class.new(report: report_for(rows: [ row(0, 9801) ], workers: [ wide ]))
      expect(renderer.field_values.first[:rows].first[:total_deductions]).to eq("100060.00")
      expect { renderer.generate }.not_to raise_error
    end

    it "spills a 240-character location, a long contract and subcontract number and ten WD references, pointing from page 1 and page 2" do
      refs = 10.times.map { |index| { "regime_key" => "federal_dbra", "wd_number" => "GU2026#{format('%04d', index)}", "modification_number" => index.to_s } }
      report = report_for(rows: [ row(0, 9401) ], workers: [ worker(9401, []) ], wd_references: refs)
      report.calculation_snapshot["project"].merge!("project_location" => wide_text(240, "Location"),
        "contract_number" => wide_text(80, "Contract"), "subcontract_number" => wide_text(80, "Sub"))
      renderer = described_class.new(report: report)
      values = renderer.field_values
      page1, page2 = values.first[:header], values[1][:header]
      # Numbered in reading order: the contract box comes before the location box.
      expect(page1.values_at(:project_number, :project_location, :wd_number)).to eq([ "Note H1, p. 3", "Note H2, p. 3", "Note H3, p. 3" ])
      expect(page2.values_at(:project_number, :project_location)).to eq([ "Note H1, p. 3", "Note H2, p. 3" ])
      notes = values.last[:blocks].map { |block| block[:text] }
      expect(notes.first).to start_with("Note H1. Project or contract no.: Contract ")
      expect(notes.second).to start_with("Note H2. Project location: Location ")
      expect(notes).to include(a_string_including("GU20260000 Mod 0; GU20260001 Mod 1"), a_string_including("GU20260009 Mod 9"))
      expect(values.last[:blocks].first[:heading]).to eq("Header entries in full")
      expect(pdf_text(renderer.generate).length).to eq(3)
    end

    it "keeps day hours such as 10.25 and 8.3333 on one line in their day cells" do
      r = row(0, 9501)
      r["daily"] = r["daily"].each_with_index.map do |day, index|
        day.merge("st_hours" => [ "0", "10.25", "8.3333", "10.3333", "12.4167", "9.75", "0" ][index], "ot_hours" => [ "0", "0", "0", "0", "0", "0", "10.3333" ][index])
      end
      bytes = described_class.new(report: report_for(rows: [ r ], workers: [ worker(9501, []) ])).generate
      map = CertifiedPayroll::ReportFormats::WH347_2025_01_FIELDS.fetch(:payroll)
      runs = PDF::Reader.new(StringIO.new(bytes)).pages.first.runs(merge: false)
        .select { |run| run.x >= map[:day_edges].first && run.x < map[:day_edges].last && run.y < map[:row_tops][0] && run.y > map[:row_tops][1] }
      cells = runs.group_by { |run| [ map[:day_edges].rindex { |edge| run.x >= edge }, run.y > map[:row_splits][0] ] }
      # One baseline per cell: each value on a single line, never wrapped mid-number.
      expect(cells.values.map { |cell| cell.map { |run| run.y.round(2) }.uniq.size }).to all(eq(1))
      expect(cells.values.map { |cell| cell.sort_by(&:x).map(&:text).join }).to contain_exactly("10.25", "8.3333", "10.3333", "12.4167", "9.75", "10.3333")
    end

    # Text measurements during layout (height_of on the measuring document, and Prawn text boxes, which
    # text_fits? and the split dry runs render), counted instead of timed so a slow CI runner can't flake it.
    def layout_measurements(renderer)
      scratch = renderer.send(:scratch_pdf)
      heights = 0
      boxes = 0
      allow(scratch).to receive(:height_of).and_wrap_original { |original, *args, **options| heights += 1; original.call(*args, **options) }
      allow(Prawn::Text::Box).to receive(:new).and_wrap_original { |original, *args, **options| boxes += 1; original.call(*args, **options) }
      renderer.field_values
      { heights: heights, boxes: boxes }
    end

    # The old split measured at least once per word (over 5,000 measurements, ~40s, for 2,700 words).
    # One dry run per page, or galloping plus binary search, stays around pages x log2(N): 31 and 74 here.
    let(:measurement_budget) { 150 }

    it "lays out a 2,700-word remark across continuation pages with a bounded number of text measurements" do
      words = %w[Overtime premium reconciled against the posted wage determination for this classification and week]
      remark = Array.new(2_700) { |index| words[index % words.length] }.join(" ")
      renderer = described_class.new(report: report_for(rows: [ row(0, 9601) ], workers: [ worker(9601, []) ], notes: [ remark ]))
      counts = layout_measurements(renderer)
      expect(counts.values.sum).to be < measurement_budget
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      bytes = renderer.generate
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 15 # backstop only: the old split took ~40s
      blocks = renderer.field_values.select { |page| page[:kind] == "continuation" }.flat_map { |page| page[:blocks] }
      expect(compact(blocks.map { |block| block[:text].delete_prefix("(continued) ") }.join)).to eq(compact(remark))
      expect(PDF::Reader.new(StringIO.new(bytes)).page_count).to eq(renderer.page_count)
    end

    it "splits a long remark the same way when the split is found by measuring instead of Prawn's dry run" do
      words = %w[Overtime premium reconciled against the posted wage determination for this classification and week]
      remark = Array.new(1_500) { |index| words[index % words.length] }.join(" ")
      renderer = described_class.new(report: report_for(rows: [ row(0, 9611) ], workers: [ worker(9611, []) ], notes: [ remark ]))
      allow(renderer).to receive(:words_prawn_fits).and_return(nil)
      expect(layout_measurements(renderer).values.sum).to be < measurement_budget
      blocks = renderer.field_values.select { |page| page[:kind] == "continuation" }.flat_map { |page| page[:blocks] }
      expect(blocks.length).to be >= 2
      expect(compact(blocks.map { |block| block[:text].delete_prefix("(continued) ") }.join)).to eq(compact(remark))
      expect(PDF::Reader.new(StringIO.new(renderer.generate)).page_count).to eq(renderer.page_count)
    end

    it "keeps the space after a word over 400 characters on its last piece, so no piece is spaces only" do
      renderer = described_class.new(report: report_for(rows: [ row(0, 9622) ], workers: [ worker(9622, []) ]))
      pieces = renderer.send(:tokens, "start #{'W' * 800}   end")
      expect(pieces).to eq([ "start ", "W" * 400, "#{'W' * 400}   ", "end" ])
      expect(pieces).to all(match(/\S/))
    end

    it "cuts a long run of spaces into bounded pieces too, keeping every character" do
      renderer = described_class.new(report: report_for(rows: [ row(0, 9623) ], workers: [ worker(9623, []) ]))
      text = "x#{' ' * 100_000}y"
      pieces = renderer.send(:tokens, text)
      expect(pieces.map(&:length).max).to be <= 800
      expect(pieces.join).to eq(text)
    end

    it "lays out a remark with a huge run of spaces without an empty continued piece" do
      remark = "#{'Overtime premium reconciled for this week. ' * 120}x#{' ' * 100_000}#{'Hours confirmed by the foreman. ' * 120}"
      renderer = described_class.new(report: report_for(rows: [ row(0, 9624) ], workers: [ worker(9624, []) ], notes: [ remark ]))
      expect(layout_measurements(renderer).values.sum).to be < measurement_budget
      blocks = renderer.field_values.select { |page| page[:kind] == "continuation" }.flat_map { |page| page[:blocks] }
      expect(blocks.map { |block| block[:text].delete_prefix("(continued)").strip }).to all(be_present)
      expect(compact(blocks.map { |block| block[:text].delete_prefix("(continued) ") }.join)).to eq(compact(remark))
    end

    it "never prints an empty continued piece when a long remark ends in a 400-character run and trailing spaces" do
      remark = "#{'Overtime premium reconciled for this week. ' * 240}#{'W' * 800}   "
      expect(remark.length).to be > described_class::SPLIT_MEASURE_LIMIT
      renderer = described_class.new(report: report_for(rows: [ row(0, 9621) ], workers: [ worker(9621, []) ], notes: [ remark ]))
      blocks = renderer.field_values.select { |page| page[:kind] == "continuation" }.flat_map { |page| page[:blocks] }
      expect(blocks.length).to be >= 2
      expect(blocks.map { |block| block[:text].delete_prefix("(continued)").strip }).to all(be_present)
      expect(compact(blocks.map { |block| block[:text].delete_prefix("(continued) ") }.join)).to eq(compact(remark))
    end

    it "prints a classification too long for column 3 in full on a continuation page, pointed to from the cell" do
      long_name = "Power Equipment Operator (Mechanic/Welder/Wheel Excavator) - Group VII Heavy-Duty Mobile Hydraulic Crane, Wire Rope and Lattice Boom WWWW MMMM"
      long_name += " W" * ((160 - long_name.length) / 2)
      long_name = long_name.ljust(160, "M")
      expect(long_name.length).to eq(160)
      rows = [ row(0, 9001), row(1, 9002), row(2, 9003) ]
      rows[0].merge!("classification_code" => "PEO7", "classification_name" => long_name)
      rows[1].merge!("classification_code" => "PEO7", "classification_name" => long_name)
      renderer = described_class.new(report: report_for(rows: rows, workers: rows.map { |r| worker(r["employee_id"], []) }))
      values = renderer.field_values

      cells = values.first[:rows].map { |r| r[:classification] }
      expect(cells.first(2)).to all(eq("PEO7 · Note C1, p. 3"))
      expect(cells.last).to eq("Laborer")
      continuation = values.find { |page| page[:kind] == "continuation" }
      expect(continuation[:page]).to eq(3)
      expect(continuation[:blocks].map { |block| block[:text] }).to eq([ "Note C1. PEO7: #{long_name}" ])
      expect(continuation[:blocks].first[:heading]).to eq("Labor classifications in full (Column 3)")

      text = pdf_text(renderer.generate)
      expect(text.length).to eq(3)
      expect(text[2].gsub(/\s+/, " ")).to include("Note C1. PEO7: #{long_name}")
    end

    it "points at the note alone when the code and pointer together don't fit the cell" do
      rows = [ row(0, 9101) ]
      rows[0].merge!("classification_code" => "W" * 40, "classification_name" => "W" * 160)
      values = described_class.new(report: report_for(rows: rows, workers: [ worker(9101, []) ])).field_values
      expect(values.first[:rows].first[:classification]).to eq("Note C1, p. 3")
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
