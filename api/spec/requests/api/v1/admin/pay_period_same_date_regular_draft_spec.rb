# frozen_string_literal: true

require "rails_helper"

# Round 4 item 1: a second regular draft for the same dates is a legitimate
# workflow (payroll-intake comparison), so creating it is never refused.
RSpec.describe "Creating a second regular draft for the same dates", type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:organization) { create(:organization) }
  let(:company) { Company.create!(name: "Comparison Draft Company", organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin") }
  let(:dates) { { start_date: "2026-06-15", end_date: "2026-06-29", pay_date: "2026-07-02" } }

  before do
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(admin.id)
  end

  it "creates both drafts" do
    2.times do
      post "/api/v1/admin/pay_periods", params: { pay_period: dates }
      expect(response).to have_http_status(:created), response.body
    end

    expect(PayPeriod.where(company: company, start_date: Date.new(2026, 6, 15), run_purpose: "regular").count).to eq(2)
  end
end
