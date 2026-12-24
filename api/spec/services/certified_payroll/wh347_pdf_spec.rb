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

  it "prints no full SSN, address, phone or email of a worker" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      reports, built = golden_reports("j2_split_trades_private_ot")
      employee = built.fetch(:employee)
      employee.update_columns(address_line1: "77 Quiet Lagoon Rd", address_line2: "Unit 9", city: "Yigo", zip: "96929",
        phone: "671-555-0142", email: "worker.sample@example.test")
      text = pdf_text(described_class.new(report: reports.first).generate).join("\n")
      compact = text.gsub(/\s+/, "")

      expect(compact).not_to include("900124821")
      expect(text).not_to match(/\b900-?12-?4821\b/)
      expect(text).not_to match(/\b\d{3}-\d{2}-\d{4}\b/)
      expect(text).to include("XXX-XX-4821")
      [ "Quiet Lagoon", "Unit 9", "Yigo", "96929", "555-0142", "6715550142", "worker.sample", "@example.test" ].each do |value|
        expect(compact).not_to include(value.gsub(/\s+/, ""))
      end
      # Only the contractor's own address prints (the form asks for it).
      expect(text).to include("100 Sample Way")
    end
  end

  describe "with a synthetic snapshot" do
    let(:company) { create(:company, name: "Sample Builders LLC") }
    let(:project) { CertifiedPayrollProject.new(company: company, code: "SAMPLE-1", name: "Sample Project", contractor_role: "subcontractor") }

    def row(index, employee_id, other_count: 0)
      {
        "entry_number" => index + 1, "employee_id" => employee_id, "worker_name" => "Worker#{format('%02d', index + 1)} Sample",
        "classification_code" => "LAB", "classification_name" => "Laborer", "apprentice" => false, "apprentice_level" => nil,
        "daily" => (0..6).map { |day| { "date" => (Date.new(2026, 6, 7) + day).iso8601, "st_hours" => day.between?(1, 5) ? "8.0000" : "0.0000",
                                        "ot_hours" => day == 5 ? "1.5000" : "0.0000" } },
        "st_hours" => "40.0000", "ot_hours" => "1.5000", "basic_rate" => "15.0000", "basic_rate_display" => "15.00",
        "ot_premium_rate" => "7.5000", "ot_rate" => "22.5000", "ot_rate_display" => "22.50", "cash_in_lieu_rates" => [ "1.2500" ],
        "fringe_credit_total" => "0.00", "applied_wd_fringe_credit_total" => "0.00", "cash_in_lieu_total" => "51.88",
        "st_basic_amount" => "600.00", "ot_premium_amount" => "33.75", "project_gross" => "685.63", "wd_references" => [], "line_ids" => []
      }.tap { |r| r["other_count"] = other_count }
    end

    def worker(employee_id, other)
      total = other.sum { |item| BigDecimal(item["amount"]) } + BigDecimal("60.00")
      {
        "employee_id" => employee_id, "worker_name" => "Sample", "worker_identifier" => "XXX-XX-#{format('%04d', employee_id)}",
        "payroll_item_ids" => [ employee_id ],
        "all_work" => {
          "gross" => "685.63", "net" => format("%.2f", BigDecimal("685.63") - total), "other_net_additions" => "0.00",
          "deductions" => { "withholding_tax" => "20.00", "social_security_tax" => "30.00", "medicare_tax" => "10.00",
                            "other" => other, "total" => format("%.2f", total) }
        }
      }
    end

    def report_for(rows:, workers:, notes: nil, no_work: false)
      snapshot = {
        "schema_version" => 1, "no_work_performed" => no_work, "company_name" => company.name,
        "project" => { "code" => "SAMPLE-1", "name" => "Sample Project", "contractor_role" => "subcontractor",
                       "contract_number" => "C-100", "subcontract_number" => "S-7", "project_location" => "Sample Site" },
        "week_starting_on" => "2026-06-07", "week_ending_on" => "2026-06-13",
        "days" => (0..6).map { |day| (Date.new(2026, 6, 7) + day).iso8601 },
        "wd_references" => [ { "regime_key" => "federal_dbra", "wd_number" => "GU20260010", "modification_number" => "1" } ],
        "rows" => rows.map { |r| r.except("other_count") }, "workers" => workers, "totals" => {}, "tie_out" => {}
      }
      snapshot["notes"] = notes if notes
      CertifiedPayrollReport.new(company: company, project: project, payroll_sequence_number: 5, revision_number: 0,
        week_starting_on: Date.new(2026, 6, 7), week_ending_on: Date.new(2026, 6, 13), status: "draft", final_report: false,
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
      expect(values[1][:remarks]).to eq("Continued on page 3.")
      expect(values[2][:blocks].map { |block| block[:text] }).to eq(notes)
    end

    it "refuses a changed template instead of drawing on it" do
      renderer = described_class.new(report: report_for(rows: [ row(0, 3003) ], workers: [ worker(3003, []) ]))
      allow(Digest::SHA256).to receive(:file).and_return(instance_double(Digest::SHA256, hexdigest: "0" * 64))
      expect { renderer.generate }.to raise_error(OfficialPdfOverlay::TemplateUnavailableError, /could not be verified/)
    end
  end
end
