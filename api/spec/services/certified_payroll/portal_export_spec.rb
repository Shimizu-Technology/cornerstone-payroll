# frozen_string_literal: true

require "rails_helper"
require "csv"
require "zip"

# docs/certified-payroll/BUILD_PLAN.md CP-2.2: a weekly report as a portal
# upload file, read from its frozen snapshot only. Synthetic data only.
RSpec.describe CertifiedPayroll::PortalExport do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:laborer) { j2.fetch(:laborer) }
  let(:carpenter) { j2.fetch(:carpenter) }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  def mapping!(max_rows: 200, include_pii: false, deductions: {}, classifications: nil)
    classifications ||= { laborer.id.to_s => { "portal_craft" => "LAB", "portal_classification" => "Laborer" },
                          carpenter.id.to_s => { "portal_craft" => "CARP", "portal_classification" => "Carpenter" } }
    CertifiedPayrollPortalMapping.create!(company: company, project: project, portal_type: "custom_csv", max_rows_per_file: max_rows,
      portal_project_code: "PRJ-100", portal_contractor_id: "SUB-7", classification_mappings: classifications,
      deduction_mappings: deductions, include_pii: include_pii, pii_opted_in_at: include_pii ? Time.current : nil,
      pii_opted_in_by: include_pii ? admin : nil, created_by: admin, updated_by: admin)
  end

  def parse(bytes)
    CSV.parse(bytes.dup.force_encoding("UTF-8"), headers: true)
  end

  def worker_entry(employee, **overrides)
    { "employee_id" => employee.id, "worker_name" => employee.full_name, "last_name" => employee.last_name,
      "first_name" => employee.first_name, "middle_initial" => "", "worker_identifier" => "XXX-XX-#{employee.ssn_last_four}",
      "payroll_item_ids" => [],
      "all_work" => { "gross" => "100.00", "net" => "80.00", "other_net_additions" => "0.00",
                      "deductions" => { "withholding_tax" => "10.00", "social_security_tax" => "6.20", "medicare_tax" => "1.45",
                                        "other" => [ { "label" => "Union dues", "amount" => "2.35" } ], "total" => "20.00" } } }
      .merge(overrides)
  end

  def row_entry(number, employee, classification)
    { "entry_number" => number, "employee_id" => employee.id, "worker_name" => employee.full_name,
      "classification_id" => classification.id, "classification_code" => classification.code, "classification_name" => classification.name,
      "apprentice" => false, "apprentice_level" => nil,
      "daily" => (7..13).map { |day| { "date" => "2026-06-%02d" % day, "st_hours" => "1.0000", "ot_hours" => "0.0000" } },
      "st_hours" => "7.0000", "ot_hours" => "0.0000", "basic_rate" => "11.4500", "ot_rate" => nil,
      "fringe_credit_total" => "0.00", "cash_in_lieu_total" => "0.00", "project_gross" => "80.15", "line_ids" => [] }
  end

  # A schema-v2 snapshot with one row per worker (rows_count workers), written straight to the table.
  def synthetic_report!(rows_count:, employees: nil, status: "draft", **attributes)
    employees ||= Array.new(rows_count) { |index| create(:employee, company: company, first_name: "Worker#{index}", last_name: "Sample#{index}") }
    snapshot = {
      "schema_version" => 2, "no_work_performed" => false, "company_name" => company.name, "company_address" => "1 Sample Way",
      "project" => { "code" => project.code, "name" => project.name }, "week_starting_on" => "2026-06-07", "week_ending_on" => "2026-06-13",
      "days" => (7..13).map { |day| "2026-06-%02d" % day },
      "rows" => employees.each_with_index.map { |employee, index| row_entry(index + 1, employee, laborer) },
      "workers" => employees.map { |employee| worker_entry(employee) }
    }
    raw_certified_report!(company: company, project: project, actor: admin, calculation_snapshot: snapshot, status: status, **attributes)
  end

  describe "format registry" do
    it "registers custom_csv_v1 with an exact, pinned header list, and leaves LCPtracker and eMars without a guessed format" do
      format = CertifiedPayroll::PortalFormats.current!("custom_csv")
      expect(format.key).to eq("custom_csv_v1")
      expect(format.version).to eq(1)
      expect(format.headers).to eq([
        "Format", "Portal Project Code", "Portal Contractor ID", "Project Code", "Payroll Number", "Revision", "Report Status",
        "Final Report", "Week Starting", "Week Ending", "Row Number", "Worker ID", "Last Name", "First Name", "Middle Initial",
        "Worker Status", "Apprentice Level", "Portal Craft", "Portal Classification", "Classification Code",
        "Day 1 Date", "Day 1 ST Hours", "Day 1 OT Hours", "Day 2 Date", "Day 2 ST Hours", "Day 2 OT Hours",
        "Day 3 Date", "Day 3 ST Hours", "Day 3 OT Hours", "Day 4 Date", "Day 4 ST Hours", "Day 4 OT Hours",
        "Day 5 Date", "Day 5 ST Hours", "Day 5 OT Hours", "Day 6 Date", "Day 6 ST Hours", "Day 6 OT Hours",
        "Day 7 Date", "Day 7 ST Hours", "Day 7 OT Hours",
        "Total ST Hours", "Total OT Hours", "ST Rate", "OT Rate", "Fringe Credit", "Cash In Lieu", "Project Gross",
        "All Work Gross", "Withholding Tax", "Social Security Tax", "Medicare Tax", "Other Deductions", "Other Deductions Detail",
        "Total Deductions", "Net Pay"
      ])
      expect(format.pii_headers).to eq([ "SSN", "Address Line 1", "Address Line 2", "City", "State", "ZIP", "Phone", "Email" ])
      # A released list never changes: a different list is a new version key.
      CertifiedPayroll::PortalFormats::FORMATS.each_value do |registered|
        expect(CertifiedPayroll::PortalFormats.headers_digest(registered)).to eq(CertifiedPayroll::PortalFormats::HEADERS_SHA256.fetch(registered.key))
        expect(registered.key).to eq("#{registered.portal_type}_v#{registered.version}")
      end

      %w[lcptracker emars].each do |portal|
        expect(CertifiedPayroll::PortalFormats.available?(portal)).to be(false)
        expect { CertifiedPayroll::PortalFormats.current!(portal) }.to raise_error(CertifiedPayroll::PortalFormats::Unavailable, /isn't available yet/)
      end
    end
  end

  describe "J4: a large week splits into several files" do
    it "writes 200 + 50 rows with the header in each file, never splitting or repeating a row, in a stable ZIP" do
      report = synthetic_report!(rows_count: 250)
      export = described_class.new(report: report, mapping: mapping!(max_rows: 200, deductions: { "Union dues" => "UD" }))

      expect(export.files.map(&:rows)).to eq([ 200, 50 ])
      expect(export.files.map(&:name)).to eq([
        "Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT_part_1_of_2.csv",
        "Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT_part_2_of_2.csv"
      ])
      expect(export.filename).to eq("Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT.zip")
      expect(export.content_type).to eq("application/zip")

      tables = export.files.map { |file| parse(file.bytes) }
      tables.each { |table| expect(table.headers).to eq(CertifiedPayroll::PortalFormats::CUSTOM_CSV_V1_HEADERS) }
      numbers = tables.flat_map { |table| table.map { |row| row["Row Number"].to_i } }
      expect(numbers).to eq((1..250).to_a)

      entries = []
      Zip::InputStream.open(StringIO.new(export.bytes)) do |zip|
        while (entry = zip.get_next_entry)
          entries << [ entry.name, zip.read ]
        end
      end
      expect(entries).to eq(export.files.map { |file| [ file.name, file.bytes ] })
    end

    it "keeps a week that fits in one plain CSV, and a No Work week as a header-only file" do
      export = described_class.new(report: synthetic_report!(rows_count: 3), mapping: mapping!(max_rows: 3, deductions: { "Union dues" => "UD" }))
      expect(export.files.map(&:rows)).to eq([ 3 ])
      expect(export.filename).to eq("Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT.csv")
      expect(export.content_type).to eq("text/csv; charset=utf-8")

      no_work = raw_certified_report!(company: company, project: project, actor: admin, week: Date.new(2026, 6, 14), number: 2,
        calculation_snapshot: { "schema_version" => 2, "no_work_performed" => true, "company_address" => "", "project" => { "code" => project.code },
                                "week_starting_on" => "2026-06-14", "week_ending_on" => "2026-06-20", "rows" => [], "workers" => [] })
      export = described_class.new(report: no_work, mapping: CertifiedPayrollPortalMapping.find_by!(project: project))
      expect(export.files.map(&:rows)).to eq([ 0 ])
      expect(export.bytes.lines.size).to eq(1)
    end

    it "refuses unmapped classifications and deductions, naming each one" do
      report = synthetic_report!(rows_count: 2)
      export = described_class.new(report: report, mapping: mapping!(classifications: {}, deductions: {}))
      expect { export.bytes }.to raise_error(described_class::Unmapped) { |error|
        expect(error.details.map { |detail| detail[:kind] }).to eq(%w[classification deduction])
        expect(error.message).to include("Classification LAB", "Deduction “Union dues”")
      }
    end

    it "matches a label with stray spaces to its trimmed code, once" do
      report = synthetic_report!(rows_count: 2)
      snapshot = report.calculation_snapshot
      snapshot["workers"].each { |worker| worker["all_work"]["deductions"]["other"] = [ { "label" => "Union dues ", "amount" => "2.35" } ] }
      snapshot["workers"].first["all_work"]["deductions"]["other"] << { "label" => " Union dues", "amount" => "1.00" }
      report.update_columns(calculation_snapshot: snapshot)

      unmapped = described_class.new(report: report.reload, mapping: mapping!(deductions: {}))
      expect { unmapped.bytes }.to raise_error(described_class::Unmapped) { |error|
        expect(error.details.select { |detail| detail[:kind] == "deduction" }.map { |detail| detail[:key] }).to eq([ "Union dues" ])
      }
      mapped = described_class.new(report: report, mapping: CertifiedPayrollPortalMapping.last.tap { |row| row.update!(deduction_mappings: { "Union dues" => "UD" }) })
      expect(parse(mapped.bytes).first["Other Deductions Detail"]).to eq("UD=2.35; UD=1.00")
    end
  end

  describe "personal details" do
    let(:worker) do
      create(:employee, company: company, first_name: "Rosa", last_name: "Sample", ssn_encrypted: "100-70-9123",
        address_line1: "77 Quiet Lagoon Rd", city: "Hagatna", state: "GU", zip: "96910")
    end

    it "leaves out full SSN, address, phone and email by default, identifying the worker by the masked ID" do
      report = synthetic_report!(rows_count: 1, employees: [ worker ])
      export = described_class.new(report: report, mapping: mapping!(deductions: { "Union dues" => "UD" }))
      text = export.bytes.dup.force_encoding("UTF-8")

      expect(export.pii_included?).to be(false)
      expect(parse(export.bytes).headers).not_to include("SSN", "Address Line 1", "Phone", "Email")
      expect(parse(export.bytes).first["Worker ID"]).to eq("XXX-XX-9123")
      expect(text).not_to include("100-70-9123", "100709123", "Quiet Lagoon", "96910")
      expect(export.audit_metadata).to include(pii_included: false)
    end

    it "adds them only when the mapping opts in, and still records digests only for the audit" do
      report = synthetic_report!(rows_count: 1, employees: [ worker ])
      export = described_class.new(report: report, mapping: mapping!(include_pii: true, deductions: { "Union dues" => "UD" }))
      row = parse(export.bytes).first

      expect(export.pii_included?).to be(true)
      expect(parse(export.bytes).headers.last(8)).to eq(CertifiedPayroll::PortalFormats::CUSTOM_CSV_V1_PII_HEADERS)
      expect(row.to_h.slice("SSN", "Address Line 1", "City", "State", "ZIP")).to eq(
        "SSN" => "100-70-9123", "Address Line 1" => "77 Quiet Lagoon Rd", "City" => "Hagatna", "State" => "GU", "ZIP" => "96910"
      )
      expect(row["Worker ID"]).to eq("XXX-XX-9123")
      expect(export.audit_metadata.to_json).not_to include("100-70-9", "Quiet Lagoon", "Rosa")
      expect(export.audit_metadata).to include(pii_included: true)
    end

    it "reads personal details live, so it stamps the export time on the file name and audit entry" do
      report = synthetic_report!(rows_count: 1, employees: [ worker ])
      map = mapping!(include_pii: true, deductions: { "Union dues" => "UD" })
      first = described_class.new(report: report, mapping: map, exported_at: Time.utc(2026, 6, 20, 1, 2, 3))
      expect(first.filename).to eq("Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT_PII_exported_20260620T010203Z.csv")
      expect(first.audit_metadata).to include(exported_at: "2026-06-20T01:02:03Z")
      first_bytes = first.bytes

      worker.update!(address_line1: "12 Harbor View Ln")
      second = described_class.new(report: report.reload, mapping: map.reload, exported_at: Time.utc(2026, 6, 21, 1, 2, 3))
      expect(parse(second.bytes).first["Address Line 1"]).to eq("12 Harbor View Ln")
      expect(second.bytes).not_to eq(first_bytes)
      expect(second.filename).to end_with("_PII_exported_20260621T010203Z.csv")
    end
  end

  it "neutralizes cells a spreadsheet would read as a formula and keeps plain numbers" do
    formulas = [ "=HYPERLINK(\"http://example.test\")", "+SUM(A1)", "-2+3", "@cmd", "\tTabbed", "\rReturn", "＝FULLWIDTH",
      " =SUM(A1)", "\u00A0=1+1", "\u200B=1+1", "\uFEFF=1+1", "\u0007=1+1", "−1+1", "\n=1+1", "-=cmd" ]
    employees = formulas.each_index.map { |index| create(:employee, company: company, first_name: "Sample", last_name: "Plain#{index}") }
    report = synthetic_report!(rows_count: formulas.size, employees: employees)
    snapshot = report.calculation_snapshot
    snapshot["workers"].each_with_index { |worker, index| worker["last_name"] = formulas[index] }
    snapshot["workers"][0]["all_work"]["deductions"]["other"] = [ { "label" => "Union dues", "amount" => "-2.35" } ]
    report.update_columns(calculation_snapshot: snapshot)

    export = described_class.new(report: report.reload, mapping: mapping!(deductions: { "Union dues" => "=1+1" }))
    rows = parse(export.bytes).to_a.drop(1)
    expect(rows.map { |row| row[12] }).to eq(formulas.map { |value| "'#{value}" })
    first = parse(export.bytes).first
    expect(first["Other Deductions"]).to eq("-2.35")
    expect(first["Other Deductions Detail"]).to eq("'=1+1=-2.35")
    expect(first["Project Gross"]).to eq("80.15")
  end

  it "gives byte-identical files and names from the same snapshot with personal details off, even after worker records change" do
    report = synthetic_report!(rows_count: 5)
    map = mapping!(max_rows: 2, deductions: { "Union dues" => "UD" })
    first_export = described_class.new(report: report, mapping: map)
    first = first_export.bytes
    travel 3.days
    Employee.where(company_id: company.id).find_each { |employee| employee.update!(address_line1: "1 Changed St") }
    second_export = described_class.new(report: CertifiedPayrollReport.find(report.id), mapping: CertifiedPayrollPortalMapping.find(map.id))
    second = second_export.bytes
    expect(second).to eq(first)
    expect(second_export.filename).to eq(first_export.filename)
    expect(second_export.audit_metadata[:exported_at]).not_to eq(first_export.audit_metadata[:exported_at])
    expect(second.encoding).to eq(Encoding::BINARY)
    expect(second).to start_with("PK")
  end

  it "refuses a superseded revision and a snapshot from before exports existed, in plain words" do
    map = mapping!
    outdated = raw_certified_report!(company: company, project: project, actor: admin, calculation_snapshot: { "schema_version" => 1, "rows" => [] })
    expect(described_class.unavailable_reason(outdated)).to include("Rebuild it to export it")
    expect { described_class.new(report: outdated, mapping: map).bytes }.to raise_error(described_class::Refused, /Rebuild it/)

    superseded = CertifiedPayrollReport.new(status: "superseded")
    expect(described_class.unavailable_reason(superseded)).to eq(described_class::SUPERSEDED_MESSAGE)
  end

  it "ties the golden J2 report's rows to its snapshot and its All Work columns to the committed paycheck" do
    input = YAML.safe_load_file(Rails.root.join("spec/fixtures/certified_payroll/golden/j2_split_trades_private_ot/input.yml"))
    built = build_certified_golden_case(input)
    golden_admin, employee = built.values_at(:admin, :employee)
    golden_project = built.fetch(:projects).values.first
    built.fetch(:runs).each do |key, run|
      certified_calculate!(run, employee, **built.fetch(:worksheets).fetch(key))
      certified_commit!(run, golden_admin)
    end
    report = CertifiedPayroll::Reports.build!(project: golden_project.reload, week_starting_on: "2026-06-07", final_report: false, actor: golden_admin)
    snapshot = report.calculation_snapshot
    before = snapshot.deep_dup
    classifications = snapshot["rows"].to_h { |row| [ row["classification_id"].to_s, { "portal_craft" => "C-#{row['classification_code']}" } ] }
    labels = snapshot["workers"].flat_map { |entry| entry.dig("all_work", "deductions", "other").map { |other| other["label"] } }
    mapping = CertifiedPayrollPortalMapping.create!(company: report.company, project: golden_project, portal_type: "custom_csv",
      classification_mappings: classifications, deduction_mappings: labels.index_with { |label| "D-#{label.first(3)}" },
      created_by: golden_admin, updated_by: golden_admin)

    table = parse(described_class.new(report: report, mapping: mapping).bytes)
    item = PayrollItem.find(snapshot["workers"].first["payroll_item_ids"].first)
    expect(table.size).to eq(snapshot["rows"].size)
    expect(table.size).to be >= 2
    expect(table.sum { |row| BigDecimal(row["Project Gross"]) }).to eq(BigDecimal(snapshot.dig("totals", "project_gross")))
    expect(table.sum { |row| BigDecimal(row["Total ST Hours"]) }).to eq(BigDecimal(snapshot.dig("totals", "st_hours")))
    expect(table.sum { |row| BigDecimal(row["Total OT Hours"]) }).to eq(BigDecimal(snapshot.dig("totals", "ot_hours")))
    # All Work columns print once per worker, on the first row, as on the WH-347, and equal the paycheck.
    expect(table.map { |row| row["All Work Gross"] }.compact).to eq([ format("%.2f", item.gross_pay) ])
    expect(table.first["Net Pay"]).to eq(format("%.2f", item.net_pay))
    expect(table.first["Total Deductions"]).to eq(format("%.2f", item.total_deductions))
    expect(report.reload.calculation_snapshot).to eq(before) # nothing recalculated or written
  end
end
