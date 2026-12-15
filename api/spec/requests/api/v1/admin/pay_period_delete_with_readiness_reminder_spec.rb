# frozen_string_literal: true

require "rails_helper"

# Round 4 item 2: a "next pay period not ready" reminder linked to a draft
# must not block deleting the draft.
RSpec.describe "Deleting a draft with a next pay period reminder", type: :request do
  include_context "pay period readiness fixture"

  let(:admin) { create(:user, company: company, organization: org, role: "admin") }

  before do
    ensure_verified_test_tax_years(2026)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(admin.id)
  end

  it "deletes the draft and keeps the reminder's cycle and delivery history" do
    run = second_half_run
    log = PayrollReminderLog.create!(company: company, pay_period: run, reminder_type: "pay_period_not_ready", sent_at: Time.current,
      cycle_start_date: run.start_date, cycle_end_date: run.end_date, scheduled_pay_date: run.pay_date,
      recipients_snapshot: { "delivered" => [ "payroll-team@example.com" ], "pending" => [], "unknown" => [] })

    delete "/api/v1/admin/pay_periods/#{run.id}"

    expect(response).to have_http_status(:no_content)
    expect(PayPeriod.exists?(run.id)).to be(false)
    expect(log.reload).to have_attributes(pay_period_id: nil, cycle_start_date: Date.new(2026, 11, 16), cycle_end_date: Date.new(2026, 11, 30),
      delivered_recipients: [ "payroll-team@example.com" ])
  end
end
