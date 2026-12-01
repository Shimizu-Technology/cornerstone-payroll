# frozen_string_literal: true

require "rails_helper"
require "csv"
require "roo"

RSpec.describe "Track C B8-B9: Cornerstone universal workbook, merged apply path, and schedule rules" do
  let(:xlsx_mime) { "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" }
  let(:csv_mime) { "text/csv" }

  let(:organization) { create(:organization) }
  let(:company) do
    create(
      :company,
      organization: organization,
      name: "Fixture Payroll Client",
      pay_frequency: pay_frequency,
      payroll_intake_source_types: [ "cornerstone_workbook" ]
    )
  end
  let(:pay_frequency) { "biweekly" }
  let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
  let!(:workweek) do
    CompanyWorkweek.create!(
      company: company,
      starts_on_weekday: 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 1, 1),
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: staff,
      confirmed_at: Time.current,
      notes: "Confirmed Sunday workweek for Track C B8-B9 specs"
    )
  end
  let(:period_start) { Date.new(2026, 6, 14) }
  let(:period_end) { Date.new(2026, 6, 27) }
  let(:pay_date) { Date.new(2026, 7, 3) }
  let(:pay_period) do
    create(
      :pay_period,
      company: company,
      company_workweek: workweek,
      start_date: period_start,
      end_date: period_end,
      pay_date: pay_date,
      status: "draft"
    )
  end
  let!(:employee_01) { create(:employee, company: company, first_name: "Employee", last_name: "01", pay_rate: 20.00) }
  let!(:employee_02) { create(:employee, company: company, first_name: "Employee", last_name: "02", pay_rate: 25.00) }
  let!(:inactive_employee) do
    create(:employee, company: company, first_name: "Employee", last_name: "03", status: "terminated", termination_date: Date.new(2026, 5, 1), pay_rate: 18.00)
  end
  let!(:tax_config) do
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    config
  end

  let(:stored_objects) { {} }
  let(:storage) do
    entries = stored_objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data.respond_to?(:read) ? File.binread(data.path) : data }
      store.define_singleton_method(:download_with_limit) { |key, max_bytes:| entries.fetch(key).byteslice(0, max_bytes) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end

  before do
    allow(R2StorageService).to receive(:new).and_return(storage)
  end

  def upload_for(filename, bytes, content_type)
    tempfile = Tempfile.new([ "b8-upload", File.extname(filename) ])
    tempfile.binmode
    tempfile.write(bytes)
    tempfile.rewind
    @tempfiles ||= []
    @tempfiles << tempfile
    ActionDispatch::Http::UploadedFile.new(tempfile: tempfile, filename: filename, type: content_type)
  end

  after do
    Array(@tempfiles).each(&:close!)
  end

  def build_xlsx_bytes(rows:, company_override: company, period_override: pay_period, schema_version: PayrollIntake::UniversalWorkbook::Template::SCHEMA_VERSION)
    package = Axlsx::Package.new
    workbook = package.workbook
    workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::START_SHEET) do |sheet|
      sheet.add_row([ "Cornerstone universal payroll workbook" ])
      sheet.add_row([ "Schema version", schema_version ])
      sheet.add_row([ "Company ID", company_override.id ])
      sheet.add_row([ "Company", company_override.name ])
      sheet.add_row([ "Pay period start", period_override.start_date ])
      sheet.add_row([ "Pay period end", period_override.end_date ])
      sheet.add_row([ "Pay date", period_override.pay_date ])
    end
    workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::PAYROLL_SHEET) do |sheet|
      sheet.add_row(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
      rows.each { |row| sheet.add_row(row) }
    end
    package.to_stream.read
  end

  def build_csv_bytes(rows:, headers: PayrollIntake::UniversalWorkbook::Template::COLUMNS)
    CSV.generate do |csv|
      csv << headers
      rows.each { |row| csv << row }
    end
  end

  describe "Descriptor registration" do
    it "registers cornerstone_workbook with Employee ID matching, portal slot, and template formats" do
      descriptor = PayrollIntake::Registry.fetch("cornerstone_workbook")
      expect(descriptor).to have_attributes(
        key: "cornerstone_workbook",
        label: "Cornerstone payroll workbook",
        parser_version: "cornerstone_workbook:v2",
        extraction: "deterministic",
        employee_match: "employee_id",
        tips_default: "paid_in_check",
        overtime_mode: "weekly_split",
        workweek_alignment: "aligned"
      )
      expect(descriptor.accepts_pasted_text?).to be(false)
      expect(descriptor.portal_submittable?).to be(true)
      expect(descriptor.portal_role_map).to eq("payroll_workbook" => "cornerstone_workbook")
      expect(descriptor.default_required_source_roles).to eq([ "cornerstone_workbook" ])

      slot = descriptor.file_slot("cornerstone_workbook")
      expect(slot.accept).to eq(%w[.xlsx .csv])
      expect(slot.template_formats).to eq(%w[xlsx csv])
      expect(slot.provides).to include("pto_hours", "holiday_hours", "bonus", "one_time_earnings", "loan_deduction")
    end
  end

  describe "Template generation (XLSX and CSV parity)" do
    it "generates per-pay-period XLSX and CSV with identical columns and pre-filled active Employee IDs" do
      generator = PayrollIntake::UniversalWorkbook::Template.new(pay_period: pay_period)
      xlsx_bytes = generator.generate_xlsx
      csv_text = generator.generate_csv

      tempfile = Tempfile.new([ "template", ".xlsx" ])
      tempfile.binmode
      tempfile.write(xlsx_bytes)
      tempfile.close
      (@tempfiles ||= []) << tempfile

      xlsx = Roo::Spreadsheet.open(tempfile.path, extension: :xlsx)
      expect(xlsx.sheets).to eq([ "START HERE", "PAYROLL" ])

      start_sheet = xlsx.sheet("START HERE")
      metadata = (1..start_sheet.last_row).each_with_object({}) do |row_num, acc|
        label = start_sheet.cell(row_num, 1).to_s.strip
        acc[label] = start_sheet.cell(row_num, 2) if label.present?
      end
      expect(metadata.fetch("Schema version")).to eq("cornerstone-universal-workbook/v1")
      expect(metadata.fetch("Company ID").to_i).to eq(company.id)
      expect(metadata.fetch("Pay period start").to_date).to eq(period_start)
      expect(metadata.fetch("Pay period end").to_date).to eq(period_end)
      expect(metadata.fetch("Pay date").to_date).to eq(pay_date)

      payroll_sheet = xlsx.sheet("PAYROLL")
      xlsx_headers = (1..payroll_sheet.last_column).map { |col| payroll_sheet.cell(1, col) }
      csv_rows = CSV.parse(csv_text)
      csv_headers = csv_rows.first

      expect(xlsx_headers).to eq(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
      expect(csv_headers).to eq(xlsx_headers)
      expect(xlsx_headers).to include(
        "Employee ID", "Employee", "Week 1 Hours", "Week 2 Hours",
        "Regular Hours", "Overtime Hours", "PTO Hours", "Holiday Hours",
        "Tips", "Tips Already Paid (YES/NO)", "Bonus",
        "One-Time Item Type", "One-Time Item Label", "One-Time Item Amount",
        "Loan Deduction", "Notes"
      )

      xlsx_employee_ids = (2..payroll_sheet.last_row).map { |row_num| payroll_sheet.cell(row_num, 1).to_i }
      xlsx_employee_names = (2..payroll_sheet.last_row).map { |row_num| payroll_sheet.cell(row_num, 2).to_s }
      csv_employee_ids = csv_rows.drop(1).map { |row| row[0].to_i }
      csv_employee_names = csv_rows.drop(1).map { |row| row[1].to_s }

      expect(xlsx_employee_ids).to eq([ employee_01.id, employee_02.id ])
      expect(csv_employee_ids).to eq([ employee_01.id, employee_02.id ])
      expect(xlsx_employee_ids).not_to include(inactive_employee.id)
      expect(csv_employee_ids).not_to include(inactive_employee.id)
      expect(xlsx_employee_names).to eq([ "Employee 01", "Employee 02" ])
      expect(csv_employee_names).to eq([ "Employee 01", "Employee 02" ])
    end
  end

  describe "Strict parsing edge cases with BigDecimal numeric assertions" do
    it "parses identical numeric BigDecimal rows from XLSX and CSV" do
      data_rows = [
        [ employee_01.id, "Employee 01", "42.25", "37.75", "", "", "4.50", "8.00", "$125.40", "YES", "$250.00", "REIMBURSEMENT", "Uniform", "$34.99", "$45.25", "Clean row" ],
        [ employee_02.id, "Employee 02", "", "", "", "", "", "", "", "", "", "", "", "", "", "" ] # blank input row skipped
      ]

      xlsx_parsed = PayrollIntake::UniversalWorkbook::Parser.parse_file(
        upload_for("payroll.xlsx", build_xlsx_bytes(rows: data_rows), xlsx_mime),
        company: company,
        pay_period: pay_period
      )
      csv_parsed = PayrollIntake::UniversalWorkbook::Parser.parse_file(
        upload_for("payroll.csv", build_csv_bytes(rows: data_rows), csv_mime),
        company: company,
        pay_period: pay_period
      )

      expect(xlsx_parsed[:rows].length).to eq(1)
      expect(csv_parsed[:rows].length).to eq(1)

      [ xlsx_parsed[:rows].sole, csv_parsed[:rows].sole ].each do |row|
        expect(row[:parse_errors]).to be_empty
        expect(row[:employee_id]).to eq(employee_01.id)
        expect(row[:week1_hours]).to eq(BigDecimal("42.25"))
        expect(row[:week2_hours]).to eq(BigDecimal("37.75"))
        expect(row[:pto_hours]).to eq(BigDecimal("4.50"))
        expect(row[:holiday_hours]).to eq(BigDecimal("8.00"))
        expect(row[:tips]).to eq(BigDecimal("125.40"))
        expect(row[:tips_already_paid]).to be(true)
        expect(row[:bonus]).to eq(BigDecimal("250.00"))
        expect(row[:loan_deduction]).to eq(BigDecimal("45.25"))
        expect(row[:payroll_components].sole).to include(
          component_type: "REIMBURSEMENT",
          label: "Uniform",
          amount: BigDecimal("34.99"),
          kind: "addition",
          tax_treatment: "non_taxable_addition"
        )
      end
    end

    it "rejects negative hours, malformed numbers, truthy-string booleans, and invalid one-time items as row-level errors without crashing" do
      bad_rows = [
        [ employee_01.id, "Employee 01", "-5.00", "40", "", "", "forty", "-2", "abc", "maybe", "-10", "UNKNOWN_TYPE", "Bad", "0", "-5", "" ],
        [ employee_02.id, "Employee 02", "40", "40", "", "", "", "", "10", "true", "", "", "", "", "", "" ]
      ]
      csv_file = upload_for("edge-cases.csv", build_csv_bytes(rows: bad_rows), csv_mime)
      parsed = PayrollIntake::UniversalWorkbook::Parser.parse_file(csv_file, company: company, pay_period: pay_period)

      row1 = parsed[:rows][0]
      codes1 = row1[:parse_errors].map { |err| err.fetch(:code) }
      expect(codes1).to include(
        "negative_hours",
        "invalid_pto_hours",
        "invalid_tips",
        "invalid_tips_already_paid",
        "negative_amount",
        "invalid_one_time_item_type",
        "invalid_one_time_item_amount"
      )

      row2 = parsed[:rows][1]
      expect(row2[:parse_errors].map { |err| err.fetch(:code) }).to eq([ "invalid_tips_already_paid" ])
    end

    it "matches strictly by Employee ID and never falls back to employee name" do
      # Row 1: exact active employee name, but wrong Employee ID -> MUST NOT match employee_01!
      # Row 2: inactive employee ID -> MUST NOT match!
      # Row 3: valid Employee ID with edited/mismatched name -> MUST match employee_02 by ID!
      rows = [
        [ 999_999, "Employee 01", "40", "40", "", "", "", "", "", "", "", "", "", "", "", "" ],
        [ inactive_employee.id, "Employee 03", "40", "40", "", "", "", "", "", "", "", "", "", "", "", "" ],
        [ employee_02.id, "Renamed In Sheet", "38.50", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      ]
      file = upload_for("id-match.csv", build_csv_bytes(rows: rows), csv_mime)
      preview = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ file ],
        actor: staff
      ).call
      session = preview.fetch(:session)

      row_unknown, row_inactive, row_matched = session.rows.in_order.to_a
      expect(row_unknown.employee_id).to be_nil
      expect(row_unknown.errors_payload.map { |e| e["code"] }).to include("unmatched_employee_id")

      expect(row_inactive.employee_id).to be_nil
      expect(row_inactive.errors_payload.map { |e| e["code"] }).to include("inactive_employee_id")
      expect(row_inactive.errors_payload.first["message"]).to include("terminated")

      expect(row_matched.employee_id).to eq(employee_02.id)
      expect(row_matched.match_method).to eq("employee_id")
      expect(row_matched.errors_payload).to be_empty
    end

    it "rejects an XLSX belonging to a different client or pay period" do
      other_company = create(:company, organization: organization)
      wrong_company_xlsx = upload_for("wrong-company.xlsx", build_xlsx_bytes(rows: [], company_override: other_company), xlsx_mime)
      expect {
        PayrollIntake::UniversalWorkbook::Parser.parse_file(wrong_company_xlsx, company: company, pay_period: pay_period)
      }.to raise_error(ArgumentError, /belongs to another client/)

      wrong_period = build(:pay_period, company: company, start_date: period_start - 14, end_date: period_end - 14, pay_date: pay_date - 14)
      wrong_period_xlsx = upload_for("wrong-period.xlsx", build_xlsx_bytes(rows: [], period_override: wrong_period), xlsx_mime)
      expect {
        PayrollIntake::UniversalWorkbook::Parser.parse_file(wrong_period_xlsx, company: company, pay_period: pay_period)
      }.to raise_error(ArgumentError, /start date/)
    end
  end

  describe "Preview -> Apply through the merged PayrollIntake::ApplyService path" do
    it "applies hours, PTO, holiday, tips (with per-row override), bonus, one-time item, and loan deduction end-to-end" do
      rows = [
        [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "8.00", "4.00", "150.25", "YES", "300.00", "REIMBURSEMENT", "Parking Pass", "25.50", "50.00", "Biweekly sample" ],
        [ employee_02.id, "Employee 02", "40.00", "40.00", "", "", "0", "0", "80.00", "", "", "", "", "", "0", "Default tips paid in check" ]
      ]
      xlsx_file = upload_for("biweekly.xlsx", build_xlsx_bytes(rows: rows), xlsx_mime)

      preview_result = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ xlsx_file ],
        actor: staff
      ).call
      session = preview_result.fetch(:session)
      expect(session.status).to eq("previewed")
      expect(session.documents.sole.source_role).to eq("cornerstone_workbook")

      row_overrides = session.rows.in_order.map { |row| { id: row.id, disposition: "included" } }
      apply_result = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: row_overrides,
        actor: staff
      ).call

      expect(apply_result[:errors]).to be_empty
      expect(apply_result[:applied].length).to eq(2)
      expect(session.reload.status).to eq("applied")
      expect(pay_period.reload.status).to eq("calculated")

      item_01 = pay_period.payroll_items.find_by!(employee: employee_01)
      # Biweekly 29 CFR 778.104: Week 1 = 45 (40 reg + 5 OT), Week 2 = 35 (35 reg + 0 OT) => 75 reg + 5 OT!
      expect(item_01.hours_worked).to eq(BigDecimal("75.00"))
      expect(item_01.overtime_hours).to eq(BigDecimal("5.00"))
      expect(item_01.pto_hours).to eq(BigDecimal("8.00"))
      expect(item_01.holiday_hours).to eq(BigDecimal("4.00"))
      expect(item_01.reported_tips).to eq(BigDecimal("150.25"))
      expect(item_01.tips_paid_out).to eq(BigDecimal("150.25"))
      expect(item_01.bonus).to eq(BigDecimal("300.00"))
      expect(item_01.bonus_source).to eq("import")
      expect(item_01.loan_deduction).to eq(BigDecimal("50.00"))
      expect(item_01.import_source).to eq("cornerstone_workbook")
      expect(item_01.import_origin).to eq("intake")

      # Exact gross check: (75 + 8 + 4)*$20 + 5*$30 + $150.25 tips + $300 bonus = $1740 + $150 + $150.25 + $300 = $2340.25
      expect(item_01.gross_pay).to eq(BigDecimal("2340.25"))
      reimbursement = item_01.payroll_item_field_entries.find_by!(label: "Parking Pass")
      expect(reimbursement).to have_attributes(
        amount: BigDecimal("25.50"),
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        source: "import"
      )

      item_02 = pay_period.payroll_items.find_by!(employee: employee_02)
      expect(item_02.hours_worked).to eq(BigDecimal("80.00"))
      expect(item_02.overtime_hours).to eq(BigDecimal("0.00"))
      expect(item_02.reported_tips).to eq(BigDecimal("80.00"))
      expect(item_02.tips_paid_out).to eq(BigDecimal("0.00"))
    end
  end

  describe "Schedule rules (29 CFR 778.104) with numeric overtime examples" do
    context "weekly schedule (7-day legal workweek)" do
      let(:pay_frequency) { "weekly" }
      let(:period_start) { Date.new(2026, 6, 14) }
      let(:period_end) { Date.new(2026, 6, 20) }
      let(:pay_date) { Date.new(2026, 6, 26) }

      it "calculates overtime over 40h in the single 7-day workweek and rejects nonzero Week 2 hours" do
        csv_file = upload_for("weekly.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "46.50", "", "", "", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        session = PayrollIntake::PreviewService.new(
          pay_period: pay_period,
          source_type: "cornerstone_workbook",
          files: [ csv_file ],
          actor: staff
        ).call.fetch(:session)

        result = PayrollIntake::ApplyService.new(
          session: session,
          row_overrides: [ { id: session.rows.sole.id, disposition: "included" } ],
          actor: staff
        ).call

        expect(result[:errors]).to be_empty
        item = pay_period.payroll_items.find_by!(employee: employee_01)
        expect(item.hours_worked).to eq(BigDecimal("40.00"))
        expect(item.overtime_hours).to eq(BigDecimal("6.50"))
        # 40 * $20 + 6.50 * $30 = $800 + $195 = $995.00
        expect(item.gross_pay).to eq(BigDecimal("995.00"))

        bad_csv = upload_for("weekly-bad.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "40.00", "5.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)
        bad_session = PayrollIntake::PreviewService.new(
          pay_period: pay_period,
          source_type: "cornerstone_workbook",
          files: [ bad_csv ],
          actor: staff,
          supersedes_package_id: session.package_id,
          supersession_reason: "Testing weekly Week 2 rejection"
        ).call.fetch(:session)
        expect(bad_session.rows.sole.errors_payload.map { |e| e["code"] }).to include("week2_not_allowed_on_weekly")
      end
    end

    context "biweekly schedule (two independent 7-day legal workweeks)" do
      let(:pay_frequency) { "biweekly" }

      it "calculates overtime per 7-day workweek without averaging (45h + 35h = 75 reg + 5 OT, not 80 reg)" do
        csv_file = upload_for("biweekly-ot.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "", "", "", "", "", "", "", "" ],
          [ employee_02.id, "Employee 02", "42.25", "44.50", "", "", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        session = PayrollIntake::PreviewService.new(
          pay_period: pay_period,
          source_type: "cornerstone_workbook",
          files: [ csv_file ],
          actor: staff
        ).call.fetch(:session)

        result = PayrollIntake::ApplyService.new(
          session: session,
          row_overrides: session.rows.in_order.map { |r| { id: r.id, disposition: "included" } },
          actor: staff
        ).call

        expect(result[:errors]).to be_empty
        item_01 = pay_period.payroll_items.find_by!(employee: employee_01)
        expect(item_01.hours_worked).to eq(BigDecimal("75.00"))
        expect(item_01.overtime_hours).to eq(BigDecimal("5.00"))
        # 75 * $20 + 5 * $30 = $1500 + $150 = $1650.00
        expect(item_01.gross_pay).to eq(BigDecimal("1650.00"))

        item_02 = pay_period.payroll_items.find_by!(employee: employee_02)
        expect(item_02.hours_worked).to eq(BigDecimal("80.00"))
        expect(item_02.overtime_hours).to eq(BigDecimal("6.75"))
        # 80 * $25 + 6.75 * $37.50 = $2000 + $253.125 -> $2253.13
        expect(item_02.gross_pay).to eq(BigDecimal("2253.13"))
      end
    end

    context "semimonthly schedule (source reports overtime only per 29 CFR 778.104)" do
      let(:pay_frequency) { "semimonthly" }
      let(:period_start) { Date.new(2026, 6, 16) }
      let(:period_end) { Date.new(2026, 6, 30) }
      let(:pay_date) { Date.new(2026, 7, 15) }

      it "rejects a saved Payroll-calculated overtime mode on semimonthly periods and takes source-reported overtime by default with numeric fidelity" do
        csv_file = upload_for("semimonthly.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "", "", "80.00", "7.50", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        # A saved weekly_split setting MUST be rejected per 29 CFR 778.104
        company.update!(payroll_intake_settings: {
          "cornerstone_workbook" => { "overtime_mode" => "weekly_split" }
        })
        expect {
          PayrollIntake::PreviewService.new(
            pay_period: pay_period,
            source_type: "cornerstone_workbook",
            files: [ csv_file ],
            actor: staff
          ).call
        }.to raise_error(ArgumentError, /29 CFR 778\.104/)

        # With no saved setting, a semimonthly workbook takes the client's reported overtime.
        company.update!(payroll_intake_settings: {})

        csv_file2 = upload_for("semimonthly-sr.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "", "", "80.00", "7.50", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        session = PayrollIntake::PreviewService.new(
          pay_period: pay_period,
          source_type: "cornerstone_workbook",
          files: [ csv_file2 ],
          actor: staff
        ).call.fetch(:session)

        expect(session.warnings.map { |w| w["code"] }).to include("pay_period_workweek_offset")

        result = PayrollIntake::ApplyService.new(
          session: session,
          row_overrides: [ { id: session.rows.sole.id, disposition: "included" } ],
          actor: staff
        ).call

        expect(result[:errors]).to be_empty
        item = pay_period.payroll_items.find_by!(employee: employee_01)
        expect(item.hours_worked).to eq(BigDecimal("80.00"))
        expect(item.overtime_hours).to eq(BigDecimal("7.50"))
        # 80 * $20 + 7.50 * $30 = $1600 + $225 = $1825.00
        expect(item.gross_pay).to eq(BigDecimal("1825.00"))
      end
    end

    context "monthly schedule (source reports overtime only per 29 CFR 778.104)" do
      let(:pay_frequency) { "monthly" }
      let(:period_start) { Date.new(2026, 6, 1) }
      let(:period_end) { Date.new(2026, 6, 30) }
      let(:pay_date) { Date.new(2026, 7, 5) }

      it "rejects a saved computed overtime mode on monthly periods and takes source-reported overtime by default" do
        csv_file = upload_for("monthly.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "", "", "160.00", "12.25", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        company.update!(payroll_intake_settings: {
          "cornerstone_workbook" => { "overtime_mode" => "weekly_split" }
        })
        expect {
          PayrollIntake::PreviewService.new(
            pay_period: pay_period,
            source_type: "cornerstone_workbook",
            files: [ csv_file ],
            actor: staff
          ).call
        }.to raise_error(ArgumentError, /29 CFR 778\.104/)

        company.update!(payroll_intake_settings: {})

        csv_file2 = upload_for("monthly-sr.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "", "", "160.00", "12.25", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        session = PayrollIntake::PreviewService.new(
          pay_period: pay_period,
          source_type: "cornerstone_workbook",
          files: [ csv_file2 ],
          actor: staff
        ).call.fetch(:session)

        result = PayrollIntake::ApplyService.new(
          session: session,
          row_overrides: [ { id: session.rows.sole.id, disposition: "included" } ],
          actor: staff
        ).call

        expect(result[:errors]).to be_empty
        item = pay_period.payroll_items.find_by!(employee: employee_01)
        expect(item.hours_worked).to eq(BigDecimal("160.00"))
        expect(item.overtime_hours).to eq(BigDecimal("12.25"))
      end

      it "rejects conflicting mixed weekly and regular/OT hours in source_reports mode unless they reconcile" do
        company.update!(payroll_intake_settings: {
          "cornerstone_workbook" => { "overtime_mode" => "source_reports" }
        })

        conflicting_csv = upload_for("monthly-conflict.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "45.00", "35.00", "40.00", "", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        session = PayrollIntake::PreviewService.new(
          pay_period: pay_period,
          source_type: "cornerstone_workbook",
          files: [ conflicting_csv ],
          actor: staff
        ).call.fetch(:session)

        row = session.rows.sole
        expect(row.errors_payload.map { |e| e["code"] }).to include("conflicting_hours_columns")
        expect(row.errors_payload.first["message"]).to include("80.00").and include("40.00")

        apply_result = PayrollIntake::ApplyService.new(
          session: session,
          row_overrides: [ { id: row.id, disposition: "included" } ],
          actor: staff
        ).call
        expect(apply_result[:errors]).not_to be_empty
        expect(pay_period.payroll_items.where(employee: employee_01)).to be_empty

        # Reconciled mixed input (45 + 35 == 75 + 5 == 80) succeeds cleanly
        reconciled_csv = upload_for("monthly-reconciled.csv", build_csv_bytes(rows: [
          [ employee_01.id, "Employee 01", "45.00", "35.00", "75.00", "5.00", "", "", "", "", "", "", "", "", "", "" ]
        ]), csv_mime)

        session2 = PayrollIntake::PreviewService.new(
          pay_period: pay_period,
          source_type: "cornerstone_workbook",
          files: [ reconciled_csv ],
          actor: staff,
          supersedes_package_id: session.package_id,
          supersession_reason: "Reconciled hours"
        ).call.fetch(:session)

        expect(session2.rows.sole.errors_payload).to be_empty
        apply_result2 = PayrollIntake::ApplyService.new(
          session: session2,
          row_overrides: [ { id: session2.rows.sole.id, disposition: "included" } ],
          actor: staff
        ).call
        expect(apply_result2[:errors]).to be_empty
        item = pay_period.payroll_items.find_by!(employee: employee_01)
        expect(item.hours_worked).to eq(BigDecimal("75.00"))
        expect(item.overtime_hours).to eq(BigDecimal("5.00"))
      end
    end
  end

  describe "Contractor field policy (1099 rows)" do
    let!(:hourly_contractor) do
      create(
        :employee,
        company: company,
        first_name: "Contractor",
        last_name: "01",
        employment_type: "contractor",
        contractor_type: "individual",
        contractor_pay_type: "hourly",
        pay_rate: 20.00
      )
    end
    let!(:flat_fee_contractor) do
      create(
        :employee,
        company: company,
        first_name: "Contractor",
        last_name: "02",
        employment_type: "contractor",
        contractor_type: "individual",
        contractor_pay_type: "flat_fee",
        pay_rate: 1500.00
      )
    end

    it "rejects PTO, holiday, and tips (including tips already paid) on contractor rows instead of silently dropping or offsetting them" do
      csv_file = upload_for("contractor-unsupported.csv", build_csv_bytes(rows: [
        [ hourly_contractor.id, "Contractor 01", "40.00", "0", "", "", "4.00", "8.00", "60.00", "YES", "", "", "", "", "", "" ],
        [ flat_fee_contractor.id, "Contractor 02", "40.00", "0", "", "", "", "", "", "", "", "", "", "", "", "" ]
      ]), csv_mime)

      session = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ csv_file ],
        actor: staff
      ).call.fetch(:session)

      hourly_row = session.rows.find_by!(employee_id: hourly_contractor.id)
      expect(hourly_row.errors_payload.map { |e| e["code"] }).to contain_exactly(
        "contractor_unsupported_pto_hours",
        "contractor_unsupported_holiday_hours",
        "contractor_unsupported_tips"
      )

      flat_row = session.rows.find_by!(employee_id: flat_fee_contractor.id)
      expect(flat_row.errors_payload.map { |e| e["code"] }).to contain_exactly("contractor_unsupported_hours")

      result = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [
          { id: hourly_row.id, disposition: "included" },
          { id: flat_row.id, disposition: "excluded", disposition_reason: "Flat-fee handled separately" }
        ],
        actor: staff
      ).call
      expect(result[:errors]).not_to be_empty
      expect(pay_period.payroll_items.where(employee: hourly_contractor)).to be_empty
    end

    it "applies supported contractor fields (hourly hours + bonus) accurately with zero tax or tip offset" do
      csv_file = upload_for("contractor-clean.csv", build_csv_bytes(rows: [
        [ hourly_contractor.id, "Contractor 01", "40.00", "0", "", "", "", "", "", "", "50.00", "", "", "", "", "" ]
      ]), csv_mime)

      session = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ csv_file ],
        actor: staff
      ).call.fetch(:session)

      expect(session.rows.sole.errors_payload).to be_empty
      result = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [ { id: session.rows.sole.id, disposition: "included" } ],
        actor: staff
      ).call
      expect(result[:errors]).to be_empty

      item = pay_period.payroll_items.find_by!(employee: hourly_contractor)
      # 40 hrs * $20 + $50 bonus = $850 gross, $0 deductions, $850 net
      expect(item.gross_pay).to eq(BigDecimal("850.00"))
      expect(item.total_deductions).to eq(BigDecimal("0.00"))
      expect(item.net_pay).to eq(BigDecimal("850.00"))
    end
  end

  describe "XLSX formula results, Float-free BigDecimal reading, and precision bounds" do
    def inject_xlsx_formulas(base_bytes, replacement, type: nil, sheet_path: "xl/worksheets/sheet2.xml", cell_ref: "C2")
      source_tmp = Tempfile.new([ "formula-src", ".xlsx" ])
      source_tmp.binmode
      source_tmp.write(base_bytes)
      source_tmp.close
      (@tempfiles ||= []) << source_tmp

      out_tmp = Tempfile.new([ "formula-out", ".xlsx" ])
      out_tmp.binmode
      Zip::OutputStream.open(out_tmp.path) do |out|
        Zip::File.open(source_tmp.path) do |zip|
          zip.each do |entry|
            content = entry.get_input_stream.read
            if entry.name == sheet_path
              doc = Nokogiri::XML(content)
              cell = doc.at_xpath("//*[local-name()='c'][@r=$ref]", nil, { "ref" => cell_ref })
              type ? cell["t"] = type : cell.remove_attribute("t")
              cell.inner_html = replacement
              content = doc.to_xml
            end
            out.put_next_entry(entry.name)
            out.write(content)
          end
        end
      end
      (@tempfiles ||= []) << out_tmp
      File.binread(out_tmp.path)
    end

    [ nil, "n" ].each do |type|
      it "checks the client for a decimal Company ID with #{type ? 'an explicit numeric type' : 'no cell type'}" do
        base_xlsx = build_xlsx_bytes(rows: [ [ employee_01.id, "Employee 01", 40, 35 ] ])
        parser = PayrollIntake::UniversalWorkbook::Parser
        foreign_id = company.id == 99 ? 100 : 99
        [ foreign_id, company.id ].each do |id|
          bytes = inject_xlsx_formulas(base_xlsx, "<f>#{id}.0</f><v>#{id}.0</v>", type: type,
            sheet_path: "xl/worksheets/sheet1.xml", cell_ref: "B3")
          upload = upload_for("company-id.xlsx", bytes, xlsx_mime)
          if id == company.id
            expect(parser.parse_file(upload, company: company, pay_period: pay_period).dig(:metadata, :company_id)).to eq(id)
          else
            expect { parser.parse_file(upload, company: company, pay_period: pay_period) }
              .to raise_error(parser::InvalidWorkbook, /belongs to another client/)
          end
        end
      end
    end

    it "rejects a nonblank Company ID that is not a positive integer" do
      base_xlsx = build_xlsx_bytes(rows: [ [ employee_01.id, "Employee 01", 40, 35 ] ])
      bytes = inject_xlsx_formulas(base_xlsx, "<f>99.5</f><v>99.5</v>", type: "n",
        sheet_path: "xl/worksheets/sheet1.xml", cell_ref: "B3")
      parser = PayrollIntake::UniversalWorkbook::Parser
      upload = upload_for("company-id.xlsx", bytes, xlsx_mime)

      expect { parser.parse_file(upload, company: company, pay_period: pay_period) }
        .to raise_error(parser::InvalidWorkbook, /Company ID must be a positive whole number/)
    end

    it "uses cached XLSX results and reports missing or error-valued caches" do
      base_xlsx = build_xlsx_bytes(rows: [
        [ employee_01.id, "Employee 01", 40, 35, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil ]
      ])

      cases = [
        [ nil, "<v>45.25</v>", BigDecimal("45.25") ],
        [ nil, "<v>0</v>", BigDecimal("0") ],
        [ nil, "", nil ],
        [ nil, "<v/>", nil ],
        [ "e", "<v>#DIV/0!</v>", nil ]
      ]
      cases.each do |type, cache, hours|
        formula_xlsx = inject_xlsx_formulas(base_xlsx, "<f>SUM(40,5.25)</f>#{cache}", type: type)
        parsed = PayrollIntake::UniversalWorkbook::Parser.parse_file(
          upload_for("formula.xlsx", formula_xlsx, xlsx_mime),
          company: company,
          pay_period: pay_period
        )
        row = parsed.fetch(:rows).sole
        if hours
          expect(row).to include(week1_hours: hours, parse_errors: [])
        else
          expect(row[:week1_hours]).to be_nil
          expect(row[:parse_errors].sole).to include(code: "formula_value_unavailable", message: include("Recalculate and save in Excel"))
        end
      end
    end

    it "still rejects CSV formulas with formula_not_allowed" do
      csv_formula = build_csv_bytes(rows: [
        [ employee_01.id, "Employee 01", "=40+5", "35", "", "", "", "", "", "", "", "", "", "", "", "" ]
      ])
      parsed_csv = PayrollIntake::UniversalWorkbook::Parser.parse_file(
        upload_for("formula.csv", csv_formula, csv_mime),
        company: company,
        pay_period: pay_period
      )
      expect(parsed_csv.fetch(:rows).sole.fetch(:parse_errors).map { |e| e[:code] }).to include("formula_not_allowed")
    end

    it "reads XLSX numeric cells directly from raw XML into BigDecimal without Float rounding and enforces precision bounds" do
      xlsx_bytes = build_xlsx_bytes(rows: [
        [ employee_01.id, "Employee 01", 40.15, 39.85, nil, nil, nil, nil, 99_999_999.99, "NO", nil, nil, nil, nil, nil, nil ],
        [ employee_02.id, "Employee 02", 1_000_000.00, 0, nil, nil, nil, nil, 100_000_000.00, "NO", nil, nil, nil, nil, nil, nil ]
      ])

      parsed = PayrollIntake::UniversalWorkbook::Parser.parse_file(
        upload_for("precision.xlsx", xlsx_bytes, xlsx_mime),
        company: company,
        pay_period: pay_period
      )
      row1, row2 = parsed.fetch(:rows)

      expect(row1[:parse_errors]).to be_empty
      expect(row1[:week1_hours]).to be_a(BigDecimal).and eq(BigDecimal("40.15"))
      expect(row1[:week2_hours]).to be_a(BigDecimal).and eq(BigDecimal("39.85"))
      expect(row1[:tips]).to be_a(BigDecimal).and eq(BigDecimal("99999999.99"))

      error_codes = row2[:parse_errors].map { |e| e[:code] }
      expect(error_codes).to eq(%w[value_out_of_range value_out_of_range])

      # Inject an exact XML literal where Float coercion rounds up to 1.005 (-> 1.01)
      # while raw-XML BigDecimal parsing preserves 1.004999999999999999 (-> 1.00).
      boundary_xlsx = build_xlsx_bytes(rows: [
        [ employee_01.id, "Employee 01", 40, 40, nil, nil, nil, nil, 0, "NO", 1.23, nil, nil, nil, nil, nil ]
      ])
      patched_io = Zip::OutputStream.write_buffer do |out|
        Zip::InputStream.open(StringIO.new(boundary_xlsx)) do |input|
          while (entry = input.get_next_entry)
            content = input.read
            if entry.name == "xl/worksheets/sheet2.xml"
              content = content.sub("<v>1.23</v>", "<v>1.004999999999999999</v>")
            end
            out.put_next_entry(entry.name)
            out.write(content)
          end
        end
      end
      parsed_boundary = PayrollIntake::UniversalWorkbook::Parser.parse_file(
        upload_for("boundary.xlsx", patched_io.string, xlsx_mime),
        company: company,
        pay_period: pay_period
      )
      bonus = parsed_boundary.fetch(:rows).sole.fetch(:bonus)
      expect(bonus).to be_a(BigDecimal).and eq(BigDecimal("1.00"))
    end

    it "rejects XLSX sheets exceeding the maximum supported row extent or uncompressed XML size" do
      base_xlsx = build_xlsx_bytes(rows: [
        [ employee_01.id, "Employee 01", 40, 40, nil, nil, nil, nil, 0, "NO", nil, nil, nil, nil, nil, nil ]
      ])
      huge_row_io = Zip::OutputStream.write_buffer do |out|
        Zip::InputStream.open(StringIO.new(base_xlsx)) do |input|
          while (entry = input.get_next_entry)
            content = input.read
            if entry.name == "xl/worksheets/sheet2.xml"
              content = content.sub("</sheetData>", '<row r="10001"><c r="C10001"><f>40+5</f><v>45</v></c></row></sheetData>')
            end
            out.put_next_entry(entry.name)
            out.write(content)
          end
        end
      end

      expect do
        PayrollIntake::UniversalWorkbook::Parser.parse_file(
          upload_for("huge-row.xlsx", huge_row_io.string, xlsx_mime),
          company: company,
          pay_period: pay_period
        )
      end.to raise_error(ArgumentError, /exceeds the maximum supported 10000 rows/)

      huge_start_here_io = Zip::OutputStream.write_buffer do |out|
        Zip::InputStream.open(StringIO.new(base_xlsx)) do |input|
          while (entry = input.get_next_entry)
            content = input.read
            if entry.name == "xl/worksheets/sheet1.xml"
              content = content.sub("</sheetData>", '<row r="1048576"><c r="A1048576"><v>1</v></c></row></sheetData>')
            end
            out.put_next_entry(entry.name)
            out.write(content)
          end
        end
      end

      expect do
        PayrollIntake::UniversalWorkbook::Parser.parse_file(
          upload_for("huge-start-here.xlsx", huge_start_here_io.string, xlsx_mime),
          company: company,
          pay_period: pay_period
        )
      end.to raise_error(ArgumentError, /exceeds the maximum supported 10000 rows/)

      stub_const("PayrollIntake::UniversalWorkbook::Parser::MAX_UNCOMPRESSED_SHEET_XML_BYTES", 100)
      expect do
        PayrollIntake::UniversalWorkbook::Parser.parse_file(
          upload_for("oversized-xml.xlsx", base_xlsx, xlsx_mime),
          company: company,
          pay_period: pay_period
        )
      end.to raise_error(ArgumentError, /exceeds the maximum supported uncompressed size/)
    end
  end

  describe "Migration 20261127220000 rollback safety" do
    it "refuses rollback with IrreversibleMigration before mutating schema when cornerstone_workbook documents exist" do
      require Rails.root.join("db/migrate/20261127220000_widen_payroll_intake_document_roles_for_universal_workbook.rb")

      csv_file = upload_for("migration-guard.csv", build_csv_bytes(rows: [
        [ employee_01.id, "Employee 01", "40.00", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      ]), csv_mime)

      PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ csv_file ],
        actor: staff
      ).call

      migration = WidenPayrollIntakeDocumentRolesForUniversalWorkbook.new
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /cornerstone_workbook/)
      expect(
        ActiveRecord::Base.connection.index_exists?(
          :payroll_submission_documents,
          :payroll_submission_id,
          name: WidenPayrollIntakeDocumentRolesForUniversalWorkbook::WORKBOOK_INDEX_NAME
        )
      ).to be(true)
    end
  end

  describe "CodeRabbit review regression coverage" do
    it "rejects a blank Week 2 cell on biweekly schedules while accepting explicit 0" do
      blank_week2_csv = upload_for("biweekly-blank-w2.csv", build_csv_bytes(rows: [
        [ employee_01.id, "Employee 01", "45.00", "", "", "", "", "", "", "", "", "", "", "", "", "" ]
      ]), csv_mime)

      session = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ blank_week2_csv ],
        actor: staff
      ).call.fetch(:session)

      expect(session.rows.sole.errors_payload.map { |e| e["code"] }).to include("incomplete_weekly_hours")

      explicit_zero_csv = upload_for("biweekly-zero-w2.csv", build_csv_bytes(rows: [
        [ employee_01.id, "Employee 01", "45.00", "0", "", "", "", "", "", "", "", "", "", "", "", "" ]
      ]), csv_mime)

      session2 = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ explicit_zero_csv ],
        actor: staff,
        supersedes_package_id: session.package_id,
        supersession_reason: "Entered explicit 0 for Week 2"
      ).call.fetch(:session)

      row2 = session2.rows.sole
      expect(row2.errors_payload).to be_empty
      expect(row2.regular_hours).to eq(BigDecimal("40.00"))
      expect(row2.overtime_hours).to eq(BigDecimal("5.00"))
    end

    it "clears stale import bonus provenance on blank universal workbook replacement while preserving manual bonuses" do
      first_csv = upload_for("bonus-v1.csv", build_csv_bytes(rows: [
        [ employee_01.id, "Employee 01", "40.00", "40.00", "", "", "", "", "", "", "100.00", "", "", "", "", "" ],
        [ employee_02.id, "Employee 02", "40.00", "40.00", "", "", "", "", "", "", "75.00", "", "", "", "", "" ]
      ]), csv_mime)

      session1 = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ first_csv ],
        actor: staff
      ).call.fetch(:session)

      result1 = PayrollIntake::ApplyService.new(
        session: session1,
        row_overrides: session1.rows.map { |r| { id: r.id, disposition: "included" } },
        actor: staff
      ).call
      expect(result1[:errors]).to be_empty

      item1 = pay_period.payroll_items.find_by!(employee: employee_01)
      item2 = pay_period.payroll_items.find_by!(employee: employee_02)
      expect(item1).to have_attributes(bonus: BigDecimal("100.00"), bonus_source: "import", imported_bonus: BigDecimal("100.00"))

      # Operator manually overrides Employee 02's bonus
      PayrollBonusInput.manual!(item2, "250.00")
      item2.save!

      blank_bonus_csv = upload_for("bonus-v2-blank.csv", build_csv_bytes(rows: [
        [ employee_01.id, "Employee 01", "40.00", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ],
        [ employee_02.id, "Employee 02", "40.00", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      ]), csv_mime)

      session2 = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ blank_bonus_csv ],
        actor: staff,
        supersedes_package_id: session1.package_id,
        supersession_reason: "Removed Employee 01 bonus"
      ).call.fetch(:session)

      result2 = PayrollIntake::ApplyService.new(
        session: session2,
        row_overrides: session2.rows.map { |r| { id: r.id, disposition: "included" } },
        actor: staff
      ).call
      expect(result2[:errors]).to be_empty

      expect(item1.reload).to have_attributes(bonus: BigDecimal("0.00"), bonus_source: nil, imported_bonus: nil)
      expect(item2.reload).to have_attributes(bonus: BigDecimal("250.00"), bonus_source: "manual")
    end

    it "uses identical pay-frequency resolution in Template and CornerstoneWorkbook when a persisted period has no linked schedule" do
      CompanyPaySchedule.create!(
        company: company,
        frequency: "weekly",
        period_rule: "weekly",
        period_start_weekday: 0,
        pay_date_rule: "days_after_period_end",
        pay_date_offset_days: 5,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 6, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: staff,
        confirmed_at: Time.current,
        notes: "Later weekly schedule added after period was saved"
      )
      unlinked_period = pay_period
      unlinked_period.update_column(:company_pay_schedule_id, nil) # rubocop:disable Rails/SkipsModelValidations

      template = PayrollIntake::UniversalWorkbook::Template.new(pay_period: unlinked_period)
      adapter = PayrollIntake::Adapters::CornerstoneWorkbook.new(pay_period: unlinked_period, company: company)

      expect(template.send(:pay_frequency)).to eq("biweekly")
      expect(adapter.send(:pay_frequency)).to eq("biweekly")
      expect(PayrollIntake::WorkweekEvidence.pay_frequency_for(pay_period: unlinked_period)).to eq("biweekly")
    end

    it "rejects positive Week 2 hours in SpikeEmail preview when the pay-period schedule is weekly over a biweekly company" do
      weekly_schedule = CompanyPaySchedule.create!(
        company: company,
        frequency: "weekly",
        period_rule: "weekly",
        period_start_weekday: 0,
        pay_date_rule: "days_after_period_end",
        pay_date_offset_days: 5,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 6, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: staff,
        confirmed_at: Time.current,
        notes: "Weekly pay schedule overriding biweekly company default"
      )
      weekly_period = create(
        :pay_period,
        company: company,
        company_workweek: workweek,
        company_pay_schedule: weekly_schedule,
        start_date: Date.new(2026, 7, 5),
        end_date: Date.new(2026, 7, 11),
        pay_date: Date.new(2026, 7, 16),
        status: "draft"
      )

      adapter = PayrollIntake::Adapters::SpikeEmail.new(pay_period: weekly_period, company: company)
      period_dates = { start_date: "2026-07-05", end_date: "2026-07-11" }
      positive_w2 = adapter.normalize(
        extracted_rows: [
          { employee_name: "Employee 01", week1_hours: 40, week2_hours: 8 }
        ],
        detected_period: period_dates
      )
      expect(positive_w2[:rows].sole[:validation_errors].map { |e| e[:code] }).to include("week2_not_allowed_on_weekly")

      zero_and_blank_w2 = adapter.normalize(
        extracted_rows: [
          { employee_name: "Employee 01", week1_hours: 40, week2_hours: 0 },
          { employee_name: "Employee 02", week1_hours: 42 }
        ],
        detected_period: period_dates
      )
      expect(zero_and_blank_w2[:rows].first[:validation_errors]).to be_empty
      expect(zero_and_blank_w2[:rows].second[:validation_errors]).to be_empty
    end

    it "blocks applying when duplicate employee rows are both included, and succeeds once the duplicate row is excluded" do
      dup_csv = upload_for("duplicate-employee.csv", build_csv_bytes(rows: [
        [ employee_01.id, "Employee 01", "40.00", "40.00", "", "", "", "", "10.00", "NO", "", "", "", "", "", "" ],
        [ employee_01.id, "Employee 01", "10.00", "0.00", "", "", "", "", "0.00", "NO", "", "", "", "", "", "" ]
      ]), csv_mime)

      session = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "cornerstone_workbook",
        files: [ dup_csv ],
        actor: staff
      ).call.fetch(:session)

      row1, row2 = session.rows.order(:position).to_a
      expect(row1.errors_payload.map { |e| e["code"] }).to include("duplicate_employee_id")
      expect(row2.errors_payload.map { |e| e["code"] }).to include("duplicate_employee_id")

      blocked = PayrollIntake::ApplyService.new(
        session: session,
        actor: staff,
        row_overrides: [
          { id: row1.id, disposition: "included", employee_id: employee_01.id },
          { id: row2.id, disposition: "included", employee_id: employee_01.id }
        ]
      ).call
      expect(blocked[:errors]).not_to be_empty
      expect(session.reload.status).to eq("previewed")

      applied = PayrollIntake::ApplyService.new(
        session: session,
        actor: staff,
        row_overrides: [
          { id: row1.id, disposition: "included", employee_id: employee_01.id },
          { id: row2.id, disposition: "excluded", disposition_reason: "Duplicate submission row" }
        ]
      ).call
      expect(applied[:errors]).to be_empty
      expect(applied[:applied].length).to eq(1)
      expect(applied[:skipped].length).to eq(1)
      expect(pay_period.payroll_items.find_by!(employee: employee_01).hours_worked).to eq(BigDecimal("80.00"))
      expect(session.reload.status).to eq("applied")
    end
  end
  describe "Client-friendly template and hours entry" do
    it "puts plain week-dated steps first and hides the hour columns a biweekly weekly-split client doesn't use" do
      bytes = PayrollIntake::UniversalWorkbook::Template.new(pay_period: pay_period).generate_xlsx
      tempfile = Tempfile.new([ "template", ".xlsx" ])
      tempfile.binmode
      tempfile.write(bytes)
      tempfile.close
      (@tempfiles ||= []) << tempfile

      zip_xml = ->(name) { Zip::File.open(tempfile.path) { |zip| zip.read(name) } }
      roo = Roo::Spreadsheet.open(tempfile.path, extension: :xlsx)
      start_text = roo.sheet("START HERE").to_a.flatten.compact.join("\n")
      expect(start_text).to include("Week 1 Hours (Jun 14 – Jun 20, 2026) and Week 2 Hours (Jun 21 – Jun 27, 2026)")
      expect(start_text).to include("New hire?")
      expect(start_text).to include("Someone left? Leave their whole row blank, Notes too, and tell Cornerstone in \"Notes for Cornerstone\" on that page.")
      expect(start_text).to include("Cornerstone use only")
      # A typed 7:30 in a General cell gets a time format, which the check
      # refuses, in the hour cells and (round 9 review) the amount cells.
      formats = Nokogiri::XML(zip_xml.call("xl/styles.xml")).remove_namespaces!.xpath("//cellXfs/xf").map { |xf| xf["numFmtId"].to_i }
      input_cells = Nokogiri::XML(zip_xml.call("xl/worksheets/sheet2.xml")).remove_namespaces!.xpath("//row[@r='2']/c")
        .to_h { |cell| [ PayrollIntake::UniversalWorkbook::Template::COLUMNS[Roo::Utils.extract_coordinate(cell["r"]).column - 1], formats.fetch(cell["s"].to_i) ] }
      numeric = [ "Week 1 Hours", "Week 2 Hours", "Regular Hours", "Overtime Hours", "PTO Hours", "Holiday Hours", "Tips", "Bonus", "One-Time Item Amount", "Loan Deduction" ]
      expect(input_cells.slice(*numeric)).to eq(numeric.index_with(0))

      payroll_xml = zip_xml.call("xl/worksheets/sheet2.xml")
      hidden = Nokogiri::XML(payroll_xml).remove_namespaces!.xpath("//col[@hidden='1']").map { |col| col["min"].to_i }
      regular_index = PayrollIntake::UniversalWorkbook::Template::COLUMNS.index("Regular Hours") + 1
      overtime_index = PayrollIntake::UniversalWorkbook::Template::COLUMNS.index("Overtime Hours") + 1
      expect(hidden).to contain_exactly(regular_index, overtime_index)

      parsed = PayrollIntake::UniversalWorkbook::Parser.new(tempfile.path, company: company, pay_period: pay_period).parse
      expect(parsed[:metadata]).to include(company_id: company.id, period_start: period_start, period_end: period_end)
    ensure
      roo&.close
    end

    it "rejects 7:30 typed into Excel (saved as a clock time) instead of reading it as 27,000 hours" do
      package = Axlsx::Package.new
      time_style = nil
      package.workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::PAYROLL_SHEET) do |sheet|
        time_style = package.workbook.styles.add_style(format_code: "h:mm")
        sheet.add_row(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
        sheet.add_row([ employee_01.id, "Employee 01", 0.3125, 10, nil, nil, 0.3125 ], style: [ nil, nil, time_style, nil, nil, nil, time_style ])
      end
      upload = upload_for("hours.xlsx", package.to_stream.read, xlsx_mime)

      row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload, company: company, pay_period: pay_period)[:rows].sole
      expect(row[:week1_hours]).to be_nil
      expect(row[:pto_hours]).to be_nil
      messages = row[:parse_errors].map { |error| error[:message] }
      expect(messages).to include(a_string_including("Week 1 Hours (7:30) was saved by Excel as a clock time", "type 7.5 for 7:30"))
      expect(messages).to include(a_string_including("PTO Hours (7:30) was saved by Excel as a clock time"))
    end

    # Axlsx tags every formula cache t="str"; Excel tags only text results,
    # and the parser reads a text result as text whatever the cell's format.
    def excel_formula_caches(bytes)
      with_crafted_part(bytes, "xl/worksheets/sheet1.xml") { |xml| xml.gsub(%r{ t="str"(><f>[^<]*</f><v>-?[\d.]+</v>)}, '\1') }
    end

    it "rejects formula results formatted as clock times or dates (=OUT-IN shown as 7:30) without raw Ruby values" do
      package = Axlsx::Package.new
      styles = package.workbook.styles
      time_style = styles.add_style(format_code: "h:mm")
      elapsed_style = styles.add_style(format_code: "[h]:mm")
      date_style = styles.add_style(format_code: "m/d/yyyy")
      package.workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::PAYROLL_SHEET) do |sheet|
        sheet.add_row(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
        row = sheet.add_row([ employee_01.id, "Employee 01", "=Q2-R2", 10, nil, nil, "=Q2+R2", "=Q2" ],
          style: [ nil, nil, time_style, nil, nil, nil, elapsed_style, date_style ], escape_formulas: false)
        row.cells[2].formula_value = 0.3125
        row.cells[6].formula_value = 1.5
        row.cells[7].formula_value = 46341
      end
      upload = upload_for("formulas.xlsx", excel_formula_caches(package.to_stream.read), xlsx_mime)

      row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload, company: company, pay_period: pay_period)[:rows].sole
      expect(row.values_at(:week1_hours, :pto_hours, :holiday_hours)).to all(be_nil)
      messages = row[:parse_errors].map { |error| error[:message] }
      expect(messages).to include(
        a_string_including("Week 1 Hours (7:30) was saved by Excel as a clock time", "type 7.5 for 7:30"),
        a_string_including("PTO Hours (36:00)", "type 36 for 36:00"),
        a_string_including("Holiday Hours (11/15/2026)")
      )
      expect(messages.join).not_to match(/#<|Roo|BigDecimal/)
    end

    it "names the time and date the client sees: time of day for h:mm past a day, and 1904 dates" do
      package = Axlsx::Package.new
      package.workbook.date1904 = true
      styles = package.workbook.styles
      time_style = styles.add_style(format_code: "h:mm")
      elapsed_style = styles.add_style(format_code: "[h]:mm")
      date_style = styles.add_style(format_code: "m/d/yyyy")
      package.workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::PAYROLL_SHEET) do |sheet|
        sheet.add_row(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
        row = sheet.add_row([ employee_01.id, "Employee 01", "=Q2-R2", "=Q2-R2", nil, nil, "=Q2", 1.3125 ],
          style: [ nil, nil, time_style, elapsed_style, nil, nil, date_style, time_style ], escape_formulas: false)
        row.cells[2].formula_value = 1.3125
        row.cells[3].formula_value = 1.3125
        row.cells[6].formula_value = 39267
      end
      upload = upload_for("display.xlsx", excel_formula_caches(package.to_stream.read), xlsx_mime)

      messages = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload, company: company, pay_period: pay_period)[:rows].sole[:parse_errors].map { |error| error[:message] }
      # Excel shows 1.3125 as 7:30 in h:mm and as 31:30 only in [h]:mm.
      expect(messages).to include(
        a_string_including("Week 1 Hours (7:30)", "type 7.5 for 7:30"),
        a_string_including("Week 2 Hours (31:30)", "type 31.5 for 31:30"),
        a_string_including("PTO Hours (7/5/2011)"),
        a_string_including("Holiday Hours (7:30)", "type 7.5 for 7:30")
      )
    end

    # Round 9 review of #720.
    it "reads text in a clock-formatted cell as text, shows AM/PM times as times, and never shows 24:00" do
      package = Axlsx::Package.new
      styles = package.workbook.styles
      clock = styles.add_style(format_code: "h:mm")
      twelve_hour = styles.add_style(format_code: "h:mm AM/PM")
      package.workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::PAYROLL_SHEET) do |sheet|
        sheet.add_row(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
        # Week 1: a formula with a text result; Week 2: text typed into the cell.
        text = sheet.add_row([ employee_01.id, "Employee 01", "=Q2", "8" ], style: [ nil, nil, clock, clock ],
          types: [ nil, nil, nil, :string ], escape_formulas: false)
        text.cells[2].formula_value = "8"
        times = sheet.add_row([ employee_02.id, "Employee 02", "=Q3", 0.8125, nil, nil, "=Q3", 0.99999537 ],
          style: [ nil, nil, twelve_hour, twelve_hour, nil, nil, clock, clock ], escape_formulas: false)
        times.cells[2].formula_value = 0.8125
        times.cells[6].formula_value = 0.99999537
      end
      bytes = with_crafted_part(package.to_stream.read, "xl/worksheets/sheet1.xml") { |xml| xml.gsub(%r{ t="str"(><f>Q3</f>)}, '\1') }
      text_row, time_row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("clock.xlsx", bytes, xlsx_mime), company: company, pay_period: pay_period)[:rows]

      expect(text_row.values_at(:week1_hours, :week2_hours)).to eq([ BigDecimal("8"), BigDecimal("8") ])
      expect(text_row[:parse_errors]).to be_empty
      messages = time_row[:parse_errors].map { |error| error[:message] }
      expect(messages).to include(
        a_string_including("Week 1 Hours (7:30 PM) was saved by Excel as a clock time"),
        a_string_including("Week 2 Hours (7:30 PM) was saved by Excel as a clock time"),
        a_string_including("PTO Hours (0:00)"),
        a_string_including("Holiday Hours (0:00)")
      )
      expect(messages.join).not_to include("24:00", "1900", "1899")
    end

    it "accepts 7:30:00 typed as text as hours and minutes advice" do
      bytes = build_csv_bytes(rows: [ [ employee_01.id, "Employee 01", "7:30:00", "8", "", "", "", "", "", "", "", "", "", "", "", "" ] ])
      row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("hours.csv", bytes, csv_mime), company: company, pay_period: pay_period)[:rows].sole
      expect(row[:parse_errors].sole[:message]).to include("type 7.5 instead")
    end

    it "stops reading a CSV past the row limit" do
      stub_const("PayrollIntake::UniversalWorkbook::Parser::MAX_SHEET_ROWS", 3)
      rows = Array.new(5) { [ employee_01.id, "Employee 01", "1", "1", "", "", "", "", "", "", "", "", "", "", "", "" ] }
      expect do
        PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("big.csv", build_csv_bytes(rows: rows), csv_mime), company: company, pay_period: pay_period)
      end.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /exceeds the maximum supported 3 rows/)
    end

    it "accepts a workbook whose pay date Cornerstone moved later, with a warning, and tolerates a period with no pay date" do
      moved = Struct.new(:start_date, :end_date, :pay_date).new(period_start, period_end, pay_date + 1)
      bytes = build_xlsx_bytes(rows: [ [ employee_01.id, "Employee 01", 40, 40 ] ])
      parsed = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("moved.xlsx", bytes, xlsx_mime), company: company, pay_period: moved)
      expect(parsed[:rows].sole[:week1_hours]).to eq(BigDecimal("40"))
      expect(parsed[:warnings].sole).to include(code: "pay_date_changed", severity: "warning")
      # Round 9 review of #720: each parse starts with its own warnings.
      Tempfile.create([ "moved", ".xlsx" ]) do |file|
        file.binmode
        file.write(bytes)
        file.flush
        parser = PayrollIntake::UniversalWorkbook::Parser.new(file.path, company: company, pay_period: moved)
        expect(2.times.map { parser.parse[:warnings].size }).to eq([ 1, 1 ])
      end

      undated = Struct.new(:start_date, :end_date, :pay_date).new(period_start, period_end, nil)
      expect(PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("undated.xlsx", bytes, xlsx_mime), company: company, pay_period: undated)[:rows].size).to eq(1)
    end

    it "tells the client how to write hours and minutes typed as text" do
      bytes = build_csv_bytes(rows: [ [ employee_01.id, "Employee 01", "8:15", "8 hrs", "", "", "", "", "", "", "", "", "", "", "", "" ] ])
      row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("hours.csv", bytes, csv_mime), company: company, pay_period: pay_period)[:rows].sole
      messages = row[:parse_errors].map { |error| error[:message] }
      expect(messages).to include("Row 2: Week 1 Hours \"8:15\" looks like hours and minutes. Enter hours as a decimal: type 8.25 instead.")
      expect(messages).to include("Row 2: Week 2 Hours must be a number of hours like 8 or 7.5 (got \"8 hrs\").")
    end

    it "counts seconds when it suggests the decimal for a clock time" do
      package = Axlsx::Package.new
      package.workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::PAYROLL_SHEET) do |sheet|
        seconds_style = package.workbook.styles.add_style(format_code: "h:mm:ss")
        sheet.add_row(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
        # 7:30:30 is 27,030 of the day's 86,400 seconds.
        sheet.add_row([ employee_01.id, "Employee 01", BigDecimal(27_030) / 86_400, 10 ], style: [ nil, nil, seconds_style, nil ])
      end
      xlsx_row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("seconds.xlsx", package.to_stream.read, xlsx_mime), company: company, pay_period: pay_period)[:rows].sole
      expect(xlsx_row[:parse_errors].sole[:message]).to include("Week 1 Hours (7:30:30)", "type 7.51 for 7:30:30")

      bytes = build_csv_bytes(rows: [ [ employee_01.id, "Employee 01", "7:30:30", "8", *Array.new(12, "") ] ])
      csv_row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("seconds.csv", bytes, csv_mime), company: company, pay_period: pay_period)[:rows].sole
      expect(csv_row[:parse_errors].sole[:message]).to include("type 7.51 instead")
    end

    it "explains Tips Already Paid as the whole amount on the row for both tip defaults" do
      read_start = lambda do
        bytes = PayrollIntake::UniversalWorkbook::Template.new(pay_period: pay_period).generate_xlsx
        Tempfile.create([ "tips", ".xlsx" ]) do |file|
          file.binmode
          file.write(bytes)
          file.flush
          roo = Roo::Spreadsheet.open(file.path, extension: :xlsx)
          text = roo.sheet("START HERE").to_a.flatten.compact.join("\n")
          prompt = Zip::File.open(file.path) { |zip| zip.read("xl/worksheets/sheet2.xml") }[/prompt="([^"]+)"/, 1]
          [ text, CGI.unescapeHTML(prompt.to_s) ]
        ensure
          roo&.close
        end
      end

      text, prompt = read_start.call
      expect(text).to include(
        "Tips Already Paid is about the whole amount on that row.",
        "YES = the whole amount was already paid to the employee in cash or daily (Cornerstone reports it but doesn't add it to the check).",
        "NO or blank = pay the whole amount in this check.",
        "don't put both on one row: add a note and message Cornerstone."
      )
      expect(text).not_to include("some tips were already paid")
      expect(prompt).to include("For the whole Tips amount on this row.", "Blank: pay in this check.")
      expect(prompt.length).to be <= 255

      company.update!(payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "already_paid_out" } })
      text, prompt = read_start.call
      expect(text).to include("YES or blank = the whole amount was already paid", "NO = pay the whole amount in this check.")
      expect(prompt).to include("Blank: already paid.")
    end

    describe "archive limits before the workbook is opened" do
      let(:base_xlsx) { build_xlsx_bytes(rows: [ [ employee_01.id, "Employee 01", 40, 40 ] ]) }

      def rewrite_xlsx(bytes, extra: {})
        Zip::OutputStream.write_buffer do |out|
          Zip::InputStream.open(StringIO.new(bytes)) do |input|
            while (entry = input.get_next_entry)
              content = input.read
              content = yield(entry.name, content) if block_given?
              out.put_next_entry(entry.name)
              out.write(content)
            end
          end
          extra.each do |name, content|
            out.put_next_entry(name)
            out.write(content)
          end
        end.string
      end

      def parse(bytes, name: "hours.xlsx", **options)
        PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for(name, bytes, xlsx_mime), company: company, pay_period: pay_period, **options)
      end

      it "refuses a zip bomb made of many entries or of entries that expand far beyond their size" do
        many = rewrite_xlsx(base_xlsx, extra: (1..200).to_h { |index| [ "xl/media/image#{index}.png", "x" ] })
        expect { parse(many) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /parts, which exceeds the maximum supported 200/)

        zeros = "\0" * (13 * 1024 * 1024)
        dense = rewrite_xlsx(base_xlsx, extra: { "xl/media/a.bin" => zeros, "xl/media/b.bin" => zeros })
        expect(dense.bytesize).to be < 200_000
        expect { parse(dense) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /exceeds the maximum supported uncompressed size/)
      end

      it "refuses macro parts inside a file named .xlsx" do
        vba = rewrite_xlsx(base_xlsx, extra: { "xl/vbaProject.bin" => "macro" })
        expect { parse(vba) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /contains macros/)

        declared = rewrite_xlsx(base_xlsx, extra: { "xl/printerSettings/printerSettings1.bin" => "x" }) do |name, content|
          name == "[Content_Types].xml" ? content.sub("</Types>", '<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/></Types>') : content
        end
        expect { parse(declared) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /contains macros/)

        # SheetJS declares a macro type for "bin" in every export but writes no .bin part.
        sheetjs = with_sheetjs_content_types(base_xlsx)
        expect(xml_parts(sheetjs).fetch("[Content_Types].xml")).to include("binary.macroEnabled.main")
        expect(parse(sheetjs)[:rows].map { |row| row[:employee_id] }).to eq([ employee_01.id ])
      end

      it "refuses 12,000 rows before reading the sheet" do
        rows = (2..12_001).map { |number| %(<row r="#{number}"><c r="A#{number}"><v>#{employee_01.id}</v></c><c r="C#{number}"><v>1</v></c></row>) }.join
        big = rewrite_xlsx(base_xlsx) { |name, content| name == "xl/worksheets/sheet2.xml" ? content.sub(%r{<row r="2".*?</row>}m, rows) : content }
        expect(Roo::Excelx).not_to receive(:new)
        expect { parse(big) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /exceeds the maximum supported 10000 rows/)
      end

      it "counts rows however the XML writes them: single quotes, no r attribute, or one sparse far-off index" do
        payroll_sheet = ->(rows) { rewrite_xlsx(base_xlsx) { |name, content| name == "xl/worksheets/sheet2.xml" ? content.sub(%r{<row r="2".*?</row>}m, rows) : content } }
        too_many = "exceeds the maximum supported 10000 rows"

        single_quoted = (2..10_002).map { |number| "<row r='#{number}'><c r='C#{number}'><v>1</v></c></row>" }.join
        expect(Roo::Excelx).not_to receive(:new)
        expect { parse(payroll_sheet.call(single_quoted)) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /#{too_many}/)

        unnumbered = Array.new(10_001) { "<row><c><v>1</v></c></row>" }.join
        expect { parse(payroll_sheet.call(unnumbered)) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /#{too_many}/)

        sparse = %(<row r="2"><c r="A2"><v>#{employee_01.id}</v></c></row><row spans="1:3" r="900000"><c r="A900000"><v>1</v></c></row>)
        expect { parse(payroll_sheet.call(sparse)) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /#{too_many}/)

        # An unnumbered row continues from the last explicit index.
        continued = %(<row r="10000"><c r="A10000"><v>1</v></c></row><row><c><v>1</v></c></row>)
        expect { parse(payroll_sheet.call(continued)) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /#{too_many}/)
      end

      it "stops a part mid-stream when its zip headers understate how far it inflates" do
        # Sets the uncompressed size in the part's local and central headers to 1 byte.
        understate = lambda do |bytes, part|
          patched = bytes.b
          { "PK\x03\x04".b => [ 22, 26, 30 ], "PK\x01\x02".b => [ 24, 28, 46 ] }.each do |signature, (size_at, name_length_at, name_at)|
            offset = 0
            while (offset = patched.index(signature, offset))
              name_length = patched.byteslice(offset + name_length_at, 2).unpack1("v")
              patched[offset + size_at, 4] = [ 1 ].pack("V") if patched.byteslice(offset + name_at, name_length) == part
              offset += 4
            end
          end
          patched
        end
        # Counts every inflated byte, and the most any single inflate call
        # produced, so the test proves the overshoot per step stays small.
        inflated = 0
        largest_step = 0
        allow_any_instance_of(Zlib::Inflate).to receive(:inflate).and_wrap_original do |original, *args, &block|
          step = 0
          count = lambda do |chunk|
            inflated += chunk.bytesize
            step += chunk.bytesize
            largest_step = step if step > largest_step
          end
          if block
            original.call(*args) do |chunk|
              count.call(chunk)
              block.call(chunk)
            end
          else
            original.call(*args).tap { |chunk| count.call(chunk.to_s) }
          end
        end
        expect(Roo::Excelx).not_to receive(:new)

        stub_const("PayrollIntake::UniversalWorkbook::Parser::MAX_UNCOMPRESSED_TOTAL_BYTES", 1024 * 1024)
        whole_archive = understate.call(rewrite_xlsx(base_xlsx, extra: { "xl/media/a.bin" => "\0" * (6 * 1024 * 1024) }), "xl/media/a.bin")
        Zip::File.open_buffer(StringIO.new(whole_archive)) { |zip| expect(zip.find_entry("xl/media/a.bin").size).to eq(1) }
        inflated = 0
        largest_step = 0
        expect { parse(whole_archive) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, "Workbook exceeds the maximum supported uncompressed size.")
        # Stopped within one inflated chunk of the 1 MB budget, not after inflating all 6 MB,
        # and no single 1 KiB compressed slice expanded past about 1 MiB.
        expect(inflated).to be < (1024 * 1024) + (64 * 1024)
        expect(largest_step).to be <= 1100 * 1024

        stub_const("PayrollIntake::UniversalWorkbook::Parser::MAX_UNCOMPRESSED_TOTAL_BYTES", 25 * 1024 * 1024)
        stub_const("PayrollIntake::UniversalWorkbook::Parser::MAX_UNCOMPRESSED_SHEET_XML_BYTES", 512 * 1024)
        one_part = understate.call(rewrite_xlsx(base_xlsx, extra: { "xl/media/b.bin" => "\0" * (6 * 1024 * 1024) }), "xl/media/b.bin")
        inflated = 0
        expect { parse(one_part) }.to raise_error(PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, /entry xl\/media\/b\.bin exceeds the maximum supported uncompressed size/)
        expect(inflated).to be < (512 * 1024) + (64 * 1024)
      end

      def crafted(bytes = base_xlsx, **options)
        parts = parts_of(bytes).map { |name, content| { name: name, content: content } }
        parts = yield(parts) if block_given?
        craft_zip(parts, **options)
      end

      # What Roo is handed: the copy's parts by name, and whether every local
      # header in it has bit 3 clear and agrees with its central record.
      def watch_roo
        seen = { parts: nil, consistent: nil }
        allow(Roo::Excelx).to receive(:new).and_wrap_original do |original, path, *rest|
          bytes = File.binread(path)
          Zip::File.open(path) do |zip|
            seen[:parts] = zip.entries.to_h { |entry| [ entry.name, entry.get_input_stream(&:read).b ] }
            seen[:consistent] = zip.entries.all? do |entry|
              flags, method, _, _, crc, csize, size = bytes.byteslice(entry.local_header_offset + 6, 20).unpack("vvvvVVV")
              flags.nobits?(0x08) && [ method, crc, csize, size ] == [ entry.compression_method, entry.crc, entry.compressed_size, entry.size ]
            end
          end
          original.call(path, *rest)
        end
        seen
      end

      def xml_parts(bytes = base_xlsx)
        parts_of(bytes).select { |name, _| name.end_with?(".xml", ".rels") }.to_h
      end

      # The parts Roo is handed from the upload, byte for byte: the worksheets
      # the workbook lists and the styles. The workbook, its relationships and
      # the package parts are written fresh; nothing else is copied.
      def copied_parts(bytes = base_xlsx)
        xml_parts(bytes).slice("xl/worksheets/sheet1.xml", "xl/worksheets/sheet2.xml", "xl/sharedStrings.xml", "xl/styles.xml")
      end

      def expect_validated_parse(bytes, roo, parts: copied_parts)
        expect(parse(bytes)[:rows].map { |row| row[:employee_id] }).to eq([ employee_01.id ])
        expect(roo[:parts].keys).to match_array(parts.keys + [ "[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels" ])
        expect(roo[:parts].slice(*parts.keys)).to eq(parts)
        expect(roo[:parts]["xl/_rels/workbook.xml.rels"]).to include('Target="worksheets/sheet1.xml"', 'Target="worksheets/sheet2.xml"')
        expect(roo[:consistent]).to be(true)
      end

      let(:invalid_workbook) { PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook }
      let(:damaged) { PayrollIntake::UniversalWorkbook::Parser::DAMAGED_WORKBOOK }

      it "reads workbooks however their zip is written: data descriptors signed or unsigned, ZIP64" do
        roo = watch_roo
        expect_validated_parse(crafted, roo)
        [ :signed, :unsigned ].each do |descriptor|
          expect_validated_parse(crafted { |parts| parts.map { |part| part.merge(descriptor: descriptor) } }, roo)
        end
        expect_validated_parse(crafted(zip64: true), roo)
        zip64_with_descriptors = crafted(zip64: true) { |parts| parts.map { |part| part.merge(descriptor: :signed) } }
        # A ZIP64 data descriptor carries 8-byte sizes (APPNOTE 4.3.9.2).
        name, content = parts_of(base_xlsx).first
        deflated = Zlib::Deflate.deflate(content, Zlib::DEFAULT_COMPRESSION).byteslice(2..-5)
        expect(zip64_with_descriptors).to include(deflated + [ 0x08074b50, Zlib.crc32(content), deflated.bytesize, content.bytesize ].pack("VVQ<Q<")), name
        expect_validated_parse(zip64_with_descriptors, roo)
      end

      it "reads a workbook LibreOffice saved" do
        soffice = %w[soffice libreoffice].find { |command| system("command -v #{command} > /dev/null 2>&1") }
        skip "LibreOffice is not installed" unless soffice

        Dir.mktmpdir do |dir|
          File.binwrite(File.join(dir, "hours.xlsx"), base_xlsx)
          out_dir = File.join(dir, "out")
          converted = system(soffice, "-env:UserInstallation=file://#{dir}/profile", "--headless", "--convert-to", "xlsx",
            "--outdir", out_dir, File.join(dir, "hours.xlsx"), out: File::NULL, err: File::NULL)
          expect(converted).to be(true)
          saved = File.binread(File.join(out_dir, "hours.xlsx"))
          expect(saved).not_to eq(base_xlsx)

          parsed = parse(saved)
          expect(parsed[:rows].map { |row| row[:employee_id] }).to eq([ employee_01.id ])
          expect(parsed[:metadata]).to include(company_id: company.id, period_start: period_start, period_end: period_end)
        end
      end

      it "reads a STORED part only as far as its central record says, and refuses one whose two sizes disagree" do
        roo = watch_roo
        types = xml_parts.fetch("[Content_Types].xml")
        macro_types = types.sub("</Types>", '<Default Extension="rels" ContentType="application/vnd.ms-office.vbaProject"/></Types>')
        stored = ->(name, content, **fields) { ->(parts) { parts.map { |part| part[:name] == name ? part.merge(content: content, method: 0, **fields) : part } } }

        # A macro content type hidden behind a short local header is still read.
        hidden = crafted(&stored.call("[Content_Types].xml", macro_types, local: { csize: 10, size: 10 }))
        expect { parse(hidden) }.to raise_error(invalid_workbook, /contains macros/)

        # Compressed and uncompressed sizes that differ (RubyZip would read the other one).
        split = crafted(&stored.call("[Content_Types].xml", macro_types, central: { csize: types.bytesize - 7 }))
        expect { parse(split) }.to raise_error(invalid_workbook, damaged)

        # A local header claiming 30 MiB is ignored; the copy has exactly the declared bytes.
        big_local = crafted(&stored.call("[Content_Types].xml", types, local: { csize: 30 << 20, size: 30 << 20 }, after: macro_types))
        expect_validated_parse(big_local, roo)

        # Declared sizes over the limits are refused before any bytes are read.
        over = crafted { |parts| parts + [ { name: "xl/media/big.bin", content: "x" * 100, method: 0, central: { csize: 21 << 20, size: 21 << 20 } } ] }
        expect { parse(over) }.to raise_error(invalid_workbook, /exceeds the maximum supported uncompressed size/)

        # Truncated: the CRC of the full sheet no longer matches, and a CRC that
        # matches the shorter bytes leaves the sheet as broken XML.
        sheet = xml_parts.fetch("xl/worksheets/sheet2.xml")
        cut = sheet.byteslice(0, sheet.bytesize - 50)
        expect { parse(crafted(&stored.call("xl/worksheets/sheet2.xml", sheet, central: { csize: cut.bytesize, size: cut.bytesize }))) }
          .to raise_error(invalid_workbook, damaged)
        expect { parse(crafted(&stored.call("xl/worksheets/sheet2.xml", cut, after: sheet.byteslice(-50, 50)))) }
          .to raise_error(invalid_workbook, /Workbook part xl\/worksheets\/sheet2\.xml is not valid XML/)
      end

      it "ignores local headers and data descriptors that disagree with the central directory" do
        roo = watch_roo
        sheet = "xl/worksheets/sheet2.xml"
        every = ->(change) { crafted { |parts| parts.map { |part| change.call(part) } } }
        wrong = [ 0xDEADBEEF, 1, 999_999 ].pack("VVV")

        variants = {
          "bit 3 only in the local header" => every.call(->(part) { part.merge(local: { flags: 0x08, crc: 0, csize: 0, size: 0 }) }),
          "bit 3 only in the central record" => every.call(->(part) { part.merge(central: { flags: 0x08 }) }),
          "a descriptor without bit 3 in the central record" => every.call(->(part) { part.merge(descriptor: :signed, central: { flags: 0 }) }),
          "a signed descriptor with the wrong values" => every.call(->(part) { part.merge(descriptor: "PK\x07\x08".b + wrong) }),
          "an unsigned descriptor with the wrong values" => every.call(->(part) { part.merge(descriptor: wrong) }),
          "a descriptor signature followed by junk" => every.call(->(part) { part.merge(descriptor: "PK\x07\x08junk-and-more-junk".b) }),
          "a local header that says STORED" => every.call(->(part) { part[:name] == sheet ? part.merge(local: { method: 0 }) : part })
        }
        variants.each_value { |bytes| expect_validated_parse(bytes, roo) }
      end

      it "refuses duplicate part names and parts that share or overrun their bytes" do
        expect(Roo::Excelx).not_to receive(:new)
        sheet = "xl/worksheets/sheet2.xml"
        content = xml_parts.fetch(sheet)

        many = crafted { |parts| parts + Array.new(300) { { name: sheet, content: content } } }
        expect { parse(many) }.to raise_error(invalid_workbook, /has 312 parts, which exceeds the maximum supported 200/)

        bigger = content.sub(%r{<row r="2".*?</row>}m, (2..50_001).map { |number| %(<row r="#{number}"><c r="C#{number}"><v>1</v></c></row>) }.join)
        twice = crafted { |parts| parts + [ { name: sheet, content: bigger } ] }
        expect { parse(twice) }.to raise_error(invalid_workbook, damaged)

        # A STORED part whose declared length runs on into the next part's header.
        overrun = crafted do |parts|
          longer = parts.first[:content].bytesize + 40
          [ parts.first.merge(method: 0, central: { csize: longer, size: longer }), *parts.drop(1) ]
        end
        expect { parse(overrun) }.to raise_error(invalid_workbook, damaged)

        # Two names whose central records point at the same bytes.
        shared = crafted { |parts| parts + [ { name: "xl/media/copy.bin", content: parts.first[:content], offset_of: parts.first[:name] } ] }
        expect { parse(shared) }.to raise_error(invalid_workbook, damaged)
      end

      it "counts rows in the part a sheet relationship names, wherever it sits" do
        sheet = "xl/worksheets/sheet2.xml"
        rows = (2..50_001).map { |number| %(<row r="#{number}"><c r="A#{number}"><v>#{employee_01.id}</v></c><c r="C#{number}"><v>1</v></c></row>) }.join
        bigger = xml_parts.fetch(sheet).sub(%r{<row r="2".*?</row>}m, rows)
        expect(Roo::Excelx).not_to receive(:new)

        # The PAYROLL sheet moved to xl/sheet2.xml and pointed at by its relationship.
        moved = crafted do |parts|
          parts.map do |part|
            case part[:name]
            when sheet then part.merge(name: "xl/sheet2.xml", content: bigger)
            when "xl/_rels/workbook.xml.rels" then part.merge(content: part[:content].sub('Target="worksheets/sheet2.xml"', 'Target="sheet2.xml"'))
            else part
            end
          end
        end
        expect { parse(moved) }.to raise_error(invalid_workbook, /exceeds the maximum supported 10000 rows/)
      end

      it "reads only the part a sheet relationship names; a look-alike part elsewhere is never copied" do
        roo = watch_roo
        sheet = xml_parts.fetch("xl/worksheets/sheet2.xml")
        rows = (2..50_001).map { |number| %(<row r="#{number}"><c r="A#{number}"><v>#{employee_01.id}</v></c></row>) }.join
        # Roo's suffix match would have found these for worksheets/sheet2.xml.
        shadow = crafted do |parts|
          parts + [ { name: "a/worksheets/sheet2.xml", content: sheet.sub(">40<", ">80<") },
                    { name: "b/worksheets/sheet2.xml", content: sheet.sub(%r{<row r="2".*?</row>}m, rows) } ]
        end
        expect(parse(shadow)[:rows].sole).to include(employee_id: employee_01.id, week1_hours: BigDecimal("40"))
        expect(roo[:parts].keys).not_to include(a_string_starting_with("a/"), a_string_starting_with("b/"))

        # The same part named by "/xl/..." (absolute) and "xl/..." (Roo's suffix spelling) still reads.
        %w[/xl/worksheets/sheet2.xml xl/worksheets/sheet2.xml].each do |target|
          moved = crafted do |parts|
            parts.map { |part| part[:name] == "xl/_rels/workbook.xml.rels" ? part.merge(content: part[:content].sub('Target="worksheets/sheet2.xml"', %(Target="#{target}"))) : part }
          end
          expect_validated_parse(moved, roo)
        end
      end

      it "refuses a part whose declared length disagrees with its DEFLATE stream" do
        # Overwrites fields of one part's local ("PK\3\4") and/or central ("PK\1\2") header.
        patch = lambda do |bytes, part, local: {}, central: {}|
          patched = bytes.b
          { "PK\x03\x04".b => [ local, 26, 30 ], "PK\x01\x02".b => [ central, 28, 46 ] }.each do |signature, (fields, name_length_at, name_at)|
            offset = 0
            while (offset = patched.index(signature, offset))
              name_length = patched.byteslice(offset + name_length_at, 2).unpack1("v")
              if patched.byteslice(offset + name_at, name_length) == part
                fields.each do |at, change|
                  width = at.in?([ 8, 10 ]) ? 2 : 4
                  format = width == 2 ? "v" : "V"
                  patched[offset + at, width] = [ change.call(patched.byteslice(offset + at, width).unpack1(format)) ].pack(format)
                end
              end
              offset += 4
            end
          end
          patched
        end
        bytes = rewrite_xlsx(base_xlsx, extra: { "xl/media/c.bin" => "z" * 200_000 })
        expect(Roo::Excelx).not_to receive(:new)

        # Central compressed length 64 bytes too long: the stream ends early.
        central_only = patch.call(bytes, "xl/media/c.bin", central: { 20 => ->(size) { size + 64 } })
        expect { parse(central_only) }.to raise_error(invalid_workbook, damaged)

        # Both lengths 64 bytes too long.
        both = patch.call(bytes, "xl/media/c.bin", local: { 18 => ->(size) { size + 64 } }, central: { 20 => ->(size) { size + 64 } })
        expect { parse(both) }.to raise_error(invalid_workbook, damaged)

        # Both lengths one byte short: the stream is cut off.
        short = patch.call(bytes, "xl/media/c.bin", local: { 18 => ->(size) { size - 1 } }, central: { 20 => ->(size) { size - 1 } })
        expect { parse(short) }.to raise_error(invalid_workbook, damaged)
      end

      # Review of the clean copy (#720 round 3): what reached Roo through the copy.
      def with_part(bytes, name, &change)
        crafted(bytes) { |parts| parts.map { |part| part[:name] == name ? part.merge(content: change.call(part[:content])) : part } }
      end

      def utf16(xml)
        ("\uFEFF" + xml.force_encoding(Encoding::UTF_8).sub('encoding="UTF-8"', 'encoding="UTF-16"')).encode(Encoding::UTF_16LE).b
      end

      it "leaves comment, sheet and drawing relationship parts out of the copy, whatever number they carry" do
        roo = watch_roo
        huge = crafted do |parts|
          parts + [ { name: "xl/comments1000000000.xml", content: %(<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>) },
                    { name: "xl/worksheets/_rels/sheet1000000000.xml.rels", content: %(<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>) },
                    { name: "xl/drawings/_rels/drawing1000000000.xml.rels", content: %(<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>) } ]
        end
        expect_validated_parse(huge, roo)
      end

      it "refuses a sheet relationship target that isn't a plain path to one part, before Roo sees it" do
        expect(Roo::Excelx).not_to receive(:new)
        [ "worksheets/((a+)+)\\1.xml", "worksheets/sheet2.xml?x", "../xl/worksheets/sheet2.xml", "worksheets/../worksheets/sheet2.xml",
          "http://example.com/sheet2.xml", "worksheets/sheet%32.xml", "worksheets/missing.xml" ].each do |target|
          bytes = with_part(base_xlsx, "xl/_rels/workbook.xml.rels") { |rels| rels.sub('Target="worksheets/sheet2.xml"', %(Target="#{target.encode(xml: :attr)[1..-2]}")) }
          expect { parse(bytes) }.to raise_error(invalid_workbook, damaged), target
        end
        external = with_part(base_xlsx, "xl/_rels/workbook.xml.rels") { |rels| rels.sub('Target="worksheets/sheet2.xml"', 'Target="worksheets/sheet2.xml" TargetMode="External"') }
        expect { parse(external) }.to raise_error(invalid_workbook, damaged)
        # Two sheets naming one part would copy it twice.
        twice = with_part(base_xlsx, "xl/_rels/workbook.xml.rels") { |rels| rels.sub('Target="worksheets/sheet1.xml"', 'Target="worksheets/sheet2.xml"') }
        expect { parse(twice) }.to raise_error(invalid_workbook, damaged)
      end

      it "reads a sheet whose hyperlink covers every cell without expanding it" do
        rels_namespace = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        link = %(<Relationship Id="rIdLink" Type="#{rels_namespace}/hyperlink" Target="https://example.com" TargetMode="External"/>)
        linked = crafted do |parts|
          parts.map do |part|
            case part[:name]
            when "xl/worksheets/sheet2.xml"
              part.merge(content: part[:content].sub("</sheetData>", %(</sheetData><hyperlinks><hyperlink xmlns:r="#{rels_namespace}" ref="A1:XFD1048576" r:id="rIdLink"/></hyperlinks>)))
            when "xl/worksheets/_rels/sheet2.xml.rels" then part.merge(content: part[:content].sub("</Relationships>", "#{link}</Relationships>"))
            else part
            end
          end
        end
        expect(parts_of(linked).to_h.fetch("xl/worksheets/_rels/sheet2.xml.rels")).to include("rIdLink")
        copied = nil
        expect(Roo::Excelx).to receive(:new).and_wrap_original do |original, path, options|
          expect(options).to include(no_hyperlinks: true)
          copied = Zip::File.open(path) { |zip| zip.entries.map(&:name) }
          original.call(path, options)
        end
        expect(parse(linked)[:rows].map { |row| row[:employee_id] }).to eq([ employee_01.id ])
        expect(copied).not_to include("xl/worksheets/_rels/sheet2.xml.rels")
      end

      it "bounds a far cell after a nested row before Roo sees the sheet" do
        expect(Roo::Excelx).not_to receive(:new)
        nested = with_part(base_xlsx, "xl/worksheets/sheet2.xml") do |sheet|
          sheet.sub("</sheetData>", '<row r="3"><c r="A3"><extLst><row/></extLst></c><c r="B99999999"><v>1</v></c></row></sheetData>')
        end
        expect { parse(nested) }.to raise_error(invalid_workbook, /PAYROLL exceeds the maximum supported 10000 rows/)
      end

      # Round 5: Roo drops prefixes and reads x:r as r; the old row scan ignored it.
      it "refuses a prefixed cell reference before Roo sees the sheet" do
        expect(Roo::Excelx).not_to receive(:new)
        prefixed = with_part(base_xlsx, "xl/worksheets/sheet2.xml") do |sheet|
          sheet.sub("<worksheet ", '<worksheet xmlns:x="urn:x" ').sub("</sheetData>", '<row r="3"><c x:r="B99999999"><v>1</v></c></row></sheetData>')
        end
        expect { parse(prefixed) }.to raise_error(invalid_workbook, damaged)
      end

      it "refuses a macro relationship in any relationships part" do
        expect(Roo::Excelx).not_to receive(:new)
        macro = %(<Relationship Id="rIdVba" Type="http://schemas.microsoft.com/office/2006/relationships/vbaProject" Target="vbaProject.bin"/></Relationships>)
        [ "xl/_rels/workbook.xml.rels", "xl/worksheets/_rels/sheet2.xml.rels", "_rels/.rels" ].each do |part|
          expect { parse(with_part(base_xlsx, part) { |rels| rels.sub("</Relationships>", macro) }) }.to raise_error(invalid_workbook, /contains macros/), part
        end
      end

      it "refuses a cell past Excel's last column before Roo or the header loop reads it" do
        expect(Roo::Excelx).not_to receive(:new)
        far = with_part(base_xlsx, "xl/worksheets/sheet2.xml") { |sheet| sheet.sub(%r{(<row r="1"[^>]*>)}, '\\1<c r="ZZZZZZ1" t="inlineStr"><is><t>x</t></is></c>') }
        expect { parse(far) }.to raise_error(invalid_workbook, /PAYROLL exceeds the maximum supported 16384 columns/)

        # Cells without r count across the row, as Roo places them.
        cells = Array.new(16_385) { "<c><v>1</v></c>" }.join
        wide = with_part(base_xlsx, "xl/worksheets/sheet2.xml") { |sheet| sheet.sub("</sheetData>", "<row>#{cells}</row></sheetData>") }
        expect { parse(wide) }.to raise_error(invalid_workbook, /exceeds the maximum supported 16384 columns/)

        stub_const("PayrollIntake::UniversalWorkbook::Parser::MAX_SHEET_COLUMNS", 3)
        expect { parse(base_xlsx) }.to raise_error(invalid_workbook, /exceeds the maximum supported 3 columns/)
      end

      it "removes the copy and Roo's unpacked files after every parse, read or refused" do
        made = []
        allow(Dir).to receive(:mktmpdir).and_wrap_original do |original, *args, &block|
          next original.call(*args).tap { |dir| made << dir } unless block

          original.call(*args) do |dir|
            made << dir
            block.call(dir)
          end
        end
        closed = 0
        allow_any_instance_of(Roo::Excelx).to receive(:close).and_wrap_original do |original|
          closed += 1
          original.call
        end

        parse(base_xlsx)
        # Roo raises while reading this one.
        allow_any_instance_of(Roo::Excelx::Sheet).to receive(:last_row).and_raise(RuntimeError, "unreadable")
        expect { parse(base_xlsx) }.to raise_error(invalid_workbook, /couldn’t read the Excel workbook/)
        expect { parse(with_part(base_xlsx, "xl/worksheets/sheet2.xml") { |sheet| sheet.sub("</sheetData>", "<row r=\"20000\"/></sheetData>") }) }
          .to raise_error(invalid_workbook)
        expect(closed).to eq(2)
        expect(made.size).to be >= 5
        expect(made.select { |dir| File.exist?(dir) }).to be_empty
      end

      it "reads content types and formulas from decoded XML, not raw bytes" do
        expect(Roo::Excelx).not_to receive(:new)
        declare = ->(content_type) { with_part(base_xlsx, "[Content_Types].xml") { |types| types.sub("</Types>", %(<Default Extension="rels" ContentType="#{content_type}"/></Types>)) } }
        expect { parse(declare.call("application/vnd.ms-office.vbaProj&#x65;ct")) }.to raise_error(invalid_workbook, /contains macros/)
        expect { parse(declare.call("application/vnd.ms-excel.sheet.macro&#x45;nabled.main+xml")) }.to raise_error(invalid_workbook, /contains macros/)
        override = with_part(base_xlsx, "[Content_Types].xml") { |types| types.sub("</Types>", '<Override PartName="/xl/vba&#80;roject.bin" ContentType="application/octet-stream"/></Types>') }
        expect { parse(override) }.to raise_error(invalid_workbook, /contains macros/)
        wide = with_part(base_xlsx, "[Content_Types].xml") { |types| utf16(types.sub("</Types>", '<Default Extension="RELS" ContentType="application/vnd.ms-office.vbaProject"/></Types>')) }
        expect { parse(wide) }.to raise_error(invalid_workbook, /contains macros/)

        # A DOCTYPE could define entities; no workbook part needs one.
        doctype = with_part(base_xlsx, "xl/worksheets/sheet2.xml") { |sheet| sheet.sub("?>", '?><!DOCTYPE worksheet [<!ENTITY hours "40">]>') }
        expect { parse(doctype) }.to raise_error(invalid_workbook, /sheet2\.xml is not valid XML/)
      end

      it "finds formulas in a UTF-16 sheet, so an unusable cache is reported on its row" do
        uncached = with_part(base_xlsx, "xl/worksheets/sheet2.xml") do |sheet|
          utf16(sheet.sub(%r{<c r="C2"[^>]*>.*?</c>}m, '<c r="C2"><f>1+1</f><v></v></c>'))
        end
        row = parse(uncached)[:rows].sole
        expect(row[:parse_errors].map { |error| error[:code] }).to include("formula_value_unavailable")
      end

      it "ignores rows inside parts the copy leaves out, like external link caches" do
        rows = (1..20_000).map { |number| %(<row r="#{number}"><cell r="A#{number}"><v>1</v></cell></row>) }.join
        linked = crafted do |parts|
          parts + [ { name: "xl/externalLinks/externalLink1.xml",
                      content: %(<externalLink xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><externalBook><sheetDataSet><sheetData sheetId="0">#{rows}</sheetData></sheetDataSet></externalBook></externalLink>) } ]
        end
        expect(parse(linked)[:rows].map { |row| row[:employee_id] }).to eq([ employee_01.id ])
      end

      it "refuses two sheets whose names differ only in case, and keeps chart sheets from shifting the others" do
        expect { parse(with_part(base_xlsx, "xl/workbook.xml") { |workbook| workbook.sub('name="START HERE"', 'name="payroll "') }) }
          .to raise_error(invalid_workbook, /more than one sheet named PAYROLL/)

        roo = watch_roo
        chart = crafted do |parts|
          parts.map do |part|
            case part[:name]
            when "xl/workbook.xml" then part.merge(content: part[:content].sub("<sheets>", '<sheets><sheet name="Chart" sheetId="9" r:id="rIdChart"/>'))
            when "xl/_rels/workbook.xml.rels"
              part.merge(content: part[:content].sub("</Relationships>", '<Relationship Id="rIdChart" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chartsheet" Target="chartsheets/sheet1.xml"/></Relationships>'))
            else part
            end
          end + [ { name: "xl/chartsheets/sheet1.xml", content: %(<chartsheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>) } ]
        end
        parsed = parse(chart)
        expect(parsed[:rows].map { |row| row[:employee_id] }).to eq([ employee_01.id ])
        expect(parsed[:metadata]).to include(company_id: company.id)
        expect(roo[:parts]["xl/workbook.xml"]).not_to include("Chart")
      end

      it "refuses a huge cell and keeps echoed input short" do
        huge = "N" * 5_000
        bytes = build_csv_bytes(rows: [ [ employee_01.id, "Employee 01", "x" * 300, "8", *Array.new(11, ""), huge ] ])
        row = PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("huge.csv", bytes, csv_mime), company: company, pay_period: pay_period)[:rows].sole
        expect(row[:notes]).to be_nil
        messages = row[:parse_errors].map { |error| error[:message] }
        expect(messages).to include("Row 2: Notes is longer than 1,000 characters. Shorten it.")
        week = messages.find { |message| message.include?("Week 1 Hours") }
        expect(week).to include("(got \"#{'x' * 40}…\")")
        expect(messages.map(&:length).max).to be < 200
      end

      it "requires this period's START HERE only when asked (the portal); staff keeps CSVs and plain workbooks" do
        package = Axlsx::Package.new
        package.workbook.add_worksheet(name: PayrollIntake::UniversalWorkbook::Template::PAYROLL_SHEET) do |sheet|
          sheet.add_row(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
          sheet.add_row([ employee_01.id, "Employee 01", 40, 40 ])
        end
        plain = package.to_stream.read
        csv = build_csv_bytes(rows: [ [ employee_01.id, "Employee 01", "40", "40", *Array.new(12, "") ] ])
        template_required = PayrollIntake::UniversalWorkbook::Parser::TemplateRequired

        expect(parse(plain)[:rows].size).to eq(1)
        expect(PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("hours.csv", csv, csv_mime), company: company, pay_period: pay_period)[:rows].size).to eq(1)
        expect(parse(base_xlsx, require_template: true)[:rows].size).to eq(1)

        expect { parse(plain, require_template: true) }.to raise_error(template_required)
        expect do
          PayrollIntake::UniversalWorkbook::Parser.parse_file(upload_for("hours.csv", csv, csv_mime), company: company, pay_period: pay_period, require_template: true)
        end.to raise_error(template_required)
        # Company ID (START HERE B3) cleared.
        no_company = rewrite_xlsx(base_xlsx) { |name, content| name == "xl/worksheets/sheet1.xml" ? content.sub(%r{<c r="B3"[^>]*>.*?</c>}m, "") : content }
        expect { parse(no_company, require_template: true) }.to raise_error(template_required)
      end
    end
  end
end
