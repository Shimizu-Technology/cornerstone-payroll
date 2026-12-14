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
end
