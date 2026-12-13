# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff next pay period readiness", type: :request do
  include_context "pay period readiness fixture"

  let(:staff) { create(:user, company: company, organization: org, role: "org_admin", platform_owner: false) }

  before do
    actor = staff
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(actor.id) }
  end

  after { travel_back }

  def cutoffs(params = {})
    get "/api/v1/admin/client_inbox/pay_period_readiness", params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  it "lists a connected client's next period that has no pay run" do
    travel_to(guam.local(2026, 12, 3, 9))

    body = cutoffs
    expect(body.dig("meta", "lead_days")).to eq(5)
    expect(body.fetch("data").sole).to include(
      "company_id" => company.id, "state" => "needs_pay_run", "start_date" => "2026-11-16", "end_date" => "2026-11-30",
      "pay_date" => "2026-12-15", "pay_period_id" => nil, "can_publish" => false
    )
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "lets staff with client configuration access publish an unpublished run" do
    run = second_half_run
    travel_to(guam.local(2026, 12, 3, 9))

    expect(cutoffs.fetch("data").sole).to include("state" => "needs_publication", "pay_period_id" => run.id, "can_publish" => true)

    staff.update!(role: "accountant")
    create(:company_assignment, user: staff, company: company)
    expect(cutoffs.fetch("data").sole).to include("state" => "needs_publication", "can_publish" => false)
  end

  it "does not offer publishing while connected payroll is paused" do
    second_half_run
    travel_to(guam.local(2026, 12, 3, 9))
    allow(ConnectedPayrollMode).to receive(:enabled?).and_return(false)

    expect(cutoffs.fetch("data").sole).to include("state" => "needs_publication", "can_publish" => false, "connected_payroll_enabled" => false)
  end

  it "says when the cutoff was missed and stops once the run is published" do
    run = second_half_run
    travel_to(guam.local(2026, 12, 8, 9))
    expect(cutoffs.fetch("data").sole).to include("state" => "cutoff_missed", "can_publish" => false)

    publish!(run)
    expect(cutoffs.fetch("data")).to be_empty
  end

  it "narrows to one client and leaves out clients the user cannot see or that are not connected" do
    travel_to(guam.local(2026, 12, 3, 9))
    unconnected = create(:company, organization: org)
    foreign = create(:company)
    create(:time_tracking_source, company: foreign, source_type: "aire_services")

    expect(cutoffs.fetch("data").map { |alert| alert["company_id"] }).to eq([ company.id ])
    expect(cutoffs(company_id: unconnected.id).fetch("data")).to be_empty
    expect(cutoffs(company_id: foreign.id).fetch("data")).to be_empty
    expect(cutoffs(company_id: company.id).fetch("data").size).to eq(1)
  end

  it "lists a native timekeeping demo client whose next pay period is missing" do
    demo = demo_company_for(org, "native-readiness")
    enable_phone_clock!(demo)
    demo_schedule = persist_legacy_configuration(CompanyPaySchedule,
      company: demo, frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "semimonthly_15th_and_month_end",
      time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7, payroll_cutoff_at_minutes: 1020,
      timezone: "Pacific/Guam", source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: owner,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed semimonthly calendar")
    create(:pay_period, company: demo, company_pay_schedule: demo_schedule, start_date: Date.new(2026, 11, 1),
      end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 30), status: "committed", committed_at: Time.current)
    travel_to(guam.local(2026, 12, 3, 9))

    expect(cutoffs(company_id: demo.id).fetch("data").sole).to include(
      "company_id" => demo.id, "source_kind" => "native_timekeeping", "state" => "needs_pay_run", "can_publish" => false
    )
  end

  it "is not available to client users" do
    client = create(:user, company: company, organization: org, role: "client", platform_owner: false)
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(client.id) }

    get "/api/v1/admin/client_inbox/pay_period_readiness"
    expect(response).to have_http_status(:forbidden)
  end
end
