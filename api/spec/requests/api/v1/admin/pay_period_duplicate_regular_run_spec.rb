# frozen_string_literal: true

require "rails_helper"

# A second regular run for the same dates (a double click, or a second Create
# pay run during a slow "next pay period not ready" refresh) is refused.
RSpec.describe "Creating a duplicate regular pay run", type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:organization) { create(:organization) }
  let(:company) { Company.create!(name: "Duplicate Run Company", organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin") }
  let(:dates) { { start_date: "2026-06-15", end_date: "2026-06-29", pay_date: "2026-07-02" } }

  before do
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(admin.id)
  end

  def create_run(**overrides)
    post "/api/v1/admin/pay_periods", params: { pay_period: dates.merge(overrides) }
    response
  end

  it "refuses a second regular run for the same dates and names the existing one" do
    expect(create_run).to have_http_status(:created)
    existing = response.parsed_body.dig("pay_period", "id")

    expect { create_run }.not_to change(PayPeriod, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include(
      "existing_pay_period_id" => existing,
      "error" => "A regular pay run for these dates already exists. Open it instead of creating another."
    )
  end

  it "still allows other run purposes for the same dates" do
    expect(create_run).to have_http_status(:created)

    expect(create_run(run_purpose: "bonus")).to have_http_status(:created)
    expect(create_run(run_purpose: "off_cycle_tips", includes_base_salary: false)).to have_http_status(:created)
  end

  it "allows a new regular run once the earlier one is voided" do
    expect(create_run).to have_http_status(:created)
    PayPeriod.find(response.parsed_body.dig("pay_period", "id")).update_columns(status: "committed", correction_status: "voided", voided_at: Time.current)

    expect(create_run).to have_http_status(:created)
  end
end
