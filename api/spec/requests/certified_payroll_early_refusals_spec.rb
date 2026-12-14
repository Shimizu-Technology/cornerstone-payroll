# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §5.6: the early, friendly
# refusals, through the real endpoints. FinalGate and the marker stay the
# safety net; these only make the message clear where the mistake happens.
RSpec.describe "Certified payroll early refusals (CP-1.3a §5.6)", type: :request do
  include EmployeeLinkHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin).tap { |user| user.update!(clerk_id: "user_certified_refusals") } }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }

  def headers = bearer(admin.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)

  before do
    open_certified_switch!(company, admin)
    certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] })
  end

  it "refuses a run date change that strands certified hours with 422 and the F2 message (D1)" do
    patch "/api/v1/admin/pay_periods/#{run.id}", params: { pay_period: { start_date: "2026-06-09", end_date: "2026-06-15" } }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Certified hours on June 8, 2026 fall outside the new dates. Keep the original dates or move those hours first.")
    expect(run.reload.start_date).to eq(Date.new(2026, 6, 7))
  end

  it "answers 422 with the message for resolver and calculation refusals on recalculate, and for changed marked hours on update (B3)" do
    item = certified_calculate!(run, worker)
    CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter)).destroy!
    post "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}/recalculate", headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["errors"].first).to start_with("Joaquin Cruz, June 8, 2026, Carpenter (Form Work Only): Missing rate")

    patch "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}", params: { payroll_item: { hours_worked: 38 } }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("come from certified hours")
    expect(item.reload.hours_worked.to_d).to eq(40)
  end

  it "reports a resolver refusal as that employee's error in run_payroll's results and invalidates the run" do
    CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter)).destroy!
    post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ] }, headers: headers, as: :json
    errors = response.parsed_body.dig("results", "errors")
    expect(errors.to_s).to include("Missing rate for CARP")
    expect(run.reload).to be_draft
  end

  describe "B3: each save path refuses changed marked hours" do
    let!(:item) { certified_calculate!(run, worker) }

    it "run_payroll refuses a different worksheet value on a marked paycheck, and refuses ordinary pay once entries are gone" do
      # Review round 1 (GPT 6): refused before calculating, never overwritten under the calculator's permission.
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ], hours: { worker.id.to_s => { regular: 30 } } },
        headers: headers, as: :json
      expect(response.parsed_body.dig("results", "errors").to_s).to include("Regular hours for Joaquin Cruz come from certified hours")
      expect(item.reload.hours_worked.to_d).to eq(40)
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ], hours: { worker.id.to_s => { regular: 40 } } },
        headers: headers, as: :json
      expect(response.parsed_body.dig("results", "errors")).to be_blank

      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ], hours: { worker.id.to_s => { regular: 40 } } },
        headers: headers, as: :json
      expect(response.parsed_body.dig("results", "errors").to_s).to include("Reset certified pay for Joaquin Cruz")
      expect(item.reload.certified_calculated_at).to be_present
    end

    it "recalculate refuses ordinary pay on a marked paycheck with 422" do
      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}/recalculate", headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["errors"].first).to include("Reset certified pay for Joaquin Cruz")
    end

    it "create refuses a first certified paycheck whose worksheet hours disagree with the certified total" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      certified_entries!(run.reload, other, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items", params: { employee_id: other.id, auto_calculate: true, payroll_item: { hours_worked: 5 } },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("Certified hours (8.00) don't match the worksheet hours (5.00) for Ana Reyes")
    end
  end

  describe "staff Reset and discard endpoints" do
    let!(:item) { certified_calculate!(run, worker) }
    let(:client_user) do
      DemoEmailApproval.create!(company: company, email: "carla.client@demo-builders.example", source: "admin_added", created_by: admin)
      create(:user, role: :client, client_access_level: "manager", organization: company.organization, company: company,
        email: "carla.client@demo-builders.example", clerk_id: "user_certified_refusals_client")
    end

    def reset_path = "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}/reset_certified_pay"
    def discard_path = "/api/v1/admin/pay_periods/#{run.id}/discard_certified_hours"

    it "resets certified pay with a reason, audited, with the switch off, and refuses without one" do
      close_certified_switch!(company, admin)
      post reset_path, params: { reason: " " }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["errors"]).to eq([ "Give a reason for resetting certified pay." ])

      post reset_path, params: { reason: "Hours moved to ordinary pay" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payroll_item", "certified_hours")).to be(false)
      expect(item.reload.certified_calculated_at).to be_nil
      audit = AuditLog.find_by!(action: "certified_payroll#reset_pay", record_id: item.id)
      expect(audit.metadata["reason"]).to eq("Hours moved to ordinary pay")
      expect(audit.user_id).to eq(admin.id)
    end

    it "discards a worker's certified hours with a reason, audited, with the switch off" do
      close_certified_switch!(company, admin)
      post discard_path, params: { employee_ids: [ worker.id ], reason: "" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      post discard_path, params: { employee_ids: [ worker.id ], reason: "Certified payroll is off for this client" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["removed"]).to eq(5)
      expect(CertifiedPayrollTimeEntry.where(pay_period: run)).to be_empty
      expect(AuditLog.find_by!(action: "certified_payroll_time_entries#discard", record_id: run.id).metadata["reason"])
        .to eq("Certified payroll is off for this client")
    end

    it "keeps both actions to the company's own pay runs and to staff" do
      other_company = create_live_demo_company(organization: company.organization, name: "Other Demo", fixture_key: "other-demo")
      post reset_path, params: { reason: "Wrong client" }, headers: headers.merge("X-Company-Id" => other_company.id.to_s), as: :json
      expect(response.status).to be_in([ 403, 404 ])
      post discard_path, params: { employee_ids: [ worker.id ], reason: "Wrong client" }, headers: headers.merge("X-Company-Id" => other_company.id.to_s), as: :json
      expect(response.status).to be_in([ 403, 404 ])

      client_headers = bearer(client_user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
      post reset_path, params: { reason: "Not staff" }, headers: client_headers, as: :json
      expect(response.status).to be_in([ 401, 403 ])
      expect(item.reload.certified_calculated_at).to be_present
      expect(CertifiedPayrollTimeEntry.where(pay_period: run).count).to eq(5)
    end
  end
end
