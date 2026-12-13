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
      "pay_date" => "2026-12-15", "pay_period_id" => nil, "can_publish" => false, "dates_provisional" => true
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

  it "keeps an unconfirmed publication listed and stops once AIRE confirms it" do
    run = second_half_run
    publication = publish!(run, delivery: "pending")
    travel_to(guam.local(2026, 12, 3, 9))
    expect(cutoffs.fetch("data").sole).to include("state" => "publication_pending", "can_publish" => false)

    publication.update_columns(delivery_status: "delivered", delivered_at: Time.current)
    expect(cutoffs.fetch("data")).to be_empty
  end

  it "says when the cutoff was missed" do
    second_half_run
    travel_to(guam.local(2026, 12, 8, 9))

    expect(cutoffs.fetch("data").sole).to include("state" => "cutoff_missed", "can_publish" => false)
  end

  # Each excluded client would warn if the user could see it.
  it "narrows to one client and leaves out clients the user cannot see" do
    foreign = connected_client("Other Firm Client", organization: create(:organization))
    expired = connected_client("Expired Assignment Client")
    unconnected = create(:company, organization: org)
    travel_to(guam.local(2026, 12, 3, 9))
    expect(PayPeriodReadiness::Check.for_companies([ foreign, expired ]).map { |alert| alert[:company_id] }).to contain_exactly(foreign.id, expired.id)

    expect(cutoffs.fetch("data").map { |alert| alert["company_id"] }).to contain_exactly(company.id, expired.id)
    expect(cutoffs(company_id: unconnected.id).fetch("data")).to be_empty
    expect(cutoffs(company_id: foreign.id).fetch("data")).to be_empty
    expect(cutoffs(company_id: company.id).fetch("data").map { |alert| alert["company_id"] }).to eq([ company.id ])

    staff.update!(role: "accountant")
    create(:company_assignment, user: staff, company: company)
    create(:company_assignment, user: staff, company: expired, expires_at: 1.minute.ago)
    expect(cutoffs.fetch("data").map { |alert| alert["company_id"] }).to eq([ company.id ])
    expect(cutoffs(company_id: expired.id).fetch("data")).to be_empty
  end

  it "lists a native timekeeping demo client whose next pay period is missing" do
    demo = demo_company_for(org, "native-readiness")
    enable_phone_clock!(demo)
    demo_schedule = confirmed_schedule(demo, pay_date_rule: "semimonthly_15th_and_month_end",
      time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7)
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
