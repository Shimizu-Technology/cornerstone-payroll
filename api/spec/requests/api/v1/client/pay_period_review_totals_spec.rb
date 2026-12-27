# frozen_string_literal: true

require "rails_helper"

# Lane 5 (payroll usability): a client looks a payroll over before saying yes.
# The pay period page gets the run's totals from the server (the numbers its
# commit receipt records), how each person is paid, and their tips. Read only.
RSpec.describe "Client pay period review totals", :portal_notifications, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let!(:company) do
    create(:company, organization: organization, name: "Harbor Finch Kitchen", demo: false, auto_create_fit_check: false,
      client_payroll_approval_required: true)
  end
  let!(:other_company) { create(:company, organization: organization, name: "Harbor Finch Market") }
  let!(:manager) { create(:user, company: company, organization: organization, role: "client", email: "manager.review@example.test") }
  let!(:viewer) do
    create(:user, company: company, organization: organization, role: "client", client_access_level: "viewer", email: "viewer.review@example.test")
  end
  let!(:worker) { create(:user, company: company, organization: organization, role: "employee", email: "worker.review@example.test") }
  let!(:staff) { create(:user, company: company, organization: organization, role: "org_admin", email: "staff.review@example.test") }
  let(:cook) { create(:employee, :hourly, company: company, pay_rate: 14, payment_delivery_method: "paper_check", first_name: "Rosa", last_name: "Taitano") }
  let(:chef) { create(:employee, :salary, company: company, pay_rate: 52_000, payment_delivery_method: "direct_deposit", first_name: "Ken", last_name: "Mesa") }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) { example.run } }

  before do
    create(:tax_table)
    ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: staff, expected_id: nil, checks: {})
    [ manager, viewer, worker ].each { |user| CompanyAssignment.create!(user: user, company: company) }
    @acting_user = manager
    @acting_company = company
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user) { @acting_user }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user_id) { @acting_user.id }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company_id) { @acting_company.id }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company) { @acting_company }
  end

  let!(:run) do
    period = create(:pay_period, :calculated, company: company, start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 1, 14),
      pay_date: Date.new(2024, 1, 19), calculated_by_id: staff.id, calculated_at: Time.current - 1.hour)
    [ [ cook, { hours_worked: 70, reported_tips: 300, tips_paid_out: 120 } ], [ chef, {} ] ].each do |employee, attrs|
      item = period.payroll_items.build(employee: employee, employment_type: employee.employment_type, pay_rate: employee.pay_rate, **attrs)
      PayrollCalculator.for(employee, item).calculate
      item.save!
    end
    PayPeriodLifecycleService.new(pay_period: period, actor: staff).approve!
    period
  end

  def show(user = manager, target = company)
    @acting_user = user
    @acting_company = target
    get "/api/v1/client/pay_periods/#{run.id}"
  end

  def body
    response.parsed_body.fetch("pay_period")
  end

  it "gives a manager and a viewer the run's totals, how each person is paid and their tips, before it is final" do
    [ manager, viewer ].each do |user|
      show(user)
      expect(response).to have_http_status(:ok), response.body

      expect(body.fetch("totals")).to eq(PayrollRunTotals.call(run))
      expect(body.fetch("totals")).to include("paycheck_count" => 2, "check_count" => 1, "direct_deposit_count" => 1, "no_pay_count" => 0,
        "tips_paid_out" => "120.00", "reported_tips" => "300.00", "tips_in_checks" => "180.00")
      expect(body.fetch("can_download_payroll")).to be(false)

      rows = body.fetch("payroll_items").index_by { |row| row["employee_id"] }
      expect(rows.fetch(cook.id)).to include("payment_method" => "paper_check", "reported_tips" => "300.0",
        "tips_paid_in_cash" => "120.0", "tips_in_check" => "180.0")
      expect(rows.fetch(chef.id)).to include("payment_method" => "direct_deposit", "reported_tips" => "0.0")
      cook_item = run.payroll_items.find_by!(employee: cook)
      expect(BigDecimal(rows.fetch(cook.id).fetch("taxes_total"))).to eq(PayrollRunTotals.employee_taxes(cook_item))
    end
  end

  it "gives the receipt's totals once the payroll is final, and offers the official download" do
    package = run.payroll_review_packages.current.first
    PayrollReview::RevisionService.new(pay_period: run, actor: manager).approve!(
      approver: manager, recorded_by: manager, method: "client_portal",
      acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: package.id
    )
    show
    before_final = body.fetch("totals")
    PayPeriodLifecycleService.new(pay_period: run, actor: staff).commit!
    receipt = run.reload.payroll_run_receipt

    [ manager, viewer ].each do |user|
      show(user)
      expect(response).to have_http_status(:ok), response.body
      expect(body.fetch("totals").slice(*PayrollRunTotals::RECEIPT_KEYS)).to eq(receipt.snapshot.fetch("totals"))
      expect(body.fetch("totals")).to eq(before_final)
      expect(body.fetch("can_download_payroll")).to be(true)
    end
  end

  it "shows another company nothing and refuses an employee login" do
    show(manager, other_company)
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include("totals")

    # The other company's own manager asks for this run's id: not found.
    other_manager = create(:user, company: other_company, organization: organization, role: "client", email: "other.review@example.test")
    CompanyAssignment.create!(user: other_manager, company: other_company)
    show(other_manager, other_company)
    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("totals")

    show(worker)
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include("totals")
  end
end
