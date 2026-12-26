# frozen_string_literal: true

require "rails_helper"

# p1.08 B5: the company timekeeping policy API (defaults-policy-research-memo 3, 5.2).
RSpec.describe "Timekeeping policy settings", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:org_admin) { create(:user, company: company, role: "org_admin") }
  let(:manager) { create(:user, company: company, organization: company.organization, role: "manager") }
  let(:accountant) { create(:user, company: company, organization: company.organization, role: "accountant") }
  let(:path) { "/api/v1/admin/timekeeping_policy_settings" }
  let(:headers) { { "X-Company-Id" => company.id.to_s } }

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def put_settings(settings, expected_version: 1)
    put path, params: { settings: settings, expected_version: expected_version }, headers: headers, as: :json
  end

  def body
    response.parsed_body
  end

  it "returns the defaults, bounds, version and wording status without writing a row, never cached" do
    sign_in(org_admin)
    expect { get path, headers: headers }.not_to change(TimekeepingPolicySetting, :count)

    expect(response).to have_http_status(:ok)
    expect(response.headers.fetch("Cache-Control")).to include("no-store")
    expect(body.fetch("settings")).to eq(TimekeepingPolicySetting::DEFAULTS)
    expect(body.fetch("defaults")).to eq(TimekeepingPolicySetting::DEFAULTS)
    expect(body.dig("bounds", "long_meal_threshold_minutes")).to eq("min" => 60, "max" => 180, "unit" => "minutes")
    expect(body.dig("bounds", "late_delivery_review_seconds")).to eq("min" => 60, "max" => 600, "unit" => "seconds")
    expect(body.fetch("long_break_pay_policy_options").map { |option| option.values_at("value", "available") })
      .to eq([ [ "paid_until_reviewed", true ], [ "unpaid_until_reviewed", false ] ])
    expect(body).to include("version" => 1, "persisted" => false)
    expect(body.fetch("kiosk_wording")).to include("approved" => false, "approved_revision" => nil, "required_for_switch_on" => true,
      "revision" => "revision-8", "can_manage" => true)
  end

  it "updates the staff break settings and returns them on reload" do
    sign_in(manager)
    get path, headers: headers
    expect(response).to have_http_status(:ok)
    expect(body.dig("kiosk_wording", "can_manage")).to be(false)
    put_settings({ rest_break_minutes: 10, break_types: %w[paid_rest on_duty_meal] })
    expect(response).to have_http_status(:ok)
    get path, headers: headers
    expect(body["break_types"]).to eq(%w[paid_rest on_duty_meal])
    expect(body["settings"]).to include("rest_break_minutes" => 10)
    expect(body["settings"]).not_to have_key("minimum_unpaid_meal_minutes")
    expect(body["bounds"]).not_to have_key("minimum_unpaid_meal_minutes")
  end

  it "accepts and ignores the lunch minimum an older page sends; a lunch of any length is unpaid" do
    sign_in(manager)
    put_settings({ long_meal_threshold_minutes: 75, minimum_unpaid_meal_minutes: 20 })
    expect(response).to have_http_status(:ok), response.body
    expect(body["settings"]).to include("long_meal_threshold_minutes" => 75)
    expect(body["settings"]).not_to have_key("minimum_unpaid_meal_minutes")
  end

  it "still checks the long meal threshold" do
    sign_in(manager)
    put_settings({ long_meal_threshold_minutes: 10 })
    expect(response).to have_http_status(:unprocessable_content)
    expect(body.fetch("errors")).to have_key("long_meal_threshold_minutes")
  end

  it "tells a manager they can read the wording approval but not record it" do
    sign_in(manager)
    get path, headers: headers
    expect(response).to have_http_status(:ok)
    expect(body.fetch("kiosk_wording")).to include("can_manage" => false)

    sign_in(org_admin)
    get path, headers: headers
    expect(body.fetch("kiosk_wording")).to include("can_manage" => true)
  end

  it "saves a change, audits it and answers 409 to a stale version" do
    sign_in(manager)
    put_settings({ long_meal_threshold_minutes: 120, meal_pay_reporting_mode: "combined" })

    expect(response).to have_http_status(:ok), response.body
    expect(response.headers.fetch("Cache-Control")).to include("no-store")
    expect(body.fetch("settings")).to include("long_meal_threshold_minutes" => 120, "meal_pay_reporting_mode" => "combined")
    expect(body).to include("version" => 2, "persisted" => true)
    expect(body.dig("updated_by", "id")).to eq(manager.id)
    audit = AuditLog.where(company_id: company.id, action: "timekeeping_policy#settings_updated").sole
    expect(audit.metadata.fetch("changes")).to eq(
      "long_meal_threshold_minutes" => { "from" => 90, "to" => 120 },
      "meal_pay_reporting_mode" => { "from" => "separate", "to" => "combined" }
    )

    put_settings({ long_meal_threshold_minutes: 100 }, expected_version: 1)
    expect(response).to have_http_status(:conflict)
    expect(body).to include("code" => "policy_settings_conflict")
    expect(TimekeepingPolicySetting.find_by!(company_id: company.id).long_meal_threshold_minutes).to eq(120)
  end

  it "refuses unpaid_until_reviewed with 422 and the reason" do
    sign_in(org_admin)
    put_settings({ long_break_pay_policy: "unpaid_until_reviewed" })

    expect(response).to have_http_status(:unprocessable_entity)
    expect(body).to include("code" => "long_break_pay_policy_unavailable", "error" => TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE)
    expect(body.dig("errors", "long_break_pay_policy")).to eq([ TimekeepingPolicySetting::UNPAID_UNTIL_REVIEWED_UNAVAILABLE ])
    expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
  end

  it "refuses out-of-range values and the unscheduled limit at or above the stale-shift hours with 422" do
    sign_in(org_admin)
    put_settings({ stale_shift_hours: 30 })
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body).to include("code" => "invalid_policy_settings")
    expect(body.dig("errors", "stale_shift_hours")).to be_present

    put_settings({ stale_shift_hours: 13, unscheduled_long_shift_hours: 13 })
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body.dig("errors", "unscheduled_long_shift_hours")).to include("must be less than the stale-shift hours")

    put_settings({ meal_relief_minutes: 20 })
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body).to include("code" => "unknown_policy_setting")
  end

  it "records and withdraws the client wording approval for organization admins only" do
    sign_in(manager)
    post "#{path}/wording_approval", params: { expected_version: 1, note: "Confirmed" }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty

    sign_in(org_admin)
    post "#{path}/wording_approval", params: { expected_version: 1, expected_wording_revision: "revision-8", note: "Client confirmed by email" },
      headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(body.fetch("kiosk_wording")).to include("approved" => true, "note" => "Client confirmed by email",
      "approved_revision" => "revision-8", "can_manage" => true,
      "approved_by" => { "id" => org_admin.id, "name" => org_admin.name })
    expect(AuditLog.where(company_id: company.id, action: "timekeeping_policy#kiosk_wording_approved").count).to eq(1)

    post "#{path}/wording_approval", params: { expected_version: 2, approved: false }, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(body.fetch("kiosk_wording")).to include("approved" => false, "approved_by" => nil, "approved_revision" => nil)
    expect(body.fetch("version")).to eq(3)
  end

  it "rejects missing or stale expected_wording_revision with 409 without recording approval" do
    sign_in(org_admin)
    post "#{path}/wording_approval", params: { expected_version: 1, note: "Missing revision" }, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(body).to include("code" => "wording_revision_changed")

    post "#{path}/wording_approval", params: { expected_version: 1, expected_wording_revision: "revision-7", note: "Stale tab" },
      headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(body).to include("code" => "wording_revision_changed")

    expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
    expect(AuditLog.where(company_id: company.id, action: "timekeeping_policy#kiosk_wording_approved")).to be_empty
  end

  it "shows an approval of an earlier wording revision as not approved, and lets it be withdrawn" do
    sign_in(org_admin)
    post "#{path}/wording_approval", params: { expected_version: 1, expected_wording_revision: "revision-8" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body

    stub_const("Timekeeping::PolicySettings::KIOSK_WORDING_REVISION", "revision-9")
    get path, headers: headers
    expect(body.fetch("kiosk_wording")).to include("approved" => false, "approved_revision" => "revision-8",
      "revision" => "revision-9", "required_for_switch_on" => true)

    post "#{path}/wording_approval", params: { expected_version: 2, approved: false }, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(body.fetch("kiosk_wording")).to include("approved" => false, "approved_revision" => nil)
  end

  it "refuses staff without client administration access" do
    sign_in(accountant)
    get path, headers: headers
    expect(response).to have_http_status(:forbidden)
    put_settings({ stale_shift_hours: 20 })
    expect(response).to have_http_status(:forbidden)
    expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
  end
  it "refuses a company the signed-in staff member can't access, whatever the header says" do
    other_company = create(:company)
    sign_in(create(:user, company: other_company, role: "org_admin"))

    get path, headers: { "X-Company-Id" => company.id.to_s }
    expect(response).to have_http_status(:forbidden)
    put path, params: { settings: { stale_shift_hours: 20 }, expected_version: 1 },
      headers: { "X-Company-Id" => company.id.to_s }, as: :json
    expect(response).to have_http_status(:forbidden)
    post "#{path}/wording_approval", params: { expected_version: 1 }, headers: { "X-Company-Id" => company.id.to_s }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(TimekeepingPolicySetting.where(company_id: [ company.id, other_company.id ])).to be_empty
    expect(AuditLog.where(action: [ "timekeeping_policy#settings_updated", "timekeeping_policy#kiosk_wording_approved" ])).to be_empty
  end

  describe "while viewing as another user" do
    let(:staff) { create(:user, company: company, role: :super_admin, view_as_allowed: true, clerk_id: "user_policy_support") }
    let(:client) { create(:user, :with_client_assignment, company: company, role: :client, clerk_id: "user_policy_client") }

    def authenticated(user)
      bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
    end

    around do |example|
      saved = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "true"
      example.run
    ensure
      ENV["REQUIRE_MFA"] = saved
    end

    it "never writes the policy or the wording approval, and writes nothing to the audit log" do
      post "/api/v1/auth/view_as", params: { target_type: "client", target_id: client.id, reason: "Check the timekeeping policy" },
        headers: authenticated(staff), as: :json
      expect(response).to have_http_status(:created)
      view_headers = authenticated(staff).merge(ViewAsGrant::HEADER => body.fetch("token"))

      put path, params: { settings: { stale_shift_hours: 20 }, expected_version: 1 }, headers: view_headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(body).to include("code" => "view_as_read_only")
      post "#{path}/wording_approval", params: { expected_version: 1 }, headers: view_headers, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(body).to include("code" => "view_as_read_only")

      expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
      expect(AuditLog.where(company_id: company.id,
        action: [ "timekeeping_policy#settings_updated", "timekeeping_policy#kiosk_wording_approved" ])).to be_empty
    end
  end
end
