# frozen_string_literal: true

require "rails_helper"

# p1.08 B5: the company timekeeping policy API (defaults-policy-research-memo 3, 5.2).
RSpec.describe "Timekeeping policy settings", type: :request do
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
    expect(body.fetch("kiosk_wording")).to include("approved" => false, "required_for_switch_on" => true, "revision" => "revision-5")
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
    post "#{path}/wording_approval", params: { expected_version: 1, note: "Dafne confirmed by email" }, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(body.fetch("kiosk_wording")).to include("approved" => true, "note" => "Dafne confirmed by email",
      "approved_by" => { "id" => org_admin.id, "name" => org_admin.name })
    expect(AuditLog.where(company_id: company.id, action: "timekeeping_policy#kiosk_wording_approved").count).to eq(1)

    post "#{path}/wording_approval", params: { expected_version: 2, approved: false }, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(body.fetch("kiosk_wording")).to include("approved" => false, "approved_by" => nil)
    expect(body.fetch("version")).to eq(3)
  end

  it "refuses staff without client administration access" do
    sign_in(accountant)
    get path, headers: headers
    expect(response).to have_http_status(:forbidden)
    put_settings({ stale_shift_hours: 20 })
    expect(response).to have_http_status(:forbidden)
    expect(TimekeepingPolicySetting.where(company_id: company.id)).to be_empty
  end
end
