# frozen_string_literal: true

require "rails_helper"

# The client's pay run page and list don't offer Approve while staff must act
# first (PayrollReview::ClientDecisionStage.staff_step), the same answer the
# run board and reminders read. Real clock time and real pay lines, no stubs.
# approve_review keeps its own refusals.
RSpec.describe "Client pay run page when staff must act first", type: :request do
  include PayrollSourceFreshnessFixture
  include UnreadablePayLineFixture
  include ActiveSupport::Testing::TimeHelpers

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "casey.client@native-freshness.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization, client_payroll_approval_required: true) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin") }
  let(:employee) { native_employee!(company) }
  let(:activation) { native_activation!(company, admin) }
  let(:subject_row) { clock_subject!(company, employee) }
  let(:client_user) do
    create(:user, company: company, organization: organization, role: "client", email: "casey.client@native-freshness.example").tap do |user|
      CompanyAssignment.create!(user: user, company: company, granted_by: admin)
    end
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
    allow_any_instance_of(Api::V1::Client::PayPeriodsController).to receive(:current_user).and_return(client_user)
    allow_any_instance_of(Api::V1::Client::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
  end

  # Clock time for the period, calculated, approved by staff and shared.
  def shared_period!
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    TenantScope.with_company(company.id) { lifecycle(period, admin).approve! }
    period.reload
  end

  def page(period)
    get "/api/v1/client/pay_periods/#{period.id}"
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("pay_period")
  end

  def listed(period)
    get "/api/v1/client/pay_periods"
    response.parsed_body.fetch("pay_periods").find { |row| row["id"] == period.id }
  end

  it "offers Approve while the payroll waits on the client" do
    period = shared_period!
    expect(page(period)).to include("can_decide_payroll_review" => true, "waiting_on_firm" => false)
    expect(listed(period)).to include("can_decide_payroll_review" => true, "client_review_status" => "pending")
  end

  it "says the firm is on it, with no Approve, once clock time changed after staff approved" do
    period = shared_period!
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

    expect(page(period)).to include("can_decide_payroll_review" => false, "waiting_on_firm" => true)
    expect(listed(period)).to include("can_decide_payroll_review" => false, "client_review_status" => "preparing")
    package = period.payroll_review_packages.current.sole
    post "/api/v1/client/pay_periods/#{period.id}/approve_review",
      params: { revision_id: package.id, acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("payroll_time_changed")
    expect(package.reload).to be_pending
  end

  it "still lists the pay periods, with no Approve, when the payroll changed after it was shared" do
    period = shared_period!
    period.payroll_review_packages.current.sole.update_column(:calculation_checksum, "0" * 64)

    expect(page(period)).to include("can_decide_payroll_review" => false, "waiting_on_firm" => true)
    expect(listed(period)).to include("can_decide_payroll_review" => false, "client_review_status" => "preparing")
    expect(response).to have_http_status(:ok)
  end

  it "says the firm is on it, with no Approve, when a pay line's details can't be shown" do
    period = TenantScope.with_company(company.id) do
      create(:pay_period, company: company, status: "calculated", calculated_at: Time.current,
        start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 18))
    end
    unreadable_pay_line!(period)
    service = PayrollReview::RevisionService.new(pay_period: period)
    package = service.issue!
    period.update!(status: "approved")
    service.publish!

    expect(page(period)).to include("can_decide_payroll_review" => false, "waiting_on_firm" => true)
    post "/api/v1/client/pay_periods/#{period.id}/approve_review",
      params: { revision_id: package.id, acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Some pay lines can't be shown yet")
  end
end
