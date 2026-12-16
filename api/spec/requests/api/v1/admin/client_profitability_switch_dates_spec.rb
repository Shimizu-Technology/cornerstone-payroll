# frozen_string_literal: true

require "rails_helper"

# p2.07: native-time switch dates and the report across the time change.
RSpec.describe "Client profitability switch dates", type: :request do
  include PracticeChoicesHelpers

  let(:organization) { create(:organization) }
  let(:practice) { demo_company_for(organization, "p207-requests") }
  let(:admin) { create(:user, company: practice, organization: organization, role: "admin") }
  let(:current) { admin }
  let(:connected) { TaxWorkHours::Configuration.new(base_url: "https://tax.example.test", secret: "test-secret-value") }

  before do
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_user) { current }
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_company_id).and_return(practice.id)
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(connected)
    refresh_practice_choices!(practice)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 12, disposition: "no_payroll", email: "dafne@example.com")
  end

  def json
    response.parsed_body
  end

  it "sets, replaces and retires switch dates with reasons, and never caches the answers" do
    get "/api/v1/admin/client_profitability/switch_dates"
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(json).to include("available" => true, "phone_clock_on" => true, "boundaries" => [])
    expect(json.dig("subjects", "tax_users")).to eq([ { "tax_user_id" => 12, "name" => "dafne@example.com" } ])

    post "/api/v1/admin/client_profitability/switch_dates",
         params: { subject_kind: "company", effective_on: "2026-12-16", reason: "First native pay period" }, as: :json
    expect(response).to have_http_status(:created)
    expect(json["company_switch_date"]).to eq("2026-12-16")

    post "/api/v1/admin/client_profitability/switch_dates",
         params: { subject_kind: "company", effective_on: "2026-12-16", reason: "Again" }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(json["code"]).to eq("unchanged")

    post "/api/v1/admin/client_profitability/switch_dates",
         params: { subject_kind: "company", effective_on: "2027-01-01", reason: "Pushed back a period" }, as: :json
    expect(response).to have_http_status(:created)
    expect(json["boundaries"].map { |b| b.slice("effective_on", "status") }).to eq([
      { "effective_on" => "2027-01-01", "status" => "active" }, { "effective_on" => "2026-12-16", "status" => "retired" }
    ])
    expect(json["boundaries"].last["retire_reason"]).to eq("Replaced by a new switch date: Pushed back a period")

    post "/api/v1/admin/client_profitability/switch_dates",
         params: { subject_kind: "tax_user", tax_user_id: 12, effective_on: "2026-12-09", reason: "Dafne moved early" }, as: :json
    expect(response).to have_http_status(:created)
    expect(json["boundaries"].find { |b| b["subject_kind"] == "tax_user" }).to include("name" => "dafne@example.com", "tax_user_id" => 12)
    expect(json["legacy_through"]).to eq("2026-12-31")

    id = json["boundaries"].find { |b| b["subject_kind"] == "tax_user" }["id"]
    post "/api/v1/admin/client_profitability/switch_dates/#{id}/retire", params: { reason: " " }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    post "/api/v1/admin/client_profitability/switch_dates/#{id}/retire", params: { reason: "Moved back to Tax for December" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(json["boundaries"].count { |b| b["status"] == "active" }).to eq(1)

    actions = AuditLog.where(organization_id: organization.id, record_type: "TimekeepingTimeAuthorityBoundary").order(:id).pluck(:action)
    expect(actions).to eq(%w[time_authority_boundary.set time_authority_boundary.set time_authority_boundary.set time_authority_boundary.retire])
  end

  it "refuses bad input without saving" do
    [
      { subject_kind: "everyone", effective_on: "2026-12-16", reason: "x" },
      { subject_kind: "company", effective_on: "16/12/2026", reason: "x" },
      { subject_kind: "company", effective_on: "2019-12-31", reason: "x" },
      { subject_kind: "company", effective_on: "2026-12-16", reason: "" },
      { subject_kind: "tax_user", tax_user_id: "12abc", effective_on: "2026-12-16", reason: "x" },
      { subject_kind: "time_only_user", user_id: admin.id, effective_on: "2026-12-16", reason: "x" }
    ].each do |params|
      post "/api/v1/admin/client_profitability/switch_dates", params: params, as: :json
      expect(response).to have_http_status(:unprocessable_content), params.inspect
    end
    expect(TimekeepingTimeAuthorityBoundary.count).to eq(0)
  end

  it "is closed to people without profitability access" do
    user = create(:user, company: practice, organization: organization, role: "manager")
    CompanyAssignment.create!(user: user, company: practice)
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_user).and_return(user)
    get "/api/v1/admin/client_profitability/switch_dates"
    expect(response).to have_http_status(:forbidden)
    post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "company", effective_on: "2026-12-16", reason: "x" }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(TimekeepingTimeAuthorityBoundary.count).to eq(0)
  end

  it "stays hidden and read-only while the practice company isn't on Payroll time" do
    allow(ModuleSwitch).to receive(:on?).and_call_original
    allow(ModuleSwitch).to receive(:on?).with(have_attributes(id: practice.id), Timekeeping::PhoneClock::SWITCH_KEY).and_return(false)
    get "/api/v1/admin/client_profitability/switch_dates"
    expect(json).to eq("available" => false, "practice_company" => { "id" => practice.id, "name" => practice.name }, "boundaries" => [])
    allow(ModuleSwitch).to receive(:with_open!).and_raise(ModuleSwitch::Off)
    post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "company", effective_on: "2026-12-16", reason: "x" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["code"]).to eq("phone_clock_off")
  end

  it "stops a manual refresh at the last day anyone is still on Tax" do
    ClientProfitability::SwitchDates.new(organization: organization, actor: admin)
                                    .set!(subject_kind: "company", effective_on: "2026-11-16", reason: "Moved")
    allow(TaxWorkHoursImportJob).to receive(:perform_later).and_return(true)
    # Demo containment keeps Tax refreshes off while a demo company is selected.
    live = create(:company, organization: organization, name: "Live client")
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_company_id).and_return(live.id)

    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-11", through: "2026-12" }
    expect(response).to have_http_status(:accepted)
    expect(json.dig("import", "range_end")).to eq("2026-11-15")

    WorkHourImport.update_all(status: "failed", lease_expires_at: nil)
    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-12", through: "2026-12" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["code"]).to eq("native_time")
  end

  it "returns the time change in the report and its CSV" do
    import = WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 12, 1), range_end: Date.new(2026, 12, 31),
                                    status: "succeeded", finished_at: Time.current)
    WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: 12, work_date: Date.new(2026, 12, 2), tax_client_id: 2,
                        client_name: "Alpha Co", hours: 3, approval_state: "approved")
    WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: 12, work_date: Date.new(2026, 12, 20), tax_client_id: 2,
                        client_name: "Alpha Co", hours: 2, approval_state: "approved")
    ClientProfitability::SwitchDates.new(organization: organization, actor: admin)
                                    .set!(subject_kind: "company", effective_on: "2026-12-16", reason: "Moved")

    get "/api/v1/admin/client_profitability/report", params: { from: "2026-12" }
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(json.dig("coverage", "months")).to eq([ { "month" => "2026-12", "label" => "December 2026", "classification" => "transition" } ])
    expect(json.dig("time_sources", "unresolved", "hours")).to eq("2.00")
    expect(json.dig("totals", "hours")).to eq("3.00")

    get "/api/v1/admin/client_profitability/export", params: { from: "2026-12" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("December 2026: Changing over", "Not counted")
  end

  it "lets a switch date be retired with the Phone clock off, but not set" do
    ClientProfitability::SwitchDates.new(organization: organization, actor: admin)
                                    .set!(subject_kind: "company", effective_on: "2026-12-16", reason: "Moved")
    id = TimekeepingTimeAuthorityBoundary.active.sole.id
    allow(ModuleSwitch).to receive(:on?).and_call_original
    allow(ModuleSwitch).to receive(:on?).with(have_attributes(id: practice.id), Timekeeping::PhoneClock::SWITCH_KEY).and_return(false)
    allow(ModuleSwitch).to receive(:with_open!).and_raise(ModuleSwitch::Off)

    get "/api/v1/admin/client_profitability/switch_dates"
    expect(json).to include("available" => true, "phone_clock_on" => false)
    post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "company", effective_on: "2027-01-01", reason: "Later" }, as: :json
    expect(json["code"]).to eq("phone_clock_off")

    post "/api/v1/admin/client_profitability/switch_dates/#{id}/retire", params: { reason: "Rolling back to Tax" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(TimekeepingTimeAuthorityBoundary.find(id)).to have_attributes(status: "retired", retire_reason: "Rolling back to Tax")
    expect(json).to include("available" => false, "boundaries" => [])
  end

  it "says no practice company, not a server error, when the organization never saved its settings" do
    other = create(:organization)
    other_admin = create(:user, organization: other, company: create(:company, organization: other), role: "admin")
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_user) { other_admin }
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_company_id).and_return(other_admin.company_id)

    post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "company", effective_on: "2026-12-16", reason: "x" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["code"]).to eq("no_practice_company")
    post "/api/v1/admin/client_profitability/switch_dates/1/retire", params: { reason: "x" }, as: :json
    expect(json["code"]).to eq("no_practice_company")
  end

  it "only switches Tax users the firm knows and time-only contributors with a grant in force" do
    post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "tax_user", tax_user_id: 999, effective_on: "2026-12-16", reason: "x" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["code"]).to eq("invalid_subject")

    contributor = create(:user, organization: organization, company: practice, role: "admin")
    grant = TenantScope.with_company(practice.id) do
      TimekeepingTimeOnlyGrant.create!(company: practice, user: contributor, grant_reason: "Owner", granted_by_user: admin, granted_at: Time.current)
    end
    post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "time_only_user", user_id: contributor.id, effective_on: "2026-12-16", reason: "ok" }, as: :json
    expect(response).to have_http_status(:created)

    TenantScope.with_company(practice.id) do
      grant.update!(status: "revoked", revoked_by_user: admin, revoked_at: Time.current, revocation_reason: "Left")
    end
    post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "time_only_user", user_id: contributor.id, effective_on: "2026-12-20", reason: "again" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["code"]).to eq("invalid_subject")
  end

  it "words an unchanged company-wide date for everyone else" do
    2.times do
      post "/api/v1/admin/client_profitability/switch_dates", params: { subject_kind: "company", effective_on: "2026-12-16", reason: "Moved" }, as: :json
    end
    expect(response).to have_http_status(:conflict)
    expect(json["error"]).to eq("Everyone else already switches to Payroll time on December 16, 2026.")
  end

  it "offers only people the practice company's switch dates can be about" do
    other_company = create(:company, organization: organization, name: "Other client")
    elsewhere = create(:employee, company: other_company)
    # A link left over from before the practice company changed.
    WorkHourStaffLink.new(organization: organization, tax_user_id: 40, disposition: "employee", employee: elsewhere, active: true).save!(validate: false)
    ClientProfitability::SwitchDates.new(organization: organization, actor: admin)
                                    .set!(subject_kind: "company", effective_on: "2026-12-16", reason: "Moved")

    get "/api/v1/admin/client_profitability/switch_dates"
    expect(json.dig("subjects", "tax_users").map { |person| person["tax_user_id"] }).to eq([ 12 ])
  end

  it "lets Payroll hours open the report with Tax disconnected, and changes nothing while Payroll time is unused" do
    get "/api/v1/admin/client_profitability"
    expect(json["has_hours"]).to be(true)

    allow(ModuleSwitch).to receive(:on?).and_call_original
    allow(ModuleSwitch).to receive(:on?).with(have_attributes(id: practice.id), Timekeeping::PhoneClock::SWITCH_KEY).and_return(false)
    get "/api/v1/admin/client_profitability"
    expect(json["has_hours"]).to be(false)
  end

  it "never lets a browser cache the CSV or its errors" do
    get "/api/v1/admin/client_profitability/export", params: { from: "2026-12" }
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to eq("private, no-store")

    get "/api/v1/admin/client_profitability/export", params: { from: "2026-12", cost_basis: "accrual" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
  end
end
