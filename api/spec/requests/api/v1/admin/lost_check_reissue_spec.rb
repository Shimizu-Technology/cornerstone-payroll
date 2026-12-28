# frozen_string_literal: true

require "rails_helper"

# Lost check in the app opens the existing reissue (POST .../reprint) with
# the reason "Lost check — stop payment requested at bank". These pin who may
# send it and what it does, so the new path adds no new way to make a check.
RSpec.describe "Lost check reissue", :check_write_guard, type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:lost_reason) { "Lost check — stop payment requested at bank" }
  let!(:company) { create(:company, name: "Sample Grill", next_check_number: 4100, check_stock_type: "bottom_check") }
  let!(:admin) { User.create!(company: company, email: "lost-check-admin@example.com", name: "Lost Check Admin", role: "admin", active: true) }
  let!(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
  end
  let!(:item) do
    create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company),
      check_number: "4000", net_pay: 960.00, gross_pay: 1200.00, total_deductions: 240.00)
  end

  def sign_in_as(user)
    user.update!(clerk_id: "user_#{SecureRandom.hex(6)}")
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token)
      .and_return({ "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def reissue(target, headers: {})
    post "/api/v1/admin/payroll_items/#{target.id}/reprint", params: { reason: lost_reason }, headers: headers
  end

  def unchanged!(target, number)
    target.reload
    expect(target.check_number).to eq(number)
    expect(target.reprint_of_check_number).to be_nil
    expect(target.check_events.where(event_type: %w[voided reprinted])).to be_empty
  end

  it "keeps the amount and voids only the old number, with the lost reason in the audit trail" do
    reissue(item)

    expect(response).to have_http_status(:created)
    item.reload
    expect(item).to have_attributes(check_number: "4100", reprint_of_check_number: "4000", net_pay: 960, gross_pay: 1200, voided: false)
    expect(item.check_events.find_by(event_type: "voided", check_number: "4000").reason).to eq(lost_reason)
    expect(PayrollItem.where(pay_period: pay_period).count).to eq(1)
  end

  it "refuses another company's check for a staff member assigned only to this one" do
    other_company = create(:company, name: "Other Sample Cafe", next_check_number: 7100)
    other_period = create(:pay_period, :committed, company: other_company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
    other_item = create(:payroll_item, :with_check, pay_period: other_period,
      employee: create(:employee, company: other_company), check_number: "7000")
    accountant = create(:user, company: company, organization: company.organization, role: "accountant")
    CompanyAssignment.create!(user: accountant, company: company)

    reissue(other_item, headers: sign_in_as(accountant).merge("X-Company-Id" => company.id.to_s))

    expect(response.status).to be_in([ 403, 404 ])
    unchanged!(other_item, "7000")
    expect(other_company.reload.next_check_number).to eq(7100)
  end

  it "refuses client managers and viewers, as staff-only" do
    %w[manager viewer].each do |level|
      client = create(:user, company: company, role: "client", client_access_level: level)
      CompanyAssignment.create!(user: client, company: company)

      reissue(item, headers: sign_in_as(client).merge("X-Company-Id" => company.id.to_s))

      expect(response).to have_http_status(:forbidden)
    end
    unchanged!(item, "4000")
  end

  it "refuses a view-only reviewer in a test workspace" do
    workspace = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "training_replay", migration_source_company: company, migration_rehearsal_status: "ready")
    reviewer = create(:user, company: company, organization: company.organization, role: "accountant")
    CompanyAssignment.create!(user: reviewer, company: workspace, workspace_access_level: "reviewer")

    reissue(item, headers: sign_in_as(reviewer).merge("X-Company-Id" => workspace.id.to_s))

    expect(response.status).to be_in([ 403, 404 ])
    unchanged!(item, "4000")
  end

  it "won't make a second check for one the register shows as cleared" do
    item.mark_printed!(user: admin)
    item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay,
      user: admin, delivered_on: item.pay_period.pay_date, delivery_method: "hand_delivery", attestation: true)
    CheckReconciliationEventService.new(company: company, actor: admin, attributes: {
      source_type: "payroll_item", source_id: item.id, event_type: "cleared", effective_on: database_guam_today,
      evidence_type: "bank_statement", evidence_reference: "Statement line 4", idempotency_key: SecureRandom.uuid
    }).call

    reissue(item)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Reverse the clearing evidence before reissuing this check")
    expect(item.reload.check_number).to eq("4000")
  end
end
