# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Pay period void preflight with supplemental corrections", type: :request do
  let!(:company) { create(:company) }
  let!(:actor) { create(:user, company: company, role: "admin") }
  let!(:employee) { create(:employee, company: company) }
  let!(:period) { create(:pay_period, :committed, company: company) }
  let!(:item) { create(:payroll_item, company: company, pay_period: period, employee: employee, net_pay: 0) }
  let(:blocker) { PayrollRevisionPaymentPreflight::SUPPLEMENTAL_VOID_BLOCKER }
  let(:reopen_blocker) { "This payroll has supplemental paycheck corrections; use the reviewed correction workflow" }

  before do
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(actor.id)
  end

  def supplemental(*traits, **attrs)
    create(:pay_period, *traits, company: company, cycle: "supplemental", corrects_pay_period: period,
      start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date + 7, **attrs)
  end

  def preflight
    get "/api/v1/admin/pay_periods/#{period.id}/correction_preflight"
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  it "shows the supplemental blocker in the void preflight and leaves the reopen preflight as it was" do
    supplemental(:committed)
    body = preflight

    expect(body.dig("void_preflight", "eligible")).to be(false)
    expect(body.dig("void_preflight", "blockers")).to include(blocker)
    expect(body.dig("correction_preflight", "eligible")).to be(false)
    expect(body.dig("correction_preflight", "blockers")).to include(reopen_blocker)
    expect(body.dig("correction_preflight", "blockers")).not_to include(blocker)
  end

  it "does not show the blocker when the supplementals are voided or not committed" do
    supplemental(:voided)
    supplemental(status: "draft")
    body = preflight

    expect(body.dig("void_preflight", "blockers")).not_to include(blocker)
    expect(body.dig("void_preflight", "eligible")).to be(true)
  end

  it "does not show the blocker in a supplemental's own void preflight" do
    own = supplemental(:committed)
    get "/api/v1/admin/pay_periods/#{own.id}/correction_preflight"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("void_preflight", "blockers")).not_to include(blocker)
  end
end
