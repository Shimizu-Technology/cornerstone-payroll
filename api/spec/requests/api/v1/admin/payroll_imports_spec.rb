# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayrollImports", type: :request do
  let!(:company) { create(:company, payroll_intake_source_types: [ "mosa_revel" ]) }
  let!(:admin_user) { create(:user, company: company, role: "admin") }
  let!(:pay_period) { create(:pay_period, company: company, status: "draft") }
  let!(:included_employee) { create(:employee, company: company, first_name: "Avery", last_name: "Example") }
  let!(:excluded_employee) { create(:employee, company: company, first_name: "Casey", last_name: "Fixture") }

  before do
    allow_any_instance_of(Api::V1::Admin::PayrollImportsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::PayrollImportsController).to receive(:current_company_id).and_return(company.id)
  end

  # What a review of these files would send back when applying.
  def rates_shown(record) = PayrollImport::LivePreviewRowState.rates_shown(record.payroll_intake_session, pay_period)

  describe "GET /api/v1/admin/pay_periods/:id/supplemental_template" do
    it "downloads the exact period template with stable employee IDs" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}/supplemental_template"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
      expect(response.headers.fetch("Content-Disposition")).to include("payroll-changes-#{pay_period.end_date.iso8601}.xlsx")

      file = Tempfile.new([ "downloaded-mosa-template", ".xlsx" ])
      file.binmode
      file.write(response.body)
      file.close
      workbook = Roo::Spreadsheet.open(file.path)
      expect(workbook.sheet(PayrollImport::MosaSupplementalTemplate::EMPLOYEE_CHANGES_SHEET).column(1)).to include(included_employee.id)
    ensure
      file&.unlink
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/preview_import" do
    it "retains and returns an integrity-verified Revel source package" do
      ApplicationRecord.connection.execute("ALTER TABLE payroll_imports DISABLE TRIGGER fill_payroll_imports_company_id")
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: pay_period.start_date.wday,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: pay_period.start_date,
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: admin_user,
        confirmed_at: Time.current,
        notes: "Confirmed for request test"
      )
      storage = Class.new do
        def initialize
          @objects = {}
        end

        def upload(key, data, content_type:)
          @objects[key] = { data: data, content_type: content_type }
        end

        def download_with_limit(key, max_bytes:)
          @objects.fetch(key).fetch(:data).byteslice(0, max_bytes)
        end

        def delete(key)
          @objects.delete(key)
        end
      end.new
      allow(R2StorageService).to receive(:new).and_return(storage)

      pdf_path = build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: 40, overtime_hours: 2, regular_pay: 9_999 } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      )
      workbook_file = Tempfile.new([ "mosa-changes", ".xlsx" ])
      workbook_file.binmode
      workbook_file.write(PayrollImport::MosaSupplementalTemplate.new(pay_period).generate)
      workbook_file.close

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: {
             pdf_file: Rack::Test::UploadedFile.new(pdf_path, "application/pdf", true, original_filename: "payroll_#{pay_period.start_date}_to_#{pay_period.end_date}.pdf"),
             excel_file: Rack::Test::UploadedFile.new(workbook_file.path, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
           }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("source_package")).to include(
        "package_revision" => 1,
        "verified_source_count" => 2,
        "source_count" => 2
      )
      expect(response.parsed_body.dig("preview", "matched")).to contain_exactly(include(
        "employee_id" => included_employee.id,
        "regular_hours" => 40.0,
        "overtime_hours" => 2.0,
        "pay_rate" => included_employee.pay_rate.to_f
      ))
      expect(PayrollImportRecord.last.company_id).to eq(company.id)
      expect(PayrollImportRecord.last.payroll_intake_session.documents.in_package_order.map(&:source_role)).to eq([ "revel_hours", "supplemental_workbook" ])
    ensure
      workbook_file&.unlink
    end

    it "previews MoSa's real Revel and template shape with a one-time loan ready to deduct" do
      pay_period.update!(start_date: Date.new(2026, 10, 19), end_date: Date.new(2026, 11, 1), pay_date: Date.new(2026, 11, 5))
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 9, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin_user, confirmed_at: Time.current, notes: "Sunday workweek; MoSa pay periods start Monday"
      )
      storage = Class.new do
        def initialize = @objects = {}
        def upload(key, data, content_type:) = @objects[key] = { data: data, content_type: content_type }
        def download_with_limit(key, max_bytes:) = @objects.fetch(key).fetch(:data).byteslice(0, max_bytes)
        def delete(key) = @objects.delete(key)
      end.new
      allow(R2StorageService).to receive(:new).and_return(storage)

      pdf_path = build_revel_pdf([ { name: "Example, Avery", regular_hours: 40, overtime_hours: 2, regular_pay: 9_999 } ])
      workbook_file = Tempfile.new([ "real-payroll-template", ".xlsx" ])
      package = Axlsx::Package.new
      [ [ "TIPS - BOH", "TIPS - BOH (KITCHEN)", 125.25 ], [ "LOANS (NO INSTALLMENTS)", "LOANS (Do NOT Enter Any Amounts with Installment Payments)", 50.00 ] ].each do |name, title, amount|
        package.workbook.add_worksheet(name: name) do |sheet|
          sheet.add_row([ title ])
          sheet.add_row([ "PAY PERIOD ENDING", nil, Date.new(2026, 10, 31) ])
          sheet.add_row([ "PAY DAY", nil, Date.new(2026, 11, 5) ])
          sheet.add_row([ nil, "Nickname", "Last Name", "First Name", "Dept", "ENTER AMOUNTS HERE" ])
          sheet.add_row([ 1, nil, "Example", "Avery", "Kitchen", amount ])
        end
      end
      package.serialize(workbook_file.path)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: {
             pdf_file: Rack::Test::UploadedFile.new(pdf_path, "application/pdf", true, original_filename: "payroll_2026-10-19_00-00_to_2026-11-01_23-59.pdf"),
             excel_file: Rack::Test::UploadedFile.new(workbook_file.path, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", true, original_filename: "REAL PAYROLL TEMPLATE.xlsx")
           }

      expect(response).to have_http_status(:ok), response.body
      preview = response.parsed_body.fetch("preview")
      expect(preview.fetch("source_warnings").map { |warning| warning["code"] })
        .to include("pay_period_workweek_offset", "workbook_period_end_differs")
      expect(preview.fetch("can_apply")).to be(true)
      expect(preview.fetch("matched")).to contain_exactly(include(
        "employee_id" => included_employee.id, "regular_hours" => 40.0, "overtime_hours" => 2.0,
        "total_tips" => 125.25, "loan_deduction" => 50.0
      ))
      expect(preview.fetch("source_rows").flat_map { |row| row["errors"] }).to be_empty

      import_record = PayrollImportRecord.find(response.parsed_body.fetch("import_id"))
      expect(import_record.matched_data).to contain_exactly(include("loan_deduction" => 50.0, "loan_reconciliation_errors" => []))
    ensure
      workbook_file&.unlink
    end

    it "persists the reviewed tip payout mode with the server preview" do
      source_package = create(
        :payroll_intake_session,
        company: company,
        pay_period: pay_period,
        source_type: "mosa_revel",
        source_label: PayrollIntake::Adapters::MosaRevel::SOURCE_LABEL,
        parser_version: PayrollIntake::Adapters::MosaRevel::PARSER_VERSION,
        evidence_snapshot: {
          "preview" => {
            "pdf_count" => 0,
            "excel_count" => 0,
            "duplicate_employee_matches" => [],
            "low_confidence_matches" => []
          }
        }
      )
      preview_service = instance_double(PayrollIntake::PreviewService, call: { session: source_package, duplicate: false })
      allow(PayrollIntake::PreviewService).to receive(:new).and_return(preview_service)

      Tempfile.create([ "hours", ".pdf" ]) do |file|
        upload = Rack::Test::UploadedFile.new(file.path, "application/pdf")
        post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
             params: { pdf_file: upload, tips_paid_out_from_tips: "true" }
      end

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("preview", "tips_paid_out_from_tips")).to be(true)
      expect(response.parsed_body.dig("source_package", "package_id")).to eq(source_package.package_id)
      expect(PayrollImportRecord.last.raw_data.fetch("tips_paid_out_from_tips")).to be(true)

      get "/api/v1/admin/pay_periods/#{pay_period.id}/current_import"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("import_id")).to eq(PayrollImportRecord.last.id)
      expect(response.parsed_body.dig("preview", "tips_paid_out_from_tips")).to be(true)
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/apply_import" do
    # These packages are built from rows alone, without retained files.
    before { company.update!(payroll_intake_settings: { "mosa_revel" => { "required_sources" => [] } }) }

    def create_preview!(raw_data: {}, unmatched_pdf_names: [])
      source_package = create(
        :payroll_intake_session,
        company: company,
        pay_period: pay_period,
        source_type: "mosa_revel",
        source_label: PayrollIntake::Adapters::MosaRevel::SOURCE_LABEL,
        parser_version: PayrollIntake::Adapters::MosaRevel::PARSER_VERSION
      )
      included_row = create(
        :payroll_intake_row,
        payroll_intake_session: source_package,
        employee: included_employee,
        position: 0,
        source_employee_name: included_employee.full_name,
        regular_hours: 40,
        reported_tips: 25,
        tips_paid_out: 25,
        source_payload: { "row_kind" => "matched" }
      )
      excluded_row = create(
        :payroll_intake_row,
        payroll_intake_session: source_package,
        employee: excluded_employee,
        position: 1,
        source_employee_name: excluded_employee.full_name,
        regular_hours: 10,
        reported_tips: 0,
        tips_paid_out: 0,
        source_payload: { "row_kind" => "matched" }
      )
      unmatched_names = unmatched_pdf_names + Array(raw_data[:unmatched_excel_names] || raw_data["unmatched_excel_names"])
      unmatched_names.each_with_index do |name, index|
        create(
          :payroll_intake_row,
          payroll_intake_session: source_package,
          employee: nil,
          position: index + 2,
          source_employee_name: name,
          source_payload: { "row_kind" => "unmatched_workbook" },
          validation_errors: [ { code: "unmatched_employee", message: "No employee match", severity: "error" } ]
        )
      end
      PayrollImportRecord.create!(
        pay_period: pay_period,
        payroll_intake_session: source_package,
        status: "previewed",
        raw_data: {
          tips_paid_out_from_tips: false,
          unmatched_excel_names: [],
          duplicate_employee_matches: [],
          low_confidence_matches: []
        }.merge(raw_data),
        unmatched_pdf_names: unmatched_pdf_names,
        matched_data: [
          { source_row_id: included_row.id, employee_id: included_employee.id, regular_hours: 40.0, total_tips: 25.0 },
          { source_row_id: excluded_row.id, employee_id: excluded_employee.id, regular_hours: 10.0, total_tips: 0.0 }
        ]
      )
    end

    it "accepts only a saved job ID from the retained review and leaves source hours authoritative" do
      primary = create(:employee_wage_rate, employee: included_employee, rate: 15.50)
      selected = create(:employee_wage_rate, employee: included_employee, rate: 16.50)
      import_record = create_preview!
      rows = import_record.matched_data
      rows.first.merge!("wage_rate_options" => [ { "id" => primary.id }, { "id" => selected.id } ], "selected_wage_rate_id" => primary.id)
      import_record.update!(matched_data: rows)
      [ included_employee, excluded_employee ].each do |employee|
        create(:payroll_item, pay_period: pay_period, company: company, employee: employee)
      end
      captured = nil
      allow_any_instance_of(PayrollImport::ImportService).to receive(:apply!) do |_service, **args|
        captured = args[:matched]
        { success: [], skipped: [], errors: [] }
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: {
        import_id: import_record.id, rates_shown: rates_shown(import_record), rows: reviewed_rows(import_record),
        wage_rate_choices: { included_employee.id.to_s => selected.id },
        matched: [ { employee_id: included_employee.id, regular_hours: 999, pay_rate: 999 } ]
      }

      expect(response).to have_http_status(:ok), response.body
      expect(captured.first).to include(selected_wage_rate_id: selected.id, regular_hours: 40.0)
    end

    it "rejects a job ID absent from that employee's retained preview" do
      import_record = create_preview!
      expect_any_instance_of(PayrollImport::ImportService).not_to receive(:apply!)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: {
        import_id: import_record.id, rates_shown: rates_shown(import_record), rows: reviewed_rows(import_record), wage_rate_choices: { included_employee.id.to_s => 999 }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Choose a job and rate")
    end

    def reviewed_rows(import, included_employee_ids: [ included_employee.id, excluded_employee.id ])
      import.payroll_intake_session.rows.in_order.map do |row|
        if included_employee_ids.include?(row.employee_id)
          { id: row.id, disposition: "included" }
        else
          {
            id: row.id,
            disposition: row.employee_id.present? ? "excluded" : "informational",
            disposition_reason: row.employee_id.present? ? "Excluded from this reviewed run." : "Source-only row; no payroll is due."
          }
        end
      end
    end

    it "refuses to apply until every Revel or workbook source row has an explicit outcome" do
      import = create_preview!(raw_data: { unmatched_excel_names: [ "Missing Worker" ] })

      expect(PayrollImport::ImportService).not_to receive(:new)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import.id, rates_shown: rates_shown(import),
             rows: reviewed_rows(import).select { |row| import.payroll_intake_session.rows.find(row.fetch(:id)).employee_id.present? }
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/Choose an outcome for Missing Worker/)
      expect(import.reload.status).to eq("previewed")
    end

    it "allows an unmatched source row to be documented as informational while matched payroll rows apply" do
      import = create_preview!(raw_data: { unmatched_excel_names: [ "Former Worker" ] })
      service = instance_double(PayrollImport::ImportService)
      matched_data = import.matched_data.map(&:deep_symbolize_keys)

      expect(PayrollImport::ImportService).to receive(:new).with(pay_period, actor: admin_user, hours_write: an_instance_of(HoursSources::Write), source: "mosa_revel").and_return(service)
      expect(service).to receive(:apply!).with(
        matched: matched_data,
        force_overwrite: false,
        tips_paid_out_from_tips: false,
        overwrite_employee_ids: []
      ).and_return(success: [], skipped: [], errors: [])
      [ included_employee, excluded_employee ].each do |employee|
        create(:payroll_item, pay_period: pay_period, company: company, employee: employee)
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import.id, rates_shown: rates_shown(import), rows: reviewed_rows(import) },
           as: :json

      expect(response).to have_http_status(:ok)
      unmatched_row = import.payroll_intake_session.rows.find_by!(source_employee_name: "Former Worker")
      expect(unmatched_row.reload).to have_attributes(
        disposition: "informational",
        disposition_reason: "Source-only row; no payroll is due.",
        status: "skipped",
        applied_payroll_item_id: nil
      )
    end

    it "blocks applying double-time extracted from a Revel PDF" do
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: pay_period.start_date.wday, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: pay_period.start_date, source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin_user, confirmed_at: Time.current, notes: "Confirmed for request test"
      )
      stored_files = {}
      storage = instance_double(R2StorageService)
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(storage).to receive(:upload) { |key, data, content_type:| stored_files[key] = data }
      allow(storage).to receive(:download_with_limit) { |key, max_bytes:| stored_files.fetch(key).byteslice(0, max_bytes) }
      allow(storage).to receive(:delete) { |key| stored_files.delete(key) }
      pdf_path = build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: 40, regular_pay: 600,
            doubletime_hours: BigDecimal("2.25"), doubletime_pay: BigDecimal("67.50") } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      )
      workbook = Tempfile.new([ "synthetic-payroll-changes", ".xlsx" ])
      workbook.binmode
      workbook.write(PayrollImport::MosaSupplementalTemplate.new(pay_period).generate)
      workbook.close

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: {
             pdf_file: Rack::Test::UploadedFile.new(pdf_path, "application/pdf", true, original_filename: "payroll_#{pay_period.start_date}_to_#{pay_period.end_date}.pdf"),
             excel_file: Rack::Test::UploadedFile.new(workbook.path, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
           }

      expect(response).to have_http_status(:ok), response.body
      preview = response.parsed_body.fetch("preview")
      expect(preview.fetch("can_apply")).to be(false)
      error = preview.fetch("source_rows").find { |row| row["employee_id"] == included_employee.id }.fetch("errors").sole
      expect(error).to include("code" => "doubletime_not_supported", "severity" => "error")
      expect(error.fetch("message")).to include("Revel shows 2.25 double-time hours", "Exclude this row",
        "enter this employee’s hours and double-time pay in the worksheet")

      import = PayrollImportRecord.find(response.parsed_body.fetch("import_id"))
      row = import.payroll_intake_session.rows.find_by!(employee: included_employee)
      expect(row.status).to eq("needs_review")
      expect(BigDecimal(row.source_payload.fetch("doubletime_hours").to_s)).to eq(BigDecimal("2.25"))
      expect(BigDecimal(row.source_payload.fetch("doubletime_pay").to_s)).to eq(BigDecimal("67.50"))

      expect(PayrollImport::ImportService).not_to receive(:new)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import.id, rates_shown: rates_shown(import), rows: reviewed_rows(import) },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include(error.fetch("message"))
      expect(import.reload.status).to eq("previewed")
      expect(pay_period.reload.payroll_items).to be_empty
    ensure
      workbook&.unlink
    end

    it "refuses to apply when a retained source no longer matches its fingerprint" do
      import = create_preview!
      import.payroll_intake_session.update!(status: "draft")
      import.payroll_intake_session.documents.create!(
        document_type: "pasted_text",
        source_role: "supporting_document",
        position: 0,
        text_content: "tampered",
        byte_size: "original".bytesize,
        sha256: Digest::SHA256.hexdigest("original"),
        verification_status: "verified",
        verified_at: Time.current
      )
      import.payroll_intake_session.update!(status: "previewed")

      expect(PayrollImport::ImportService).not_to receive(:new)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import.id, rates_shown: rates_shown(import), rows: reviewed_rows(import) },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/fingerprint/)
      expect(import.reload.status).to eq("previewed")
      expect(import.payroll_intake_session.documents.first.reload.verification_status).to eq("failed")
    end

    it "refuses to apply a MoSa preview after a corrected package supersedes it" do
      import = create_preview!
      source_package = import.payroll_intake_session
      source_package.mark_superseded!(actor: admin_user)
      create(
        :payroll_intake_session,
        company: company,
        pay_period: pay_period,
        source_type: "mosa_revel",
        source_label: PayrollIntake::Adapters::MosaRevel::SOURCE_LABEL,
        parser_version: PayrollIntake::Adapters::MosaRevel::PARSER_VERSION,
        package_revision: source_package.package_revision + 1,
        supersedes: source_package,
        supersession_reason: "MoSa sent corrected loan deductions."
      )

      expect(PayrollImport::ImportService).not_to receive(:new)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import.id, rates_shown: rates_shown(import), rows: reviewed_rows(import) },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("replaced by a corrected revision")
    end

    it "requires explicit confirmation of suggested name matches" do
      import = create_preview!(
        raw_data: {
          low_confidence_matches: [
            { source: "Revel hours", source_name: "Exmaple, Avery", employee_id: included_employee.id }
          ]
        }
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import.id, rates_shown: rates_shown(import), rows: reviewed_rows(import) },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/Review and confirm/)
      expect(response.parsed_body.dig("details", "low_confidence_matches")).to contain_exactly(
        include("source_name" => "Exmaple, Avery")
      )
      expect(import.reload.status).to eq("previewed")
    end

    it "applies the immutable server preview and only accepts browser-side exclusions" do
      import = create_preview!(
        raw_data: {
          low_confidence_matches: [
            { source: "Revel hours", source_name: "Exmaple, Avery", employee_id: included_employee.id }
          ]
        }
      )
      service = instance_double(PayrollImport::ImportService)

      expect(PayrollImport::ImportService).to receive(:new).with(pay_period, actor: admin_user, hours_write: an_instance_of(HoursSources::Write), source: "mosa_revel").and_return(service)
      expect(service).to receive(:apply!).with(
        matched: [
          {
            source_row_id: import.payroll_intake_session.rows.find_by!(employee: included_employee).id,
            employee_id: included_employee.id,
            regular_hours: 40.0,
            total_tips: 25.0
          }
        ],
        force_overwrite: false,
        tips_paid_out_from_tips: false,
        overwrite_employee_ids: []
      ).and_return(success: [], skipped: [], errors: [])
      create(:payroll_item, pay_period: pay_period, company: company, employee: included_employee)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import.id, rates_shown: rates_shown(import),
             rows: reviewed_rows(import, included_employee_ids: [ included_employee.id ]),
             acknowledge_low_confidence_matches: true,
             tips_paid_out_from_tips: true,
             matched: [
               { employee_id: included_employee.id, regular_hours: 9_999, total_tips: 9_999 }
             ]
           },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(import.reload.status).to eq("applied")
      expect(import.payroll_intake_session.reload).to have_attributes(
        status: "applied",
        reviewed_by: admin_user,
        applied_by: admin_user
      )
    end

    it "records a fully nonpay source package without creating payroll items" do
      import = create_preview!

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import.id, rates_shown: rates_shown(import),
             rows: reviewed_rows(import, included_employee_ids: [])
           },
           as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "success")).to eq([])
      expect(response.parsed_body.dig("results", "skipped").length).to eq(import.payroll_intake_session.rows.count)
      expect(import.reload.status).to eq("applied")
      expect(import.payroll_intake_session.reload.status).to eq("applied")
      expect(import.payroll_intake_session.rows.reload).to all(have_attributes(status: "skipped", disposition: "excluded"))
      expect(pay_period.payroll_items).to be_empty
    end

    it "uses the persisted tip payout mode even when apply submits a different value" do
      import = create_preview!(raw_data: { tips_paid_out_from_tips: true })
      service = instance_double(PayrollImport::ImportService)

      expect(PayrollImport::ImportService).to receive(:new).with(pay_period, actor: admin_user, hours_write: an_instance_of(HoursSources::Write), source: "mosa_revel").and_return(service)
      expect(service).to receive(:apply!).with(
        matched: import.matched_data.map(&:deep_symbolize_keys),
        force_overwrite: false,
        tips_paid_out_from_tips: true,
        overwrite_employee_ids: []
      ).and_return(success: [], skipped: [], errors: [])
      create(:payroll_item, pay_period: pay_period, company: company, employee: included_employee)
      create(:payroll_item, pay_period: pay_period, company: company, employee: excluded_employee)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import.id, rates_shown: rates_shown(import), rows: reviewed_rows(import), tips_paid_out_from_tips: false },
           as: :json

      expect(response).to have_http_status(:ok)
    end

    it "rolls back every payroll item when any imported row fails" do
      import = create_preview!
      service = instance_double(PayrollImport::ImportService)
      allow(PayrollImport::ImportService).to receive(:new).with(pay_period, actor: admin_user, hours_write: an_instance_of(HoursSources::Write), source: "mosa_revel").and_return(service)
      allow(service).to receive(:apply!) do
        PayrollItem.create!(
          pay_period: pay_period,
          employee: included_employee,
          employment_type: included_employee.employment_type,
          pay_rate: included_employee.pay_rate,
          hours_worked: 40,
          import_source: "mosa_revel"
        )
        {
          success: [ { employee_id: included_employee.id, name: included_employee.full_name } ],
          skipped: [],
          errors: [ { employee_id: excluded_employee.id, name: excluded_employee.full_name, error: "Invalid loan setup" } ]
        }
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import.id, rates_shown: rates_shown(import), rows: reviewed_rows(import) },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/Nothing was imported/)
      expect(pay_period.payroll_items.reload).to be_empty
      expect(import.reload).to have_attributes(status: "previewed", validation_errors: [ "Invalid loan setup" ])
      expect(import.payroll_intake_session.reload.status).to eq("previewed")
    end
  end

  describe "preserving tips.default = already_paid_out across rematch and remove_source" do
    let(:storage) do
      Class.new do
        def initialize
          @objects = {}
        end

        def upload(key, data, content_type:)
          @objects[key] = { data: data, content_type: content_type }
        end

        def download_with_limit(key, max_bytes:)
          @objects.fetch(key).fetch(:data).byteslice(0, max_bytes)
        end

        def delete(key)
          @objects.delete(key)
        end
      end.new
    end

    def build_tips_workbook(rows:)
      layout = YAML.safe_load_file(Rails.root.join("config/payroll_intake/mosa_revel.yml")).dig("workbook", "generated")
      package = Axlsx::Package.new
      package.workbook.add_worksheet(name: "START HERE") do |sheet|
        sheet.add_row([ "Cornerstone payroll change-only workbook" ])
        sheet.add_row([ "Synthetic intake fixture" ])
        sheet.add_row([])
        layout.dig("earlier_start_here", "merged_ranges").each { |range| sheet.merge_cells(range) }
        values = [
          "cornerstone-mosa-supplemental/v2", company.id, company.name, pay_period.start_date, pay_period.end_date, pay_period.pay_date,
          1, nil, nil, nil, nil, "NO", "I confirm these payroll changes are complete and accurate."
        ]
        layout.dig("earlier_start_here", "metadata_labels").zip(values).each { |row| sheet.add_row(row) }
      end
      layout.fetch("sheets").each do |name, definition|
        package.workbook.add_worksheet(name: name) do |sheet|
          sheet.add_row(definition.fetch("columns"))
          if name == "EMPLOYEE CHANGES"
            rows.each { |entry| sheet.add_row(entry) }
          end
        end
      end
      file = Tempfile.new([ "mosa-already-paid-tips", ".xlsx" ])
      file.binmode
      package.serialize(file.path)
      file
    end

    it "keeps tips_paid_out_from_tips true across rematch, remove_source, and apply while honoring explicit row elections" do
      company.update!(payroll_intake_settings: {
        "mosa_revel" => { "tips_default" => "already_paid_out", "required_sources" => [ "supplemental_workbook" ] }
      })
      config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: pay_period.pay_date.year)
      create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: pay_period.start_date.wday,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: pay_period.start_date - 7,
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: admin_user,
        confirmed_at: Time.current,
        notes: "Confirmed"
      )
      allow(R2StorageService).to receive(:new).and_return(storage)

      pdf_path = build_revel_pdf(
        [
          { name: "Example, Avery", regular_hours: 40, overtime_hours: 0, regular_pay: 600 },
          { name: "Fixture, Casey", regular_hours: 40, overtime_hours: 0, regular_pay: 600 }
        ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      )
      workbook_file = build_tips_workbook(rows: [
        [ included_employee.id, included_employee.full_name, "Kitchen", 30.00, 15.00, nil, "Tips report", nil ],
        [ excluded_employee.id, excluded_employee.full_name, "Front", 20.00, 10.00, "NO", "Tips report", nil ]
      ])

      # Initial upload omits tips_paid_out_from_tips so it inherits company default (already_paid_out -> true).
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: {
             pdf_file: Rack::Test::UploadedFile.new(pdf_path, "application/pdf", true, original_filename: "revel.pdf"),
             excel_file: Rack::Test::UploadedFile.new(workbook_file.path, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", true, original_filename: "changes.xlsx")
           }
      expect(response).to have_http_status(:ok), response.body
      initial_record = PayrollImportRecord.find(response.parsed_body.fetch("import_id"))
      expect(initial_record.raw_data["tips_paid_out_from_tips"]).to be(true)

      # Trigger a rematch that creates a new version (after updating the roster so rematch supersedes).
      create(:employee, company: company, first_name: "Jordan", last_name: "Added")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/rematch_import",
           params: { reason: "Updated employee roster" },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      rematched_record = PayrollImportRecord.find(response.parsed_body.fetch("import_id"))
      expect(rematched_record.id).not_to eq(initial_record.id)
      expect(rematched_record.raw_data["tips_paid_out_from_tips"]).to be(true)

      # Remove revel_hours so a third version is created keeping the workbook.
      post "/api/v1/admin/pay_periods/#{pay_period.id}/remove_import_source",
           params: { source_role: "revel_hours", reason: "Wrong PDF uploaded" },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      removed_record = PayrollImportRecord.find(response.parsed_body.fetch("import_id"))
      expect(removed_record.id).not_to eq(rematched_record.id)
      expect(removed_record.raw_data["tips_paid_out_from_tips"]).to be(true)

      # Seed existing mosa_revel payroll items with 40 regular hours so applying the
      # workbook-only review after removing revel_hours has cash wages to cover tip taxes.
      [ included_employee, excluded_employee ].each do |emp|
        create(
          :payroll_item,
          pay_period: pay_period,
          employee: emp,
          employment_type: emp.employment_type,
          pay_rate: emp.pay_rate,
          hours_worked: 40,
          import_source: "mosa_revel"
        )
      end

      # Apply the new version after remove_source: row without election stays already paid; explicit NO stays paid in check.
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: removed_record.id, rates_shown: rates_shown(removed_record) },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      default_item = pay_period.payroll_items.find_by!(employee: included_employee)
      explicit_no_item = pay_period.payroll_items.find_by!(employee: excluded_employee)
      expect(default_item.reported_tips).to eq(BigDecimal("45.00"))
      expect(default_item.tips_paid_out).to eq(BigDecimal("45.00"))
      expect(explicit_no_item.reported_tips).to eq(BigDecimal("30.00"))
      expect(explicit_no_item.tips_paid_out).to eq(BigDecimal("0.00"))
    ensure
      workbook_file&.close!
    end

    it "rejects unknown or non-reviewed-hours source_type parameters with 422 on preview_import" do
      company.update!(payroll_intake_source_types: %w[mosa_revel spike_email])
      pdf_path = build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: 40, overtime_hours: 0, regular_pay: 600 } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      )

      %w[unknown_source spike_email].each do |invalid_source|
        post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
             params: {
               source_type: invalid_source,
               pdf_file: Rack::Test::UploadedFile.new(pdf_path, "application/pdf", true, original_filename: "revel.pdf")
             }
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body.fetch("error")).to include(invalid_source)
      end
    end
  end

  describe "reviewed-hours source_type routing" do
    it "routes an enabled non-MoSa reviewed-hours source_type to PreviewService and retains it through apply" do
      custom_adapter = Class.new(PayrollIntake::Adapters::MosaRevel) do
        define_singleton_method(:descriptor) do
          @descriptor ||= PayrollIntake::Descriptor.new(
            key: "custom_reviewed_hours",
            label: "Custom Reviewed Hours",
            source_label: "Custom Reviewed Hours PDF",
            parser_version: "custom_reviewed_hours:v1",
            adapter_class: self,
            extraction: "deterministic",
            accepts_pasted_text: false,
            tracks_reviewed_hours: true,
            employee_match: "name_fuzzy",
            idempotency: "files_period_roster_loans_and_workweek",
            reports_overtime: true,
            tips_default: "paid_in_check",
            overtime_mode: "source_reports",
            workweek_alignment: "warn_if_offset",
            files: [
              {
                role: "revel_hours",
                label: "Custom hours PDF",
                hint: "Upload the custom reviewed hours PDF.",
                accept: [ ".pdf" ],
                content_type: "application/pdf",
                max: 1,
                required_by_default: true,
                portal_role: "custom_hours",
                provides: %w[regular_hours overtime_hours]
              }
            ],
            portal: { submittable: true, role_map: { "custom_hours" => "revel_hours" } }
          )
        end

        def initialize(pay_period:, company:)
          @pay_period = pay_period
          @company = company
          @effective_settings = PayrollIntake::EffectiveSettings.for(
            company: company,
            pay_period: pay_period,
            source_type: self.class.descriptor.key
          )
        end
      end

      PayrollIntake::Registry.register(custom_adapter)
      company.update!(payroll_intake_source_types: [ "custom_reviewed_hours" ])
      config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: pay_period.pay_date.year)
      create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: pay_period.start_date.wday,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: pay_period.start_date,
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: admin_user,
        confirmed_at: Time.current,
        notes: "Confirmed for custom reviewed-hours request test"
      )
      storage = Class.new do
        def initialize = @objects = {}
        def upload(key, data, content_type:) = @objects[key] = { data: data, content_type: content_type }
        def download_with_limit(key, max_bytes:) = @objects.fetch(key).fetch(:data).byteslice(0, max_bytes)
        def delete(key) = @objects.delete(key)
      end.new
      allow(R2StorageService).to receive(:new).and_return(storage)

      pdf_path = build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: 40, overtime_hours: 2, regular_pay: 9_999 } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      )

      expect(PayrollIntake::PreviewService).to receive(:new)
        .with(hash_including(pay_period: pay_period, source_type: "custom_reviewed_hours"))
        .and_call_original

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import",
           params: {
             source_type: "custom_reviewed_hours",
             pdf_file: Rack::Test::UploadedFile.new(
               pdf_path,
               "application/pdf",
               true,
               original_filename: "payroll_#{pay_period.start_date}_to_#{pay_period.end_date}.pdf"
             )
           }

      expect(response).to have_http_status(:ok), response.body
      import_record = PayrollImportRecord.find(response.parsed_body.fetch("import_id"))
      source_package = import_record.payroll_intake_session
      expect(source_package.source_type).to eq("custom_reviewed_hours")
      expect(source_package.parser_version).to eq("custom_reviewed_hours:v1")
      expect(import_record.import_origin["adapter_key"]).to eq("custom_reviewed_hours")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: { import_id: import_record.id, rates_shown: rates_shown(import_record) },
           as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(source_package.reload.status).to eq("applied")
      expect(source_package.source_type).to eq("custom_reviewed_hours")
      expect(import_record.reload.status).to eq("applied")
      expect(import_record.import_origin["adapter_key"]).to eq("custom_reviewed_hours")

      applied_item = pay_period.payroll_items.find_by!(employee: included_employee)
      expect(applied_item.hours_worked).to eq(BigDecimal("40"))
      expect(applied_item.overtime_hours).to eq(BigDecimal("2"))
    ensure
      PayrollIntake::Registry.reset!
    end
  end
end
