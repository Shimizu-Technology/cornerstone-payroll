# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin pay run fulfillment step initialization", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin") }
  let(:accountant) { create(:user, company: company, organization: organization, role: "accountant") }
  let(:user) { accountant }
  let(:period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28),
      pay_date: Date.new(2026, 12, 4))
  end

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  before do
    create(:payroll_item, company: company, pay_period: period, employee: create(:employee, company: company), net_pay: 400)
    allow_any_instance_of(Api::V1::Admin::PayPeriods::FulfillmentStepsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriods::FulfillmentStepsController).to receive(:current_company) { Company.find(company.id) }
    allow_any_instance_of(Api::V1::Admin::PayPeriods::FulfillmentStepsController).to receive(:current_user) { User.find(user.id) }
  end

  def initialize_steps(target = period)
    post "/api/v1/admin/pay_periods/#{target.id}/fulfillment_steps/initialize", as: :json
  end

  def turn_on_firm_ops!
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  it "refuses while payroll.firm_ops is off" do
    initialize_steps

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "firm_ops_off")
    expect(PayPeriodFulfillmentStep.where(pay_period_id: period.id)).to be_empty
  end

  it "creates the steps on a recently committed run once and repeats safely" do
    turn_on_firm_ops!

    initialize_steps

    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(body.fetch("created_step_keys")).to eq(CloseoutChecklists::Catalog::CORE_STEP_KEYS)
    expect(body.fetch("steps").pluck("step_key", "status", "due_on")).to eq([
      [ "prep_tax_checks", "not_started", "2026-12-04" ], [ "drop_tax_checks", "not_started", "2026-12-07" ],
      [ "prep_payroll_checks", "not_started", "2026-12-04" ], [ "deliver_payroll_checks", "not_started", "2026-12-04" ]
    ])

    initialize_steps

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("created_step_keys")).to eq([])
    expect(response.parsed_body.fetch("steps").size).to eq(4)
    expect(PayPeriodFulfillmentStepEvent.where(pay_period_fulfillment_step_id: PayPeriodFulfillmentStep.where(pay_period_id: period.id).select(:id)).count)
      .to eq(4)
  end

  it "refuses uncommitted, voided, and older runs" do
    turn_on_firm_ops!
    draft = create(:pay_period, company: company, status: "draft", start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
      pay_date: Date.new(2026, 12, 18))
    old = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 9, 1), end_date: Date.new(2026, 9, 14),
      pay_date: Date.new(2026, 9, 18), committed_at: Time.zone.local(2026, 9, 17, 12))
    voided = create(:pay_period, :committed, company: company, correction_status: "voided", voided_at: Time.current,
      start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))

    [ draft, old, voided ].each do |target|
      initialize_steps(target)
      expect(response).to have_http_status(:unprocessable_content), target.inspect
    end
    expect(response.parsed_body.fetch("error")).to include("voided")
    initialize_steps(old)
    expect(response.parsed_body.fetch("error")).to eq(FulfillmentSteps::Initializer::RECENCY_MESSAGE)
    expect(FulfillmentSteps::Initializer::RECENCY_MESSAGE).to include("paid or committed in the last 60 days")
    expect(PayPeriodFulfillmentStep.count).to eq(0)
  end

  it "accepts a run committed in the last 60 days with an older pay date and returns its calendar warning" do
    turn_on_firm_ops!
    late = create(:pay_period, :committed, company: company, start_date: Date.new(2025, 12, 14), end_date: Date.new(2025, 12, 27),
      pay_date: Date.new(2026, 1, 1), committed_at: Time.zone.local(2026, 11, 30, 12))
    create(:payroll_item, company: company, pay_period: late, employee: create(:employee, company: company), net_pay: 400)

    initialize_steps(late)

    expect(response).to have_http_status(:ok), response.body
    prep = response.parsed_body.fetch("steps").first
    expect(prep).to include("step_key" => "prep_tax_checks", "due_on" => "2025-12-31",
      "calendar_warning" => PayrollOperationalDeadlines.unsupported_year_warning(2025))
    expect(response.parsed_body.fetch("steps").second).to include("step_key" => "drop_tax_checks", "due_on" => "2026-01-02",
      "calendar_warning" => nil)
  end

  it "returns existing steps unchanged on a repeat call after the 60-day window" do
    turn_on_firm_ops!
    initialize_steps
    expect(response).to have_http_status(:ok), response.body
    first_steps = response.parsed_body.fetch("steps")

    travel 90.days
    expect(PayrollBusinessClock.today).to eq(Date.new(2027, 3, 7))
    initialize_steps

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("created_step_keys")).to eq([])
    expect(response.parsed_body.fetch("steps")).to eq(first_steps)
  end

  it "re-checks the actor's company access against the database inside the lock" do
    turn_on_firm_ops!
    outsider = create(:user, company: create(:company, organization: organization), organization: organization, role: "accountant")
    assignment = create(:company_assignment, user: outsider, company: company)
    stale_actor = User.find(outsider.id)
    expect(stale_actor.can_access_company?(company.id)).to be(true)
    assignment.update!(expires_at: 1.minute.ago)

    expect { FulfillmentSteps::Initializer.call(pay_period: period, actor: stale_actor) }
      .to raise_error(FulfillmentSteps::Initializer::Forbidden)
    expect(PayPeriodFulfillmentStep.count).to eq(0)
  end

  it "requires payroll operations access and the requested company's pay run" do
    turn_on_firm_ops!
    other = create(:company, organization: organization)
    foreign_period = create(:pay_period, :committed, company: other, pay_date: Date.new(2026, 12, 4))

    initialize_steps(foreign_period)
    expect(response).to have_http_status(:not_found)

    allow_any_instance_of(Api::V1::Admin::PayPeriods::FulfillmentStepsController).to receive(:current_user) do
      User.find(create(:user, company: company, organization: organization, role: "client").id)
    end
    initialize_steps
    expect(response).to have_http_status(:forbidden)
    expect(PayPeriodFulfillmentStep.count).to eq(0)
  end
end
