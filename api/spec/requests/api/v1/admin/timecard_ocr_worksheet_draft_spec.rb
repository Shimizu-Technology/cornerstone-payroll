# frozen_string_literal: true

require "rails_helper"

RSpec.describe "B-06 worksheet drafts on an OCR timecard apply", type: :request do
  let!(:company) { create(:company) }
  let!(:admin_user) { create(:user, company: company, organization: company.organization, role: "admin") }
  let!(:pay_period) { create(:pay_period, company: company, status: "draft") }
  let!(:employee) { create(:employee, :hourly, company: company, pay_rate: 20) }
  let!(:other) { create(:employee, :hourly, company: company, pay_rate: 20) }
  let!(:timecard) do
    Timecard.create!(company: company, pay_period: pay_period, employee_name: employee.full_name, ocr_status: "reviewed",
      reviewed_by_name: "Admin", reviewed_at: Time.current, period_start: pay_period.start_date, period_end: pay_period.end_date)
  end

  before do
    allow_any_instance_of(Api::V1::Admin::TimecardsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::TimecardsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }
    PunchEntry.create!(timecard: timecard, card_day: 1, date: pay_period.start_date, clock_in: "08:00", clock_out: "13:00",
      confidence: 0.95, review_state: "approved", reviewed_by_name: "Admin")
  end

  def apply!(extra = {})
    post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll", params: { pay_period_id: pay_period.id, employee_id: employee.id }.merge(extra), as: :json
  end

  def draft!
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 2, payload: {
      "employees" => { employee.id.to_s => { "hours" => { "regular" => 9 }, "bonus" => 5 }, other.id.to_s => { "bonus" => 40 } },
      "additional_employee_ids" => []
    })
  end

  def draft = PayPeriodWorksheetDraft.find_by(pay_period_id: pay_period.id)

  it "waits for a raise on the client's files, from a timecard and from a list of hours" do
    [ :current_user, :current_company_id ].zip([ admin_user, company.id ]).each do |name, value|
      allow_any_instance_of(Api::V1::Admin::TimecardImportsController).to receive(name).and_return(value)
    end
    files = client_asks_for_raise!(pay_period, employee, sender: create(:user, company: company, role: "client"))
    list = -> { post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_timecard_import", params: { pay_period_id: pay_period.id, mappings: [ { employee_id: other.id, regular_hours: 40 } ] }, as: :json }
    [ -> { apply! }, list ].each do |import|
      import.call
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to include(PayrollSubmissionHelpers::RAISE_STILL_WAITING, employee.full_name)
    end
    expect(pay_period.payroll_items).to be_empty

    decline_client_raise!(files, actor: admin_user)
    [ -> { apply! }, list ].each { |import| import.call.then { expect(response).to have_http_status(:ok), response.body } }
    expect(pay_period.payroll_items.order(:employee_id).map(&:hours_worked)).to eq([ 5, 40 ])
  end

  it "leaves reviewed punches and payroll untouched until their high total is confirmed" do
    # Reviewed punch hours are the only input to the payroll write.
    allow_any_instance_of(PunchEntry).to receive(:calculated_hours).and_return(170)
    expect { apply! }.not_to change(PayrollItem, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("code" => "high_hours_confirmation_required",
      "error" => include(employee.full_name, "170 hours"))
    expect(timecard.reload.applied_payroll_item_id).to be_nil

    confirmation = response.parsed_body.dig("high_hours_question", "hours")
    apply!(high_hours_confirmations: { employee.id.to_s => confirmation })
    expect(response).to have_http_status(:ok), response.body
    expect(timecard.reload.applied_payroll_item.hours_worked).to eq(170)
  end

  describe "replacing a saved source" do
    let!(:item) { create(:payroll_item, pay_period: pay_period, company: company, employee: employee,
      hours_worked: 180, overtime_hours: 0, hours_source_key: "manual") }

    def replace_choice
      apply!
      expect(response).to have_http_status(:conflict), response.body
      { hours_source_choices: { employee.id.to_s => { choice: "replace",
        token: response.parsed_body.fetch("hours_source_conflict").fetch("token") } } }
    end

    it "leaves the audit and both rows unchanged when replacement hours are impossible" do
      allow_any_instance_of(PunchEntry).to receive(:calculated_hours).and_return(400)
      choice = replace_choice
      state = -> { [ item.reload.attributes, timecard.reload.attributes, AuditLog.where(action: "payroll_hours.choose_source").count ] }

      expect { apply!(choice) }.not_to change(&state)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("400 hours is too many")
    end

    it "replaces 180 hours with 175 without asking for a high-hours confirmation" do
      allow_any_instance_of(PunchEntry).to receive(:calculated_hours).and_return(175)
      choice = replace_choice

      expect { apply!(choice) }.to change { AuditLog.where(action: "payroll_hours.choose_source").count }.by(1)
      expect(response).to have_http_status(:ok), response.body
      expect(item.reload).to have_attributes(hours_worked: 175, hours_source_key: "timecard_ocr")
      expect(timecard.reload.applied_payroll_item_id).to eq(item.id)
    end
  end

  it "asks about both high-hour CSV rows in turn and writes neither before both are confirmed" do
    allow_any_instance_of(Api::V1::Admin::TimecardImportsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::TimecardImportsController).to receive(:current_company_id).and_return(company.id)
    path = "/api/v1/admin/pay_periods/#{pay_period.id}/apply_timecard_import"
    payload = { pay_period_id: pay_period.id, mappings: [ { employee_id: other.id, regular_hours: 171 },
                            { employee_id: employee.id, regular_hours: 169 },
                            { employee_id: employee.id, regular_hours: 164, overtime_hours: 6 } ] }
    confirmations = {}
    [ [ other, 171 ], [ employee, 170 ] ].each do |worker, hours|
      expect {
        post path, params: payload.merge(high_hours_confirmations: confirmations), as: :json
      }.not_to change(PayrollItem, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "high_hours_confirmation_required",
        "error" => include(worker.full_name, "#{hours} hours"))
      confirmations[worker.id.to_s] = response.parsed_body.dig("high_hours_question", "hours")
    end

    post path, params: payload.merge(high_hours_confirmations: confirmations), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.count).to eq(2)
    expect(pay_period.payroll_items.find_by!(employee: other)).to have_attributes(hours_worked: 171)
    expect(pay_period.payroll_items.find_by!(employee: employee)).to have_attributes(hours_worked: 164, overtime_hours: 6)
  end

  it "prompts before replacing draft hours and keeps unrelated draft edits when payroll.firm_ops is on" do
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
    draft!

    apply!
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "worksheet_draft_overlap", "current_lock_version" => 2)
    expect(response.parsed_body["overlapping"]).to eq([ { "employee_id" => employee.id, "fields" => [ "hours" ], "employee_name" => employee.full_name } ])
    expect(timecard.reload.applied_payroll_item_id).to be_nil
    expect(pay_period.payroll_items).to be_empty

    apply!(confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 2, expected_worksheet_revision: 0)
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.find_by!(employee_id: employee.id).hours_worked).to eq(5)
    expect(draft.payload["employees"]).to eq(employee.id.to_s => { "bonus" => 5 }, other.id.to_s => { "bonus" => 40 })
    expect(draft.lock_version).to eq(3)
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end

  it "applies without a draft prompt or block, and clears the stale draft, when payroll.firm_ops is off" do
    draft!

    apply!(expected_draft_lock_version: 99, expected_worksheet_revision: 99)
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.find_by!(employee_id: employee.id).hours_worked).to eq(5)
    expect(draft).to be_nil
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end
end
