# frozen_string_literal: true

require "rails_helper"
require "csv"
require "roo"

RSpec.describe "Cornerstone universal workbook endpoints (staff + client portal)", type: :request do
  let(:xlsx_mime) { "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" }
  let(:csv_mime) { "text/csv" }

  let(:organization) { create(:organization) }
  let(:company) do
    create(
      :company,
      organization: organization,
      name: "Fixture Universal Co",
      pay_frequency: "biweekly",
      payroll_intake_source_types: [ "cornerstone_workbook" ]
    )
  end
  let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
  let(:client_user) do
    user = create(:user, organization: organization, company: company, role: "client")
    CompanyAssignment.create!(user: user, company: company)
    user
  end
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
      notes: "Confirmed workweek"
    )
  end
  let!(:pay_period) do
    create(
      :pay_period,
      company: company,
      company_workweek: workweek,
      start_date: Date.new(2026, 6, 14),
      end_date: Date.new(2026, 6, 27),
      pay_date: Date.new(2026, 7, 3),
      status: "draft"
    )
  end
  let!(:employee_01) { create(:employee, company: company, first_name: "Employee", last_name: "01", pay_rate: 20.00) }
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
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
  end

  describe "Staff template download and preview -> apply endpoints" do
    before { stub_portal_user(Api::V1::Admin::PayrollIntakeImportsController, staff, company) }

    it "downloads pre-filled XLSX and CSV templates and previews + applies an uploaded CSV through the merged path" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/template",
          params: { source_type: "cornerstone_workbook", file_format: "xlsx" }
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq(xlsx_mime)
      expect(response.headers["Content-Disposition"]).to include("fixture-universal-co-cornerstone-workbook-2026-06-27.xlsx")

      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/template",
          params: { source_type: "cornerstone_workbook", file_format: "csv" }
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq(csv_mime)
      csv_rows = CSV.parse(response.body)
      expect(csv_rows.first).to eq(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
      expect(csv_rows[1][0].to_i).to eq(employee_01.id)
      expect(csv_rows[1][1]).to eq("Employee 01")

      # Fill in Employee 01's row and upload to preview -> apply
      filled_csv = CSV.generate do |csv|
        csv << csv_rows.first
        csv << [ employee_01.id, "Employee 01", "44.00", "38.00", "", "", "4.00", "0", "50.00", "NO", "100.00", "", "", "", "25.00", "" ]
      end
      upload = portal_upload("filled.csv", filled_csv, csv_mime)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview",
           params: { source_type: "cornerstone_workbook", files: [ upload ] }
      expect(response).to have_http_status(:ok), response.body

      session_payload = response.parsed_body.fetch("import")
      row_payload = session_payload.fetch("rows").sole
      expect(row_payload).to include(
        "employee_id" => employee_01.id,
        "regular_hours" => 78.0,
        "overtime_hours" => 4.0,
        "pto_hours" => 4.0,
        "reported_tips" => 50.0,
        "tips_paid_out" => 0.0,
        "bonus" => 100.0,
        "loan_deduction" => 25.0
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/#{session_payload.fetch('id')}/apply",
           params: {
             rows: [ { id: row_payload.fetch("id"), disposition: "included" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee_01)
      expect(item).to have_attributes(
        hours_worked: BigDecimal("78.00"),
        overtime_hours: BigDecimal("4.00"),
        pto_hours: BigDecimal("4.00"),
        reported_tips: BigDecimal("50.00"),
        tips_paid_out: BigDecimal("0.00"),
        bonus: BigDecimal("100.00"),
        bonus_source: "import",
        loan_deduction: BigDecimal("25.00"),
        import_source: "cornerstone_workbook",
        import_origin: "intake"
      )
    end
  end

  describe "Client portal template download and submission" do
    before do
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
    end

    it "downloads pre-filled templates, refuses a CSV at the portal, and submits this period's filled workbook" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"

      get "/api/v1/client/payroll_submission_periods/#{ref}/template", params: { file_format: "xlsx" }
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq(xlsx_mime)
      downloaded = response.body.b

      get "/api/v1/client/payroll_submission_periods/#{ref}/template", params: { file_format: "csv" }
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq(csv_mime)
      csv_rows = CSV.parse(response.body)
      expect(csv_rows.first).to eq(PayrollIntake::UniversalWorkbook::Template::COLUMNS)
      expect(csv_rows[1][0].to_i).to eq(employee_01.id)

      filled_csv = CSV.generate do |csv|
        csv << csv_rows.first
        csv << [ employee_01.id, "Employee 01", "40.00", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      end
      expect do
        post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
             params: { payroll_workbook: portal_upload("client-filled.csv", filled_csv, csv_mime), no_changes: "true", changes: "[]" }
      end.not_to change(PayrollSubmission, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "payroll_workbook")).to include(PayrollSubmissions::WorkbookCheck::TEMPLATE_REQUIRED)

      # The client fills Week 1 and Week 2 in the workbook they downloaded.
      filled_xlsx = Zip::OutputStream.write_buffer do |out|
        Zip::InputStream.open(StringIO.new(downloaded)) do |input|
          while (entry = input.get_next_entry)
            content = input.read
            if entry.name == "xl/worksheets/sheet2.xml"
              content = content.sub(%r{<c r="C2"([^>]*?)/>}, '<c r="C2"\\1><v>40</v></c>').sub(%r{<c r="D2"([^>]*?)/>}, '<c r="D2"\\1><v>40</v></c>')
              expect(content).to include("<v>40</v></c><c r=\"D2\"")
            end
            out.put_next_entry(entry.name)
            out.write(content)
          end
        end
      end.string
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: portal_upload("client-filled.xlsx", filled_xlsx, xlsx_mime),
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([])
      submission_docs = response.parsed_body.dig("data", "submissions", 0, "documents")
      expect(submission_docs.sole).to include("role" => "payroll_workbook", "file_name" => "client-filled.xlsx")
    end

    it "checks the workbook while the client sends it and lists each problem by row in plain words" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      blank = Array.new(12, "")
      workbook_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "7:30", "8", *blank ]
        csv << [ 999_999, "Someone New", "10", "10", *blank ]
        csv << [ "", "Jamie Newhire", "12", "12", *blank ]
        csv << [ "", "TOTAL", "=SUM(C2:C4)", "30", *blank ]
      end

      expect do
        post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
             params: { payroll_workbook: portal_hours_upload(workbook_csv, period: pay_period, name: "hours.xlsx"), no_changes: "true", changes: "[]" }
      end.not_to change(PayrollSubmission, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      problems = response.parsed_body.dig("details", "payroll_workbook")
      expect(problems.first).to eq("Fix these in your workbook, then upload it again:")
      expect(problems).to include(
        "Row 2 (Employee 01): Week 1 Hours \"7:30\" looks like hours and minutes. Enter hours as a decimal: type 7.5 instead.",
        a_string_starting_with("Row 3 (Someone New): Employee ID 999999 isn't on your Cornerstone employee list."),
        a_string_starting_with("Row 4 (Jamie Newhire): has hours but no Employee ID. For a new hire"),
        "Row 5 (TOTAL): looks like a totals row. Delete it; Cornerstone adds up the hours."
      )
      expect(problems.grep(/Row 5/).size).to eq(1)
      expect(problems.join).not_to include("enter both Week 1 and Week 2")
    end

    it "refuses last period's workbook at upload and tells the client to use this period's template" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      old_template = PayrollIntake::UniversalWorkbook::Template.new(
        company: company, start_date: pay_period.start_date - 14, end_date: pay_period.end_date - 14, pay_date: pay_period.pay_date - 14
      ).generate_xlsx

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_upload("old.xlsx", old_template, xlsx_mime), no_changes: "true", changes: "[]" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "payroll_workbook")).to include(
        a_string_starting_with("This workbook is for a different pay period. Download the template on this page")
      )
    end

    it "takes only this company's template for this period at the portal; staff intake keeps taking CSVs and plain workbooks" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      hours = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "40", "40", *Array.new(12, "") ]
      end
      other_company = create(:company, organization: organization, name: "Other Fixture Co", payroll_intake_source_types: [ "cornerstone_workbook" ])
      dates = { start_date: pay_period.start_date, end_date: pay_period.end_date, pay_date: pay_period.pay_date }
      refused = {
        "last-period.xlsx" => [ portal_hours_workbook(hours, company: company, start_date: pay_period.start_date - 14, end_date: pay_period.end_date - 14), "This workbook is for a different pay period." ],
        "other-company.xlsx" => [ portal_hours_workbook(hours, company: other_company, **dates), "This workbook is for a different business." ],
        "hours.csv" => [ hours, PayrollSubmissions::WorkbookCheck::TEMPLATE_REQUIRED ],
        "no-start-here.xlsx" => [ portal_hours_workbook(hours, company: company, start_sheet: false, **dates), PayrollSubmissions::WorkbookCheck::TEMPLATE_REQUIRED ]
      }
      refused.each do |name, (bytes, message)|
        upload = portal_upload(name, bytes, name.end_with?(".csv") ? csv_mime : xlsx_mime)
        expect do
          post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: { payroll_workbook: upload, no_changes: "true", changes: "[]" }
        end.not_to change(PayrollSubmission, :count)
        expect(response).to have_http_status(:unprocessable_entity), name
        expect(response.parsed_body.dig("details", "payroll_workbook")).to contain_exactly(a_string_starting_with(message)), name
      end
      expect(stored_objects).to be_empty

      stub_portal_user(Api::V1::Admin::PayrollIntakeImportsController, staff, company)
      previous = nil
      { "hours.csv" => [ hours, csv_mime ], "no-start-here.xlsx" => [ refused.dig("no-start-here.xlsx", 0), xlsx_mime ] }.each do |name, (bytes, mime)|
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview",
             params: { source_type: "cornerstone_workbook", files: [ portal_upload(name, bytes, mime) ],
                       supersedes_package_id: previous, supersession_reason: previous && "Staff re-checked the same hours" }.compact
        expect(response).to have_http_status(:ok), "#{name}: #{response.body}"
        expect(response.parsed_body.dig("import", "rows").sole).to include("employee_id" => employee_01.id, "regular_hours" => 80.0)
        previous = response.parsed_body.dig("import", "package_id")
      end
    end

    it "accepts the hours and hands the workweek check to Cornerstone when the workweek isn't set up or doesn't line up" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      hours = ->(week1) do
        CSV.generate do |csv|
          csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
          csv << [ employee_01.id, "Employee 01", week1, "40", *Array.new(12, "") ]
        end
      end

      workweek.update_columns(confirmation_status: (CompanyWorkweek::CONFIRMATION_STATUSES - [ "confirmed" ]).first)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(hours.call("40"), period: pay_period), no_changes: "true", changes: "[]" }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([ PayrollSubmissions::WorkbookCheck::WORKWEEK_NOT_SET_UP ])

      workweek.update_columns(confirmation_status: "confirmed", starts_on_weekday: 1)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(hours.call("39"), period: pay_period), no_changes: "true", changes: "[]", based_on_revision: "1" }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([ PayrollSubmissions::WorkbookCheck::WORKWEEK_MISMATCH ])
    end

    it "keeps the workweek notice when a lost response is replayed or a later revision keeps the workbook" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      hours = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "40", "40", *Array.new(12, "") ]
      end
      bytes = portal_hours_workbook(hours, company: company, start_date: pay_period.start_date, end_date: pay_period.end_date, pay_date: pay_period.pay_date)
      send_hours = -> { portal_upload("hours.xlsx", bytes, xlsx_mime) }
      not_set_up = [ PayrollSubmissions::WorkbookCheck::WORKWEEK_NOT_SET_UP ]
      workweek.update_columns(confirmation_status: (CompanyWorkweek::CONFIRMATION_STATUSES - [ "confirmed" ]).first)

      first = { payroll_workbook: send_hours.call, no_changes: "true", changes: "[]", idempotency_key: "send-hours-1" }
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: first
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq(not_set_up)
      workbook_id = response.parsed_body.dig("data", "submissions", 0, "documents").find { |doc| doc["role"] == "payroll_workbook" }.dig("document", "id")

      # The browser lost the first response and retries the same send.
      expect do
        post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: first.merge(payroll_workbook: send_hours.call)
      end.not_to change(PayrollSubmission, :count)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["outcome"]).to eq("replayed")
      expect(response.parsed_body["notices"]).to eq(not_set_up)

      # A correction that only adds a note keeps the workbook it already sent.
      expect do
        post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
             params: { keep_document_ids: [ workbook_id ], no_changes: "true", changes: "[]", notes: "Adding a note", based_on_revision: "1" }
      end.to change(PayrollSubmission, :count).by(1)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq(not_set_up)

      # Round 9 review of #720: the same correction under a new key is a duplicate, and keeps the notice.
      expect do
        post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
             params: { keep_document_ids: [ workbook_id ], no_changes: "true", changes: "[]", notes: "Adding a note", based_on_revision: "2", idempotency_key: "send-note-again" }
      end.not_to change(PayrollSubmission, :count)
      expect(response.parsed_body["outcome"]).to eq("duplicate")
      expect(response.parsed_body["notices"]).to eq(not_set_up)

      # Once Cornerstone confirms a workweek that lines up, the kept workbook has nothing left to check by hand.
      workweek.update_columns(confirmation_status: "confirmed")
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { keep_document_ids: [ workbook_id ], no_changes: "true", changes: "[]", notes: "Another note", based_on_revision: "2" }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([])
    end

    it "refuses an empty workbook and hours beyond the pay period, and keeps final-paycheck hours for leavers" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      empty = CSV.generate { |csv| csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS; csv << [ employee_01.id, "Employee 01", *Array.new(14, "") ] }
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(empty, period: pay_period, name: "empty.xlsx"), no_changes: "true", changes: "[]" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "payroll_workbook")).to include(a_string_starting_with("No hours or pay entries were found."))

      leaver = create(:employee, company: company, first_name: "Former", last_name: "Worker", pay_rate: 15.00, status: "terminated", termination_date: pay_period.start_date + 2)
      rows = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "40", "40", "", "", "400", *Array.new(9, "") ]
        csv << [ leaver.id, "Former Worker", "8", "0", *Array.new(12, "") ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(rows, period: pay_period, name: "caps.xlsx"), no_changes: "true", changes: "[]" }
      problems = response.parsed_body.dig("details", "payroll_workbook")
      expect(problems).to include(a_string_including("Row 2 (Employee 01): PTO Hours (400.0) is more than the 336 hours in this pay period."))
      leaver_line = problems.find { |line| line.start_with?("Row 3 (Former Worker)") }
      expect(leaver_line).to include("need a final paycheck, message Cornerstone before uploading")
      expect(leaver_line).not_to include("Clear the row")
    end

    it "forbids template download when payroll files are not enabled for the client" do
      company.update!(payroll_intake_source_types: [ "spike_email" ])
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"

      get "/api/v1/client/payroll_submission_periods/#{ref}/template", params: { file_format: "csv" }
      expect(response).to have_http_status(:forbidden)
    end

    it "supports full client portal workbook submit -> staff preview -> apply with 75 reg / 5 OT hours and $25 bonus" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "", "", "25.00", "", "", "", "", "" ]
      end
      upload = portal_hours_upload(filled_csv, period: pay_period, name: "portal-biweekly.xlsx")

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: upload,
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")
      expect(submission_id).to be_present

      # Staff previews the client-submitted universal workbook via the portal import bridge
      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: { submission_id: submission_id, tips_paid_out_from_tips: true },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      preview = response.parsed_body.fetch("preview")
      # A staff toggle can't contradict the client's tip setting that apply uses.
      expect(preview.fetch("tips_paid_out_from_tips")).to be(false)
      expect(preview.fetch("matched_count")).to eq(1)
      expect(preview.fetch("can_apply")).to be(true)
      expect(preview.fetch("matched").sole).to include(
        "employee_id" => employee_01.id,
        "regular_hours" => 75.0,
        "overtime_hours" => 5.0,
        "bonus" => 25.0,
        "confidence" => 1.0,
        "pay_rate" => 20.0
      )

      import_id = response.parsed_body.fetch("import_id")
      portal_source_id = response.parsed_body.dig("portal_source", "selection_id")
      expect(portal_source_id).to be_present

      # Staff applies the reviewed portal workbook through PayrollIntake::ApplyService
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import_id, portal_source_id: portal_source_id },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee_01)
      expect(item.hours_worked).to eq(BigDecimal("75.00"))
      expect(item.overtime_hours).to eq(BigDecimal("5.00"))
      expect(item.hours_worked + item.overtime_hours).to eq(BigDecimal("80.00"))
      expect(item.bonus).to eq(BigDecimal("25.00"))
      expect(item.bonus_source).to eq("import")
      expect(item.import_source).to eq("cornerstone_workbook")
      # 75 * $20 + 5 * $30 + $25 bonus = $1500 + $150 + $25 = $1675.00
      expect(item.gross_pay).to eq(BigDecimal("1675.00"))
      expect(pay_period.status).to eq("calculated")

      portal_period = PayrollSubmissionPeriod.find_by!(company: company, start_date: pay_period.start_date, end_date: pay_period.end_date)
      expect(portal_period.pending_source_review?).to be(false)
      expect(portal_period.status_events.where(event: "import", payroll_submission_id: submission_id)).to exist
    end

    it "asks before replacing a row an earlier POS import saved, applies it only for the people staff confirmed, and shows each row's tips" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      employee_02 = create(:employee, company: company, first_name: "Employee", last_name: "02", pay_rate: 20.00)
      # Saved by an earlier Revel import on this run. That row tracks reviewed
      # hours, so the change-workbook rule alone would not ask to replace it.
      pos_item = create(:payroll_item, pay_period: pay_period, employee: employee_01, pay_rate: 20.00,
        hours_worked: 40, import_source: "mosa_revel", import_origin: "intake")
      expect(pos_item.tracks_reviewed_hours?).to be(true)

      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "45.50", "NO", "", "", "", "", "", "" ]
        csv << [ employee_02.id, "Employee 02", "30.00", "30.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(filled_csv, period: pay_period, name: "pos-run.xlsx"), no_changes: "true", changes: "[]" }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      rows = response.parsed_body.dig("preview", "matched").index_by { |row| row["employee_id"] }
      expect(rows.fetch(employee_01.id)).to include("overwrite_required" => true, "total_tips" => 45.5, "tips_already_paid" => false,
        "tip_treatment_source" => "row_override")
      expect(rows.fetch(employee_02.id)).to include("overwrite_required" => false, "total_tips" => 0.0)
      import_id = response.parsed_body.fetch("import_id")
      portal_source_id = response.parsed_body.dig("portal_source", "selection_id")

      # A stale review page that sends force_overwrite without overwrite_employee_ids tells staff to reload.
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import_id, portal_source_id: portal_source_id, force_overwrite: true }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to eq("This review page is out of date. Reload it and review the import again.")
      expect(pos_item.reload).to have_attributes(hours_worked: BigDecimal("40"), import_source: "mosa_revel")
      expect(pay_period.payroll_items.where(employee: employee_02)).not_to exist

      # Without the confirmation, with it for someone else, or with an explicit empty list, nothing is saved.
      [ {}, { force_overwrite: true, overwrite_employee_ids: [ employee_02.id ] }, { force_overwrite: true, overwrite_employee_ids: [] } ].each do |confirmation|
        post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
             params: { import_id: import_id, portal_source_id: portal_source_id, **confirmation }, as: :json
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body.dig("details", "row_errors").map { |error| error["employee_id"] }).to eq([ employee_01.id ])
        expect(pos_item.reload).to have_attributes(hours_worked: BigDecimal("40"), import_source: "mosa_revel")
        expect(pay_period.payroll_items.where(employee: employee_02)).not_to exist
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import_id, portal_source_id: portal_source_id, force_overwrite: true, overwrite_employee_ids: [ employee_01.id ] },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pos_item.reload).to have_attributes(hours_worked: BigDecimal("75"), overtime_hours: BigDecimal("5"),
        reported_tips: BigDecimal("45.50"), tips_paid_out: BigDecimal("0"), import_source: "cornerstone_workbook")
      expect(pay_period.payroll_items.find_by!(employee: employee_02).hours_worked).to eq(BigDecimal("60"))
    end

    it "takes reported overtime through upload, review and apply when a semimonthly client's profile uses a connected app" do
      company.update!(pay_frequency: "semimonthly")
      ClientOperatingProfile.create!(
        company: company, effective_on: Date.new(2026, 1, 1), version: 1, offering: "workforce_suite",
        hours_source: "connected_app", client_portal_enabled: true, employee_portal_enabled: false,
        options: { "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "aligned" } },
        reason: "Synthetic connected hours profile"
      )
      semi_period = create(:pay_period, company: company, company_workweek: workweek, start_date: Date.new(2026, 7, 1),
        end_date: Date.new(2026, 7, 15), pay_date: Date.new(2026, 7, 20), status: "draft")
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 7, 14))
      ref = "#{semi_period.start_date.iso8601}_#{semi_period.end_date.iso8601}"

      get "/api/v1/client/payroll_submission_periods/#{ref}/template", params: { file_format: "xlsx" }
      expect(response).to have_http_status(:ok)
      template = Roo::Excelx.new(StringIO.new(response.body))
      start = template.sheet(PayrollIntake::UniversalWorkbook::Template::START_SHEET)
      expect((1..start.last_row).map { |line| start.row(line).first(2) }).to include([ "Overtime mode", "source_reports" ])
      template.close

      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "", "", "80.00", "4.50", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(filled_csv, period: semi_period, name: "semimonthly.xlsx"), no_changes: "true", changes: "[]" }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([])
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{semi_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("preview", "matched").sole).to include("regular_hours" => 80.0, "overtime_hours" => 4.5)

      post "/api/v1/admin/pay_periods/#{semi_period.id}/apply_import",
           params: { import_id: response.parsed_body.fetch("import_id"), portal_source_id: response.parsed_body.dig("portal_source", "selection_id") },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(semi_period.payroll_items.find_by!(employee: employee_01)).to have_attributes(
        hours_worked: BigDecimal("80"), overtime_hours: BigDecimal("4.5"), import_source: "cornerstone_workbook"
      )
    end

    it "uses the saved portal period's schedule for template and upload until a pay run is linked" do
      original_schedule = create(:company_pay_schedule, company: company, effective_on: Date.new(2026, 1, 1), confirmed_by: staff)
      portal_period = PayrollSubmissionPeriod.create!(company: company, company_pay_schedule: original_schedule, source: "schedule",
        start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 15), pay_date: Date.new(2026, 7, 20))
      original_schedule.update!(ends_on: portal_period.start_date - 1)
      create(:company_pay_schedule, company: company, effective_on: portal_period.start_date, confirmed_by: staff,
        frequency: "biweekly", period_rule: "manual")
      expect(portal_period.reload.pay_period).to be_nil
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 7, 15))

      get "/api/v1/client/payroll_submission_periods/#{portal_period.ref}/template", params: { file_format: "xlsx" }
      expect(response).to have_http_status(:ok)
      template = Roo::Excelx.new(StringIO.new(response.body))
      begin
        start = template.sheet(PayrollIntake::UniversalWorkbook::Template::START_SHEET)
        expect((1..start.last_row).map { |line| start.row(line).first(2) }).to include([ "Overtime mode", "source_reports" ])
      ensure
        template.close
      end

      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "", "", "80.00", "4.50", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{portal_period.ref}/submissions", params: {
        payroll_workbook: portal_hours_upload(filled_csv, period: portal_period, name: "retained-schedule.xlsx"),
        no_changes: "true", changes: "[]"
      }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([])
    end

    it "catches a saved weekly_split setting on semimonthly and monthly clients before row validation for both portal uploads and staff preview" do
      schedules = [
        [ "semimonthly", Date.new(2026, 7, 1), Date.new(2026, 7, 15), Date.new(2026, 7, 20), Date.new(2026, 7, 14) ],
        [ "monthly", Date.new(2026, 7, 1), Date.new(2026, 7, 31), Date.new(2026, 8, 5), Date.new(2026, 7, 30) ]
      ]

      schedules.each do |frequency, start_date, end_date, pay_date, today|
        company.update!(
          pay_frequency: frequency,
          payroll_intake_settings: { "cornerstone_workbook" => { "overtime_mode" => "weekly_split" } }
        )
        period = create(:pay_period, company: company, company_workweek: workweek, start_date: start_date,
          end_date: end_date, pay_date: pay_date, status: "draft")
        allow(PayrollSubmissions::Catalog).to receive(:today).and_return(today)
        ref = "#{period.start_date.iso8601}_#{period.end_date.iso8601}"

        filled_csv = CSV.generate do |csv|
          csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
          csv << [ employee_01.id, "Employee 01", "", "", "80.00", "4.50", "", "", "", "", "", "", "", "", "", "" ]
        end
        upload = portal_hours_upload(filled_csv, period: period, name: "#{frequency}-weekly-split.xlsx")

        # Client portal upload: one plain-language error telling the client to contact Cornerstone,
        # never misleading row errors asking for the hidden Week 1/Week 2 columns.
        expect do
          post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
               params: { payroll_workbook: upload, no_changes: "true", changes: "[]" }
        end.not_to change(PayrollSubmission, :count)
        expect(response).to have_http_status(:unprocessable_entity), "#{frequency}: #{response.body}"
        problems = response.parsed_body.dig("details", "payroll_workbook")
        expect(problems).to eq([ PayrollSubmissions::WorkbookCheck::OVERTIME_SETTING_UNSUPPORTED ]), frequency
        expect(problems.join).not_to include("Week 1", "Fix these in your workbook")
        expect(stored_objects).to be_empty

        # Staff preview: refuses before row validation and tells staff what setting to change.
        stub_portal_user(Api::V1::Admin::PayrollIntakeImportsController, staff, company)
        expect do
          post "/api/v1/admin/pay_periods/#{period.id}/payroll_intake_imports/preview",
               params: { source_type: "cornerstone_workbook", files: [ portal_upload("#{frequency}.csv", filled_csv, csv_mime) ] }
        end.not_to change(PayrollIntakeSession, :count)
        expect(response).to have_http_status(:unprocessable_entity), "#{frequency}: #{response.body}"
        expect(response.parsed_body["error"]).to include(
          frequency, "weekly_split", "How this client runs", "Cornerstone payroll workbook", "Overtime calculation mode", "Source reports"
        )
        expect(response.parsed_body["error"]).not_to include("Row 2", "clear the saved override")

        # Direct adapter normalization also catches the incompatible setting before row validation.
        adapter = PayrollIntake::Adapters::CornerstoneWorkbook.new(pay_period: period, company: company)
        expect do
          adapter.normalize(extracted_rows: [ { row_number: 2, employee_id: employee_01.id, regular_hours: "80", overtime_hours: "4.5" } ])
        end.to raise_error(PayrollIntake::Adapters::CornerstoneWorkbook::IncompatibleOvertimeSettingError, /How this client runs/)
      end

      # An operating profile setting weekly_split for cornerstone_workbook points staff to How this client runs.
      company.update!(pay_frequency: "semimonthly", payroll_intake_settings: {})
      ClientOperatingProfile.create!(
        company: company, effective_on: Date.new(2026, 1, 1), version: 1, offering: "payroll_portals",
        hours_source: "intake_adapter", intake_adapter: "cornerstone_workbook",
        client_portal_enabled: true, employee_portal_enabled: false,
        options: { "overtime" => { "mode" => "weekly_split" } }, changed_by: staff, reason: "Synthetic override"
      )
      profile_period = create(:pay_period, company: company, company_workweek: workweek,
        start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 15), pay_date: Date.new(2026, 8, 20), status: "draft")
      csv = CSV.generate do |rows|
        rows << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        rows << [ employee_01.id, "Employee 01", "", "", "80.00", "2.00", "", "", "", "", "", "", "", "", "", "" ]
      end
      stub_portal_user(Api::V1::Admin::PayrollIntakeImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{profile_period.id}/payroll_intake_imports/preview",
           params: { source_type: "cornerstone_workbook", files: [ portal_upload("profile.csv", csv, csv_mime) ] }
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to include("How this client runs", "Overtime calculation mode", "Source reports")
      expect(response.parsed_body["error"]).not_to include("operating profile overtime mode")
    end

    it "lets a semimonthly hours-workbook client keep uploading after a baseline operating profile is created" do
      company.update!(pay_frequency: "semimonthly")
      semi_period = create(:pay_period, company: company, company_workweek: workweek, start_date: Date.new(2026, 7, 1),
        end_date: Date.new(2026, 7, 15), pay_date: Date.new(2026, 7, 20), status: "draft")
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 7, 14))
      ref = "#{semi_period.start_date.iso8601}_#{semi_period.end_date.iso8601}"

      # Creating a baseline profile via EmployeeAppSwitch::ProfileWriter seeds source_reports + warn_if_offset.
      company.with_lock do
        EmployeeAppSwitch::ProfileWriter.apply!(
          company: company, actor: staff, values: { "employee_portal_enabled" => false },
          reason: "Synthetic baseline check", today: Date.new(2026, 7, 14)
        )
      end
      baseline = company.client_operating_profiles.order(:version).first!
      expect(baseline.option_value("overtime.mode")).to eq("source_reports")
      expect(baseline.option_value("workweek.alignment")).to eq("warn_if_offset")

      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "", "", "80.00", "3.50", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(filled_csv, period: semi_period, name: "semimonthly-baseline.xlsx"), no_changes: "true", changes: "[]" }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([])
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{semi_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("preview", "matched").sole).to include("regular_hours" => 80.0, "overtime_hours" => 3.5)
    end

    it "replaces a row an earlier upload of this workbook saved without asking, as apply does" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      own_item = create(:payroll_item, pay_period: pay_period, employee: employee_01, pay_rate: 20.00,
        hours_worked: 40, import_source: "cornerstone_workbook", import_origin: "intake")
      expect(PayrollImport::ImportService.overwrite_required?(own_item)).to be(true)

      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(filled_csv, period: pay_period, name: "again.xlsx"), no_changes: "true", changes: "[]" }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("preview", "matched").sole).to include("employee_id" => employee_01.id, "overwrite_required" => false)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: response.parsed_body.fetch("import_id"), portal_source_id: response.parsed_body.dig("portal_source", "selection_id") }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(own_item.reload).to have_attributes(hours_worked: BigDecimal("75"), overtime_hours: BigDecimal("5"))
    end

    it "asks before a client change replaces a POS-imported row for someone absent from the workbook" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      employee_02 = create(:employee, company: company, first_name: "Employee", last_name: "02", pay_rate: 20.00)
      rate_02 = employee_02.employee_wage_rates.find_by(is_primary: true) ||
        employee_02.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)
      # Saved by an earlier Revel import, which tracks reviewed hours. The
      # client change reaches apply through the delegated client-change path.
      pos_item = create(:payroll_item, pay_period: pay_period, employee: employee_02, pay_rate: 20.00,
        hours_worked: 40, import_source: "mosa_revel", import_origin: "intake")
      expect(pos_item.tracks_reviewed_hours?).to be(true)

      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "40.00", "35.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(filled_csv, period: pay_period, name: "absent.xlsx"), no_changes: "false",
                     changes: with_shown_rates([ { kind: "extra_hours", employee_id: employee_02.id, employee_wage_rate_id: rate_02.id, hours: "2.00", workweek: 1 } ], end_date: pay_period.end_date).to_json }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      change = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(change).to include("employee_id" => employee_02.id, "overwrite_required" => true)
      original_package_id = response.parsed_body.dig("source_package", "package_id")
      import_id = response.parsed_body.fetch("import_id")
      portal_source_id = response.parsed_body.dig("portal_source", "selection_id")
      reviewed = { import_id: import_id, portal_source_id: portal_source_id, confirm_client_changes: true,
                   reviewed_changes: [ { change_index: 0, regular_hours: "2", overtime_hours: "0", preview_token: change.fetch("preview_token"), decision: "apply" } ] }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: reviewed.merge(force_overwrite: true), as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to eq("This review page is out of date. Reload it and review the import again.")
      expect(pos_item.reload).to have_attributes(hours_worked: BigDecimal("40"), import_source: "mosa_revel")

      [ {}, { force_overwrite: true, overwrite_employee_ids: [ employee_01.id ] } ].each do |confirmation|
        post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: reviewed.merge(confirmation), as: :json
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body.dig("details", "row_errors").map { |error| error["employee_id"] }).to eq([ employee_02.id ])
        expect(pos_item.reload).to have_attributes(hours_worked: BigDecimal("40"), import_source: "mosa_revel")
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: reviewed.merge(force_overwrite: true, overwrite_employee_ids: [ employee_02.id ]), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pos_item.reload.hours_worked).to eq(BigDecimal("42"))

      # On main, the client-only row had MoSa's import marker even when the
      # submission was a universal workbook. A new revision is the same adjustment.
      pos_item.update_columns(hours_source_key: nil)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: { payroll_workbook: portal_hours_upload(filled_csv, period: pay_period, name: "absent.xlsx"), no_changes: "false",
                     notes: "Revised extra hours", based_on_revision: "1",
                     changes: with_shown_rates([ { kind: "extra_hours", employee_id: employee_02.id, employee_wage_rate_id: rate_02.id, hours: "3.00", workweek: 1 } ], end_date: pay_period.end_date).to_json }
      expect(response).to have_http_status(:created), response.body
      revised_id = response.parsed_body.dig("data", "submissions", 0, "id")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: { submission_id: revised_id, offer_replacement: true, supersedes_package_id: original_package_id,
                     supersession_reason: "Updated client adjustment" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      revision = response.parsed_body
      change = revision.dig("client_change_prefill", "rows").sole
      expect(change).to include("employee_id" => employee_02.id, "overwrite_required" => false)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: revision.fetch("import_id"), portal_source_id: revision.dig("portal_source", "selection_id"),
                     confirm_client_changes: true,
                     reviewed_changes: [ { change_index: change.fetch("change_index"), regular_hours: "3", overtime_hours: "0",
                                           preview_token: change.fetch("preview_token"), decision: "apply" } ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pos_item.reload.hours_worked).to eq(BigDecimal("43"))
    end

    it "applies staff-approved client extra_hours (6.50h in week 2 @ $20/hr) on top of a portal universal workbook (75 reg / 5 OT + $25 bonus -> 80 reg / 6.5 OT = $1,820 gross)" do
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      primary_rate = employee_01.employee_wage_rates.find_by(is_primary: true) ||
        employee_01.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)

      filled_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "", "", "25.00", "", "", "", "", "" ]
      end
      upload = portal_hours_upload(filled_csv, period: pay_period, name: "portal-with-extra-hours.xlsx")

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: upload,
             no_changes: "false",
             changes: with_shown_rates([
               {
                 kind: "extra_hours",
                 employee_id: employee_01.id,
                 employee_wage_rate_id: primary_rate.id,
                 hours: "6.50",
                 workweek: 2
               }
             ], end_date: pay_period.end_date).to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: { submission_id: submission_id },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      prefill_rows = response.parsed_body.dig("client_change_prefill", "rows")
      expect(prefill_rows.sole).to include(
        "change_index" => 0,
        "kind" => "extra_hours",
        "employee_id" => employee_01.id,
        "hours" => "6.5",
        "workweek" => 2,
        "resulting_regular_hours" => "80.0",
        "resulting_overtime_hours" => "6.5",
        "gross_pay_delta" => "145.00"
      )

      import_id = response.parsed_body.fetch("import_id")
      portal_source_id = response.parsed_body.dig("portal_source", "selection_id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id,
             portal_source_id: portal_source_id,
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, hours: "6.50", workweek: 2, preview_token: prefill_rows.sole.fetch("preview_token"), decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee_01)
      # Workbook: Week 1 = 45, Week 2 = 35 -> 75.00 reg + 5.00 OT + $25 bonus = $1,675.00
      # Approved client change: +6.50 extra hours in week 2 -> Week 2 = 41.50 (+5.00 reg @ $20 + 1.50 OT @ $30 = +$145.00) -> $1,820.00 gross
      expect(item.hours_worked).to eq(BigDecimal("80.00"))
      expect(item.overtime_hours).to eq(BigDecimal("6.50"))
      expect(item.bonus).to eq(BigDecimal("25.00"))
      expect(item.gross_pay).to eq(BigDecimal("1820.00"))
      expect(item.custom_columns_data.dig("client_change_evidence", "applied_regular_hours")).to eq("80.0")
      expect(item.custom_columns_data.dig("client_change_evidence", "applied_overtime_hours")).to eq("6.5")
    end

    it "reviews and applies a client revision with the exact bytes of a superseded workbook" do
      submit_path = "/api/v1/client/payroll_submission_periods/#{pay_period.start_date}_#{pay_period.end_date}/submissions"
      review_path = "/api/v1/admin/pay_periods/#{pay_period.id}"
      staff_controller = Api::V1::Admin::PayrollImportsController
      stub_portal_user(staff_controller, staff, company)

      original, corrected = [ 40, 39 ].map do |hours|
        csv = CSV.generate do |rows|
          rows << PayrollIntake::UniversalWorkbook::Template::COLUMNS
          rows << [ employee_01.id, "Employee 01", hours, 35, *Array.new(12) ]
        end
        portal_hours_workbook(csv, company: company, start_date: pay_period.start_date,
          end_date: pay_period.end_date, pay_date: pay_period.pay_date)
      end

      previous_id = nil
      review = nil
      [ original, corrected, original ].each_with_index do |bytes, index|
        post submit_path, params: {
          payroll_workbook: portal_upload("hours.xlsx", bytes, xlsx_mime),
          no_changes: "true", changes: "[]", based_on_revision: index.positive? ? index : nil
        }.compact
        expect(response).to have_http_status(:created), response.body
        submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

        post "#{review_path}/preview_import", params: {
          submission_id: submission_id, offer_replacement: true,
          supersedes_package_id: previous_id, supersession_reason: previous_id && "Confirmed hours with client"
        }.compact, as: :json
        expect(response).to have_http_status(:ok), response.body
        review = response.parsed_body
        expect(review.dig("portal_source", "submission_id")).to eq(submission_id)
        expect(review.dig("source_package", "package_revision")).to eq(index + 1)
        previous_id = review.dig("source_package", "package_id")
      end

      post "#{review_path}/apply_import", params: {
        import_id: review.fetch("import_id"), portal_source_id: review.dig("portal_source", "selection_id")
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pay_period.payroll_items.find_by!(employee: employee_01).hours_worked).to eq(75)
    end

    it "clears withdrawn extra_hours client_change_evidence across rev 1 -> rev 2 -> rev 3 so omitting the employee in rev 3 succeeds" do
      employee_02 = create(:employee, company: company, first_name: "Employee", last_name: "02", pay_rate: 25.00)
      primary_rate = employee_01.employee_wage_rates.find_by(is_primary: true) ||
        employee_01.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"

      # Rev 1: workbook 45+35 (75 reg / 5 OT) + $25 bonus + 3.25 approved extra hours in week 2 @ $20 -> 78.25 reg / 5 OT, $1,740 gross
      rev1_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "", "", "25.00", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: portal_hours_upload(rev1_csv, period: pay_period, name: "rev1.xlsx"),
             no_changes: "false",
             changes: with_shown_rates([
               { kind: "extra_hours", employee_id: employee_01.id, employee_wage_rate_id: primary_rate.id, hours: "3.25", workweek: 2 }
             ], end_date: pay_period.end_date).to_json
           }
      expect(response).to have_http_status(:created), response.body
      rev1_id = response.parsed_body.dig("data", "submissions", 0, "id")

      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: rev1_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      rev1_package_id = response.parsed_body.dig("source_package", "package_id")
      rev1_token = response.parsed_body.dig("client_change_prefill", "rows", 0, "preview_token")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "3.25", workweek: 2, preview_token: rev1_token, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item1 = pay_period.reload.payroll_items.find_by!(employee: employee_01)
      expect(item1.hours_worked).to eq(BigDecimal("78.25"))
      expect(item1.gross_pay).to eq(BigDecimal("1740.00"))
      expect(item1.custom_columns_data.dig("client_change_evidence", "applied_regular_hours")).to eq("78.25")

      # Rev 2: withdraws extra hours and adds $1 bonus ($26 total) -> 75 reg, $1,676 gross, clears client_change_evidence
      rev2_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "", "", "26.00", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: portal_hours_upload(rev2_csv, period: pay_period, name: "rev2.xlsx"),
             based_on_revision: 1,
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      rev2_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: {
             submission_id: rev2_id,
             supersedes_package_id: rev1_package_id,
             supersession_reason: "Client withdrew extra hours and adjusted bonus"
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      rev2_package_id = response.parsed_body.dig("source_package", "package_id")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id")
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item1.reload
      expect(item1.hours_worked).to eq(BigDecimal("75.00"))
      expect(item1.bonus).to eq(BigDecimal("26.00"))
      expect(item1.gross_pay).to eq(BigDecimal("1676.00"))
      expect(item1.custom_columns_data["client_change_evidence"]).to be_nil

      # Rev 3: omits Employee 01 and includes Employee 02 -> applies 200 without false 422, saves Employee 02
      rev3_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_02.id, "Employee 02", "40.00", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: portal_hours_upload(rev3_csv, period: pay_period, name: "rev3.xlsx"),
             based_on_revision: 2,
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      rev3_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: {
             submission_id: rev3_id,
             supersedes_package_id: rev2_package_id,
             supersession_reason: "Client updated workbook roster"
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id")
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item1.reload
      expect(item1.hours_worked).to eq(BigDecimal("75.00"))
      expect(item1.gross_pay).to eq(BigDecimal("1676.00"))
      expect(item1.custom_columns_data["client_change_evidence"]).to be_nil

      item2 = pay_period.reload.payroll_items.find_by!(employee: employee_02)
      expect(item2.hours_worked).to eq(BigDecimal("80.00"))
      expect(item2.gross_pay).to eq(BigDecimal("2000.00"))
    end
  end

  describe "Concurrent open reviews across mosa_revel and direct cornerstone_workbook" do
    before do
      company.update!(payroll_intake_source_types: [ "mosa_revel", "cornerstone_workbook" ])
    end

    it "keeps an open MoSa review (73 reg / 2 OT) reachable via current_import after a direct universal workbook preview at revision 2" do
      mosa_session = PayrollIntakeSession.create!(
        company: company,
        pay_period: pay_period,
        created_by: staff,
        source_type: "mosa_revel",
        status: "previewed",
        import_hash: SecureRandom.hex(32),
        parser_version: "mosa_revel:v1",
        package_id: SecureRandom.uuid,
        package_revision: 1
      )
      PayrollIntakeRow.create!(
        payroll_intake_session: mosa_session,
        employee: employee_01,
        source_employee_name: "Employee 01",
        regular_hours: BigDecimal("73.00"),
        overtime_hours: BigDecimal("2.00"),
        reported_tips: BigDecimal("0.00"),
        tips_paid_out: BigDecimal("0.00"),
        source_payload: {
          "row_kind" => "matched",
          "preview_row" => {
            "employee_id" => employee_01.id,
            "employee_name" => "Employee 01",
            "match_status" => "matched",
            "regular_hours" => 73.0,
            "overtime_hours" => 2.0,
            "tips" => 0.0,
            "loan_deduction" => 0.0
          }
        },
        disposition: "pending"
      )
      mosa_import_record = PayrollImportRecord.create!(
        pay_period: pay_period,
        payroll_intake_session: mosa_session,
        status: "previewed",
        matched_data: [
          {
            "employee_id" => employee_01.id,
            "employee_name" => "Employee 01",
            "match_status" => "matched",
            "regular_hours" => 73.0,
            "overtime_hours" => 2.0,
            "tips" => 0.0,
            "loan_deduction" => 0.0
          }
        ],
        raw_data: { "tips_paid_out_from_tips" => false, "low_confidence_matches" => [] }
      )

      # Preview a direct universal workbook -> creates revision 2 session without a PayrollImportRecord
      stub_portal_user(Api::V1::Admin::PayrollIntakeImportsController, staff, company)
      workbook_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "40.00", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
      end
      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview",
           params: { source_type: "cornerstone_workbook", files: [ portal_upload("direct.csv", workbook_csv, csv_mime) ] }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("import", "package_revision")).to eq(2)

      # Reopening current_import must still return the open MoSa revision 1 review (not 404)
      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
      get "/api/v1/admin/pay_periods/#{pay_period.id}/current_import"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("import_id")).to eq(mosa_import_record.id)
      expect(response.parsed_body.dig("source_package", "package_revision")).to eq(1)
      expect(response.parsed_body.dig("preview", "matched").sole).to include(
        "employee_id" => employee_01.id,
        "regular_hours" => 73.0,
        "overtime_hours" => 2.0
      )
    end
  end

  describe "Merged apply path for reviewed-hours (mosa_revel) imports" do
    before do
      company.update!(payroll_intake_source_types: [ "mosa_revel" ])
      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
    end

    it "routes PayrollImportsController#apply through PayrollIntake::ApplyService#apply_reviewed_import!" do
      session = PayrollIntakeSession.create!(
        company: company,
        pay_period: pay_period,
        created_by: staff,
        source_type: "mosa_revel",
        status: "previewed",
        import_hash: SecureRandom.hex(32),
        parser_version: "mosa_revel:v1",
        package_id: SecureRandom.uuid,
        package_revision: 1
      )
      PayrollIntakeRow.create!(
        payroll_intake_session: session,
        employee: employee_01,
        source_employee_name: "Employee 01",
        regular_hours: BigDecimal("80.00"),
        overtime_hours: BigDecimal("0.00"),
        reported_tips: BigDecimal("0.00"),
        tips_paid_out: BigDecimal("0.00"),
        source_payload: { "row_kind" => "matched" },
        disposition: "included",
        dispositioned_at: Time.current,
        dispositioned_by: staff
      )
      import_record = PayrollImportRecord.create!(
        pay_period: pay_period,
        payroll_intake_session: session,
        status: "previewed",
        matched_data: [
          {
            "employee_id" => employee_01.id,
            "employee_name" => "Employee 01",
            "match_status" => "matched",
            "regular_hours" => 80.0,
            "overtime_hours" => 0.0,
            "tips" => 0.0,
            "loan_deduction" => 0.0
          }
        ],
        raw_data: {
          "tips_paid_out_from_tips" => false,
          "low_confidence_matches" => []
        }
      )

      verifier = instance_double(PayrollIntake::SourcePackageVerifier, verify!: true)
      allow(PayrollIntake::SourcePackageVerifier).to receive(:new).with(session: session).and_return(verifier)
      completeness = instance_double(
        PayrollIntake::SourceCompleteness,
        waivable_missing_roles: [],
        missing_required_roles: []
      )
      allow(PayrollIntake::SourceCompleteness).to receive(:new).and_return(completeness)
      expect_any_instance_of(PayrollIntake::ApplyService).to receive(:apply_reviewed_import!).and_call_original

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import_record.id },
           as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "success").length).to eq(1)
      item = pay_period.reload.payroll_items.find_by!(employee: employee_01)
      expect(item.hours_worked).to eq(BigDecimal("80.00"))
      expect(session.reload.status).to eq("applied")
    end

    it "rolls back all rows on mid-apply failure, keeps the session previewed, and succeeds on retry" do
      employee_02 = create(:employee, company: company, first_name: "Employee", last_name: "02", pay_rate: 22.00)
      session = PayrollIntakeSession.create!(
        company: company,
        pay_period: pay_period,
        created_by: staff,
        source_type: "mosa_revel",
        status: "previewed",
        import_hash: SecureRandom.hex(32),
        parser_version: "mosa_revel:v1",
        package_id: SecureRandom.uuid,
        package_revision: 1
      )
      [ employee_01, employee_02 ].each_with_index do |emp, idx|
        PayrollIntakeRow.create!(
          payroll_intake_session: session,
          employee: emp,
          position: idx,
          source_employee_name: emp.full_name,
          regular_hours: BigDecimal("80.00"),
          overtime_hours: BigDecimal("0.00"),
          reported_tips: BigDecimal("0.00"),
          tips_paid_out: BigDecimal("0.00"),
          source_payload: { "row_kind" => "matched" },
          disposition: "included",
          dispositioned_at: Time.current,
          dispositioned_by: staff
        )
      end
      import_record = PayrollImportRecord.create!(
        pay_period: pay_period,
        payroll_intake_session: session,
        status: "previewed",
        matched_data: [ employee_01, employee_02 ].map do |emp|
          {
            "employee_id" => emp.id,
            "employee_name" => emp.full_name,
            "match_status" => "matched",
            "regular_hours" => 80.0,
            "overtime_hours" => 0.0,
            "tips" => 0.0,
            "loan_deduction" => 0.0
          }
        end,
        raw_data: {
          "tips_paid_out_from_tips" => false,
          "low_confidence_matches" => []
        }
      )

      verifier = instance_double(PayrollIntake::SourcePackageVerifier, verify!: true)
      allow(PayrollIntake::SourcePackageVerifier).to receive(:new).with(session: session).and_return(verifier)
      completeness = instance_double(
        PayrollIntake::SourceCompleteness,
        waivable_missing_roles: [],
        missing_required_roles: []
      )
      allow(PayrollIntake::SourceCompleteness).to receive(:new).and_return(completeness)

      # Force the second employee's calculation to fail after the first saves
      fail_second = true
      allow_any_instance_of(PayrollItem).to receive(:calculate!).and_wrap_original do |original, *args, **options|
        if fail_second && original.receiver.employee_id == employee_02.id
          raise ArgumentError, "Simulated calculation failure for second employee"
        end

        original.call(*args, **options)
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import_record.id },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(pay_period.reload.payroll_items).to be_empty
      expect(session.reload.status).to eq("previewed")
      expect(import_record.reload.status).to eq("previewed")

      # Clear the failure and retry the exact same review
      fail_second = false
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import_record.id },
           as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "success").length).to eq(2)
      expect(pay_period.reload.payroll_items.pluck(:employee_id)).to contain_exactly(employee_01.id, employee_02.id)
      expect(session.reload.status).to eq("applied")
      expect(import_record.reload.status).to eq("applied")
    end

    it "rolls back portal selection.applied_at and client decisions on workbook row error, then succeeds on retry" do
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
      company.update!(payroll_intake_source_types: [ "cornerstone_workbook" ])
      employee_02 = create(:employee, company: company, first_name: "Employee", last_name: "02", pay_rate: 22.00)
      owner = create(
        :employee,
        company: company,
        first_name: "Owner",
        last_name: "03",
        employment_type: "salary",
        salary_type: "variable",
        pay_rate: 0
      )
      create(
        :payroll_item,
        pay_period: pay_period,
        employee: owner,
        employment_type: "salary",
        salary_override: BigDecimal("1500.00"),
        import_source: "mosa_revel",
        custom_columns_data: {
          "client_change_evidence" => { "kind" => "owner_pay", "submission_id" => 999_999, "reviewed_value" => "1500.00" },
          "period_pay_evidence" => { "source_type" => "client_submission" }
        }
      )
      # Existing manual row for employee_02 causes a row error when force_overwrite is false
      create(
        :payroll_item,
        pay_period: pay_period,
        employee: employee_02,
        employment_type: "hourly",
        pay_rate: BigDecimal("22.00"),
        hours_worked: BigDecimal("10.00"),
        import_source: nil
      )

      workbook_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "45.00", "35.00", "", "", "", "", "0.00", "NO", "25.00", "", "", "", "", "" ]
        csv << [ employee_02.id, "Employee 02", "40.00", "40.00", "", "", "", "", "0.00", "NO", "", "", "", "", "", "" ]
      end
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: portal_hours_upload(workbook_csv, period: pay_period, name: "portal-rollback.xlsx"),
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: { submission_id: submission_id },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      preview_body = response.parsed_body
      import_id = preview_body.fetch("import_id")
      selection_id = preview_body.dig("portal_source", "selection_id")
      owner_change = preview_body.dig("client_change_prefill", "rows").find { |row| row["employee_id"] == owner.id }
      expect(owner_change).to be_present

      selection = PayrollSubmissionImport.find(selection_id)
      import_record = PayrollImportRecord.find(import_id)
      session = import_record.payroll_intake_session

      # Verify decimal persistence in matched_data
      emp1_matched = import_record.matched_data.find { |row| row["employee_id"] == employee_01.id }
      expect(emp1_matched["bonus"]).to eq("25.0")
      expect(emp1_matched["tips"]).to eq("0.0")

      # Apply without force_overwrite: employee_02 triggers a row error after employee_01,
      # selection.applied_at, and the owner no_pay exclusion were written in the transaction.
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id,
             portal_source_id: selection_id,
             confirm_client_changes: true,
             reviewed_changes: [
               {
                 change_index: owner_change.fetch("change_index"),
                 decision: "no_pay",
                 reason: "Owner skipping draw this period"
               }
             ]
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body.dig("details", "row_errors").map { |err| err["employee_id"] }).to include(employee_02.id)
      expect(selection.reload.applied_at).to be_nil
      expect(pay_period.pay_period_excluded_employees.where(employee_id: owner.id)).to be_empty
      expect(pay_period.payroll_items.exists?(employee_id: owner.id)).to be(true)
      expect(pay_period.payroll_items.exists?(employee_id: employee_01.id)).to be(false)
      expect(session.reload.status).to eq("previewed")
      expect(import_record.reload.status).to eq("previewed")

      # Retry the exact same review with force_overwrite: true and the confirmed employee id
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id,
             portal_source_id: selection_id,
             force_overwrite: true,
             overwrite_employee_ids: [ employee_02.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               {
                 change_index: owner_change.fetch("change_index"),
                 decision: "no_pay",
                 reason: "Owner skipping draw this period"
               }
             ]
           },
           as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(selection.reload.applied_at).to be_present
      expect(pay_period.pay_period_excluded_employees.where(employee_id: owner.id)).to exist
      expect(pay_period.payroll_items.exists?(employee_id: owner.id)).to be(false)
      expect(pay_period.payroll_items.find_by!(employee_id: employee_01.id).hours_worked).to eq(BigDecimal("75.00"))
      expect(pay_period.payroll_items.find_by!(employee_id: employee_02.id).hours_worked).to eq(BigDecimal("80.00"))
      expect(session.reload.status).to eq("applied")
      expect(import_record.reload.status).to eq("applied")

      # Audit metadata reports retained verified source role ("cornerstone_workbook") rather than "supplemental_workbook"
      controller_probe = Api::V1::Admin::PayrollImportsController.new
      controller_probe.instance_variable_set(:@audit_import_record, import_record)
      expect(controller_probe.send(:audit_record_metadata, nil)[:source_files]).to eq([ "cornerstone_workbook" ])
    end

    it "scopes tip_treatment and rematch to source_type when a MoSa review and a newer portal workbook review are both current" do
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
      mosa_session = PayrollIntakeSession.create!(
        company: company,
        pay_period: pay_period,
        created_by: staff,
        source_type: "mosa_revel",
        status: "draft",
        import_hash: SecureRandom.hex(32),
        parser_version: "mosa_revel:v1",
        package_id: SecureRandom.uuid,
        package_revision: 1,
        warnings: [ { "code" => "legacy_mosa_workbook", "severity" => "warning", "message" => "Legacy MoSa workbook" } ],
        evidence_snapshot: { "preview" => { "pdf_count" => 0, "excel_count" => 1 } }
      )
      mosa_session.documents.create!(
        document_type: "other",
        source_role: "supplemental_workbook",
        filename: "legacy-tips.xlsx",
        content_type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        storage_reference: "test/mosa-legacy-tips-#{SecureRandom.hex(6)}.xlsx",
        byte_size: 12,
        sha256: Digest::SHA256.hexdigest("legacy-tips"),
        verification_status: "verified",
        verified_at: Time.current,
        position: 0,
        metadata: { "legacy_tip_format" => true }
      )
      mosa_session.update!(status: "previewed")
      mosa_record = PayrollImportRecord.create!(
        pay_period: pay_period,
        payroll_intake_session: mosa_session,
        status: "previewed",
        excel_filename: "legacy-tips.xlsx",
        matched_data: [],
        raw_data: { "tips_paid_out_from_tips" => false }
      )

      company.update!(payroll_intake_source_types: [ "cornerstone_workbook" ])
      workbook_csv = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee_01.id, "Employee 01", "40.00", "40.00", "", "", "", "", "15.00", "NO", "", "", "", "", "", "" ]
      end
      ref = "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}"
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: portal_hours_upload(workbook_csv, period: pay_period, name: "newer-portal.xlsx"),
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: { submission_id: submission_id },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("source_package", "source_type")).to eq("cornerstone_workbook")
      portal_import_id = response.parsed_body.fetch("import_id")
      portal_record = PayrollImportRecord.find(portal_import_id)
      portal_session = portal_record.payroll_intake_session
      company.update!(payroll_intake_source_types: [ "mosa_revel", "cornerstone_workbook" ])

      # Update tip_treatment on the MoSa review explicitly via source_type while the newer portal review is current
      post "/api/v1/admin/pay_periods/#{pay_period.id}/import_tip_treatment",
           params: {
             import_id: mosa_record.id,
             tips_paid_out_from_tips: true,
             source_type: "mosa_revel"
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("source_package", "source_type")).to eq("mosa_revel")
      expect(mosa_record.reload.raw_data["tips_paid_out_from_tips"]).to be(true)
      expect(portal_record.reload.raw_data["tips_paid_out_from_tips"]).not_to be(true)

      # Rematch the MoSa review explicitly via source_type without touching the portal review
      rematched_result = { session: mosa_session, duplicate: true }
      preview_double = instance_double(PayrollIntake::PreviewService, call: rematched_result)
      expect(PayrollIntake::PreviewService).to receive(:new).with(
        hash_including(pay_period: pay_period, source_type: "mosa_revel", carry_forward: true)
      ).and_return(preview_double)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/rematch_import",
           params: { source_type: "mosa_revel" },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("source_package", "source_type")).to eq("mosa_revel")
      expect(portal_session.reload.status).to eq("previewed")
      expect(portal_record.reload.status).to eq("previewed")
    end
  end
end
