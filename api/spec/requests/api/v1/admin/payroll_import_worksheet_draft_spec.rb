# frozen_string_literal: true

require "rails_helper"

RSpec.describe "B-06 worksheet drafts on a primary payroll file import", type: :request do
  let!(:company) { create(:company, payroll_intake_source_types: [ "mosa_revel" ], payroll_intake_settings: { "mosa_revel" => { "required_sources" => [] } }) }
  let!(:admin_user) { create(:user, company: company, organization: company.organization, role: "admin") }
  let!(:pay_period) { create(:pay_period, company: company, status: "draft") }
  let!(:imported) { create(:employee, company: company, first_name: "Avery", last_name: "Example") }
  let!(:untouched) { create(:employee, company: company, first_name: "Casey", last_name: "Fixture") }

  before do
    allow_any_instance_of(Api::V1::Admin::PayrollImportsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::PayrollImportsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(PayrollImport::ImportService).to receive(:apply!)
      .and_return(success: [ { employee_id: imported.id, name: imported.full_name } ], skipped: [], errors: [])
    create(:payroll_item, pay_period: pay_period, company: company, employee: imported)
  end

  def preview!(payroll_components: nil)
    session = create(:payroll_intake_session, company: company, pay_period: pay_period, source_type: "mosa_revel",
      source_label: PayrollIntake::Adapters::MosaRevel::SOURCE_LABEL, parser_version: PayrollIntake::Adapters::MosaRevel::PARSER_VERSION)
    row = create(:payroll_intake_row, payroll_intake_session: session, employee: imported, position: 0,
      source_employee_name: imported.full_name, regular_hours: 40, reported_tips: 25, tips_paid_out: 0,
      source_payload: { "row_kind" => "matched" })
    record = PayrollImportRecord.create!(pay_period: pay_period, payroll_intake_session: session, status: "previewed",
      raw_data: { tips_paid_out_from_tips: false, unmatched_excel_names: [], duplicate_employee_matches: [], low_confidence_matches: [] },
      unmatched_pdf_names: [], matched_data: [ { source_row_id: row.id, employee_id: imported.id, regular_hours: 40.0, total_tips: 25.0,
        payroll_components: payroll_components }.compact ])
    [ record, row ]
  end

  def apply(record, row, extra = {})
    post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
      params: { import_id: record.id, rates_shown: PayrollImport::LivePreviewRowState.rates_shown(record.payroll_intake_session, pay_period), rows: [ { id: row.id, disposition: "included" } ] }.merge(extra), as: :json
  end

  def draft = PayPeriodWorksheetDraft.find_by(pay_period_id: pay_period.id)

  it "keeps unrelated draft edits and clears overlapping ones only after a revision-checked confirmation" do
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 2, payload: {
      "employees" => { imported.id.to_s => { "tips" => { "amount" => 9, "pool" => "" }, "payroll_field_inputs" => { "7" => { "mode" => "default" } } },
                       untouched.id.to_s => { "bonus" => 40 } },
      "additional_employee_ids" => []
    })
    record, row = preview!

    apply(record, row)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "worksheet_draft_overlap", "current_lock_version" => 2)
    expect(response.parsed_body["overlapping"]).to eq([ { "employee_id" => imported.id, "fields" => [ "tips" ], "employee_name" => imported.full_name } ])
    expect(record.reload.status).to eq("previewed")

    apply(record, row, confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 2, expected_worksheet_revision: 0)
    expect(response).to have_http_status(:ok), response.body
    expect(draft.payload["employees"]).to eq(
      imported.id.to_s => { "payroll_field_inputs" => { "7" => { "mode" => "default" } } }, untouched.id.to_s => { "bonus" => 40 }
    )
    expect(draft.lock_version).to eq(3)
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end

  it "leaves a confirmed overlap in the draft when the row's saved hours were kept" do
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
    allow_any_instance_of(PayrollImport::ImportService).to receive(:apply!).and_return(success: [], errors: [],
      skipped: [ { employee_id: imported.id, name: imported.full_name, code: "kept_saved_hours" } ])
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 2,
      payload: { "employees" => { imported.id.to_s => { "tips" => { "amount" => 9, "pool" => "" } } }, "additional_employee_ids" => [] })
    record, row = preview!

    apply(record, row, confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 2, expected_worksheet_revision: 0)
    expect(response).to have_http_status(:ok), response.body
    expect(draft.payload["employees"]).to eq(imported.id.to_s => { "tips" => { "amount" => 9, "pool" => "" } })
    expect(draft.lock_version).to eq(2)
  end

  it "also treats payroll fields as overlapping when the imported row carries payroll components" do
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 2, payload: {
      "employees" => { imported.id.to_s => { "payroll_field_inputs" => { "7" => { "mode" => "default" } } } }, "additional_employee_ids" => []
    })
    record, row = preview!(payroll_components: [ { label: "Uniform", kind: "deduction", tax_treatment: "post_tax_deduction", category: "other", amount: 5 } ])

    apply(record, row)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["overlapping"]).to eq([ { "employee_id" => imported.id, "fields" => [ "payroll_field_inputs" ], "employee_name" => imported.full_name } ])
  end

  it "clears a stale draft without prompting while payroll.firm_ops is off" do
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 2,
      payload: { "employees" => { imported.id.to_s => { "tips" => { "amount" => 9 } } }, "additional_employee_ids" => [] })
    record, row = preview!

    apply(record, row, expected_draft_lock_version: 99, expected_worksheet_revision: 99)
    expect(response).to have_http_status(:ok), response.body
    expect(draft).to be_nil
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end
end
