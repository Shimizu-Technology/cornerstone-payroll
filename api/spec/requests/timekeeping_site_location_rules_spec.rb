# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

# p3.03 (#876): administrators pin sites and set the phone clock-in location
# policy; the phone clock checks one reading at clock-in; a refused clock-in
# leads to an audited, reviewable recovery. Off by default everywhere.
RSpec.describe "Timekeeping site location rules", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  PIN = { latitude: "13.474500", longitude: "144.750500" }.freeze
  INSIDE = { status: "captured", latitude: 13.4746, longitude: 144.7506, accuracy_meters: 12 }.freeze
  # About 1.1 km north of the pin.
  OUTSIDE = { status: "captured", latitude: 13.4845, longitude: 144.7505, accuracy_meters: 10 }.freeze

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let!(:real_company) { create(:company, organization: organization, name: "Live Location Co", payroll_environment: "live") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Location Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-location-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-location-demo" })
  end
  let!(:sibling_company) do
    create(:company,
      organization: organization,
      name: "Sibling Location Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "sibling-location-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "sibling-location-demo" })
  end
  let!(:other_org_company) do
    create(:company,
      organization: other_organization,
      name: "Other Org Location Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-org-location-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-org-location-demo" })
  end

  let(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_loc_admin") }
  let(:other_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_org_company, name: "Otto Admin", clerk_id: "user_loc_other_admin")
  end
  let(:accountant) do
    create(:user, role: :accountant, organization: organization, company: company, name: "Abe Accountant", clerk_id: "user_loc_accountant")
  end
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.loc@demo-clock.example", clerk_id: "user_loc_supervisor")
  end
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:worker) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.loc@demo-clock.example", clerk_id: "user_loc_worker")
  end
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[ana sam].map { |name| "#{name}.loc@demo-clock.example" }.join(",")
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 7, 30))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    [ [ company, org_admin ], [ sibling_company, org_admin ], [ other_org_company, other_org_admin ] ].each do |target, actor|
      TenantScope.with_company(target.id) do
        ModuleSwitch.turn_on_for_demo!(target, Timekeeping::PhoneClock::SWITCH_KEY, actor: actor, expected_id: nil)
      end
    end
    TenantScope.with_company(company.id) do
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
    end
    CompanyAssignment.create!(user: accountant, company: company)
    CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
  end

  def headers_for(user, target_company: company, **claims)
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id, **claims))
  end

  def worker_headers
    bearer(worker.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def rules_path(suffix = "")
    "/api/v1/admin/timekeeping_location_rules#{suffix}"
  end

  # A site, a work category and a North review group with the supervisor as
  # reviewer; Ana is assigned to them.
  def setup_site!(pin: true)
    ids = {}
    post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Harbor Yard", code: "HY" }.to_json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:created), response.body
    ids[:site] = response.parsed_body.dig("site", "id")
    post "/api/v1/admin/timekeeping_assignments/work_categories", params: { name: "Kitchen", code: "KT" }.to_json, headers: headers_for(org_admin)
    ids[:category] = response.parsed_body.dig("work_category", "id")
    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "North", code: "N" }.to_json, headers: headers_for(org_admin)
    ids[:group] = response.parsed_body.dig("review_group", "id")
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
      params: { review_group_id: ids[:group], site_ids: [ ids[:site] ], primary_site_id: ids[:site], work_category_ids: [ ids[:category] ] }.to_json,
      headers: headers_for(org_admin)
    expect(response).to have_http_status(:ok), response.body
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ids[:group]}/reviewers",
      params: { user_id: supervisor.id }.to_json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:created), response.body

    if pin
      put rules_path("/sites/#{ids[:site]}/pin"), params: PIN.merge(radius_meters: 150, label: "Harbor Yard, Hagåtña").to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
    end
    ids
  end

  def set_policy!(enforcement, unavailable_action = "block")
    put rules_path("/policy"), params: { enforcement: enforcement, unavailable_action: unavailable_action }.to_json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:ok), response.body
  end

  def clock_in(ids, key, location: nil)
    body = { action_key: key, site_id: ids[:site], work_category_id: ids[:category] }
    body[:location] = location if location
    post "/api/v1/employee/clock/in", params: body.to_json, headers: worker_headers
  end

  def stored_text
    TenantScope.with_company(company.id) do
      [ TimekeepingPunch.all.map(&:metadata), TimekeepingClockAction.all.map(&:outcome_payload),
        AuditLog.where(company_id: company.id).map(&:metadata) ].to_json
    end
  end

  describe "defaults" do
    it "is off for a company with the phone clock on, so the clock asks for nothing and stores nothing" do
      ids = setup_site!(pin: false)

      get rules_path, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body["policy"]).to include("enforcement" => "off", "unavailable_action" => "block")
      expect(response.parsed_body["sites"].first["pin"]).to be_nil
      expect(TimekeepingLocationPolicy.where(company_id: company.id)).to be_empty

      get "/api/v1/employee/clock", headers: worker_headers
      expect(response.parsed_body).to include("location_rules" => nil)

      # Even a client that sends a reading gets the old behavior: nothing kept.
      clock_in(ids, "loc-off-in", location: OUTSIDE)
      expect(response).to have_http_status(:created), response.body
      expect(TenantScope.with_company(company.id) { TimekeepingPunch.last.metadata }).to eq({})
    end

    it "ignores a malformed location while the rules are off instead of refusing the clock-in" do
      ids = setup_site!(pin: false)

      [ "13.47,144.75", { status: "teleported" }, { status: "captured", latitude: "abc", longitude: 1, accuracy_meters: -4 } ].each_with_index do |location, index|
        clock_in(ids, "loc-off-bad-#{index}", location: location)
        expect(response).to have_http_status(:created), "#{location.inspect}: #{response.body}"
        expect(response.parsed_body.dig("punch", "location_check")).to be_nil
        post "/api/v1/employee/clock/out", params: { action_key: "loc-off-bad-#{index}-out" }.to_json, headers: worker_headers
        expect(response).to have_http_status(:ok), response.body
        travel 1.minute
      end
    end

    it "is unavailable while the phone clock is off, including on live companies" do
      get rules_path, headers: headers_for(org_admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      put rules_path("/policy"), params: { enforcement: "require", unavailable_action: "block" }.to_json,
        headers: headers_for(org_admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(TimekeepingLocationPolicy.count).to eq(0)
    end
  end

  describe "administrator configuration" do
    it "pins a site within bounds, requires a pin before turning rules on, and audits every change" do
      ids = setup_site!(pin: false)

      put rules_path("/policy"), params: { enforcement: "require", unavailable_action: "block" }.to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("site_pin_required")

      {
        { radius_meters: 10 } => "invalid_radius",
        { radius_meters: 3001 } => "invalid_radius",
        { radius_meters: "150m" } => "invalid_radius",
        { latitude: "91" } => "invalid_latitude",
        { longitude: "-181" } => "invalid_longitude",
        { latitude: "1e3" } => "invalid_latitude"
      }.each do |override, code|
        put rules_path("/sites/#{ids[:site]}/pin"), params: PIN.merge(radius_meters: 150).merge(override).to_json, headers: headers_for(org_admin)
        expect(response).to have_http_status(:unprocessable_content), override.inspect
        expect(response.parsed_body["code"]).to eq(code)
      end

      put rules_path("/sites/not-an-id/pin"), params: PIN.merge(radius_meters: 150).to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_site")

      delete rules_path("/sites/not-an-id/pin"), headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_site")

      put rules_path("/sites/#{ids[:site]}/pin"), params: PIN.merge(radius_meters: 150, label: "  Harbor Yard  ").to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("site", "pin")).to include(
        "latitude" => 13.4745, "longitude" => 144.7505, "radius_meters" => 150, "label" => "Harbor Yard", "set_by_name" => "Rosa Admin"
      )

      set_policy!("require", "flag")
      get rules_path, headers: headers_for(org_admin)
      expect(response.parsed_body["policy"]).to include("enforcement" => "require", "unavailable_action" => "flag", "updated_by_name" => "Rosa Admin")
      # The GPS accuracy allowance starts at today's 100 m and can go from 0 to 250 m.
      expect(response.parsed_body["policy"]).to include("accuracy_allowance_meters" => 100)
      expect(response.parsed_body["accuracy_allowance_bounds"]).to eq("min_meters" => 0, "max_meters" => 250, "default_meters" => 100)
      [ 251, -1, "75m", 1.5 ].each do |bad|
        put rules_path("/policy"), params: { enforcement: "require", unavailable_action: "flag", accuracy_allowance_meters: bad }.to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:unprocessable_content), bad.inspect
        expect(response.parsed_body["code"]).to eq("invalid_accuracy_allowance")
      end
      put rules_path("/policy"), params: { enforcement: "require", unavailable_action: "flag", accuracy_allowance_meters: 250 }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("policy", "accuracy_allowance_meters")).to eq(250)
      allowance_audit = AuditLog.where(company_id: company.id, action: "timekeeping_location_policy#update").order(:id).last
      expect(allowance_audit.metadata.dig("before", "accuracy_allowance_meters")).to eq(100)
      expect(allowance_audit.metadata.dig("after", "accuracy_allowance_meters")).to eq(250)
      # A save that leaves the allowance out keeps it.
      set_policy!("require", "flag")
      get rules_path, headers: headers_for(org_admin)
      expect(response.parsed_body.dig("policy", "accuracy_allowance_meters")).to eq(250)
      expect(response.parsed_body["can_manage"]).to be(true)

      delete rules_path("/sites/#{ids[:site]}/pin"), headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("last_site_pin")

      actions = AuditLog.where(company_id: company.id).pluck(:action)
      expect(actions).to include("timekeeping_site#set_location", "timekeeping_location_policy#update")

      set_policy!("off")
      delete rules_path("/sites/#{ids[:site]}/pin"), headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("site", "pin")).to be_nil
      expect(AuditLog.where(company_id: company.id).pluck(:action)).to include("timekeeping_site#clear_location")
    end

    it "refuses to archive the last pinned site while rules are on, like removing its pin" do
      ids = setup_site!
      post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Annex", code: "AX" }.to_json, headers: headers_for(org_admin)
      annex = response.parsed_body.dig("site", "id")
      set_policy!("require")

      post "/api/v1/admin/timekeeping_assignments/sites/#{ids[:site]}/archive", headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["code"]).to eq("last_site_pin")
      expect(TenantScope.with_company(company.id) { TimekeepingSite.find(ids[:site]) }).to be_active

      # An unpinned site archives freely; a second pin makes the first archivable.
      post "/api/v1/admin/timekeeping_assignments/sites/#{annex}/archive", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Depot", code: "DP" }.to_json, headers: headers_for(org_admin)
      depot = response.parsed_body.dig("site", "id")
      put rules_path("/sites/#{depot}/pin"), params: PIN.merge(radius_meters: 150).to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/timekeeping_assignments/sites/#{ids[:site]}/archive", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body

      # With the rules off the last pin can go too.
      set_policy!("off")
      post "/api/v1/admin/timekeeping_assignments/sites/#{depot}/archive", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
    end

    it "refuses staff without client configuration access, clients, supervisors and other organizations" do
      ids = setup_site!

      get rules_path, headers: headers_for(accountant)
      expect(response).to have_http_status(:forbidden)
      put rules_path("/policy"), params: { enforcement: "require", unavailable_action: "block" }.to_json, headers: headers_for(accountant)
      expect(response).to have_http_status(:forbidden)

      get rules_path, headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)

      put rules_path("/sites/#{ids[:site]}/pin"), params: PIN.merge(radius_meters: 400).to_json, headers: headers_for(other_org_admin)
      expect(response.status).to be_in([ 403, 404 ])

      # A site from another company is not found through this company.
      TenantScope.with_company(sibling_company.id) do
        @sibling_site = TimekeepingSite.create!(company: sibling_company, name: "Sibling Yard", created_by_user: org_admin)
      end
      put rules_path("/sites/#{@sibling_site.id}/pin"), params: PIN.merge(radius_meters: 400).to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found)
      expect(TenantScope.with_company(sibling_company.id) { @sibling_site.reload.latitude }).to be_nil

      expect(TenantScope.with_company(company.id) { TimekeepingSite.find(ids[:site]).geofence_radius_meters }).to eq(150)
      expect(TimekeepingLocationPolicy.count).to eq(0)
    end

    it "lets a Sign in as session read but never change the rules" do
      ids = setup_site!
      impersonated = headers_for(org_admin, act: { "sub" => "user_support" })

      get rules_path, headers: impersonated
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["can_manage"]).to be(false)

      put rules_path("/policy"), params: { enforcement: "require", unavailable_action: "block" }.to_json, headers: impersonated
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
      put rules_path("/sites/#{ids[:site]}/pin"), params: PIN.merge(radius_meters: 900).to_json, headers: impersonated
      expect(response).to have_http_status(:forbidden)
      delete rules_path("/sites/#{ids[:site]}/pin"), headers: impersonated
      expect(response).to have_http_status(:forbidden)
      get rules_path("/place_search"), params: { q: "Hagatna" }, headers: impersonated
      expect(response).to have_http_status(:forbidden)

      expect(TimekeepingLocationPolicy.count).to eq(0)
      expect(TenantScope.with_company(company.id) { TimekeepingSite.find(ids[:site]).geofence_radius_meters }).to eq(150)
    end

    it "searches places through the server with no provider key in the response, and falls back cleanly" do
      saved = ENV[Timekeeping::PlaceSearch::PROVIDER_ENV]
      ENV[Timekeeping::PlaceSearch::PROVIDER_ENV] = "nominatim"
      stub = stub_request(:get, %r{\Ahttps://nominatim\.openstreetmap\.org/search\?}).to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [ { "display_name" => "Hagåtña, Guam", "lat" => "13.4757", "lon" => "144.7489" } ].to_json
      )

      get rules_path("/place_search"), params: { q: "Hagatna" }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["results"]).to eq([ { "label" => "Hagåtña, Guam", "latitude" => 13.4757, "longitude" => 144.7489 } ])
      expect(stub).to have_been_requested.once

      get rules_path("/place_search.json"), params: { q: "Hagatna" }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:not_found)

      get rules_path("/place_search"), params: { q: "ab" }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content)

      ENV[Timekeeping::PlaceSearch::PROVIDER_ENV] = "off"
      get rules_path("/place_search"), params: { q: "Hagatna" }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body["code"]).to eq("place_search_unavailable")
    ensure
      ENV[Timekeeping::PlaceSearch::PROVIDER_ENV] = saved
    end
  end

  describe "phone clock-in under the rules" do
    it "lets an on-site clock-in through and keeps the result, not the coordinates" do
      ids = setup_site!
      set_policy!("require")

      get "/api/v1/employee/clock", headers: worker_headers
      rules = response.parsed_body["location_rules"]
      expect(rules).to include("enforcement" => "require", "unavailable_action" => "block", "pinned_site_ids" => [ ids[:site].to_s ])
      expect(rules["notice"]).to include("once, when you clock in")

      clock_in(ids, "loc-in-1", location: INSIDE)
      expect(response).to have_http_status(:created), response.body
      check = response.parsed_body.dig("punch", "location_check")
      expect(check).to include("result" => "inside", "decision" => "allowed", "site_id" => ids[:site].to_s,
        "site_name" => "Harbor Yard", "radius_meters" => 150, "accuracy_meters" => 12)
      expect(check["distance_meters"]).to be < 30
      expect(stored_text).not_to include("13.4746", "144.7506")
    end

    it "refuses an off-site clock-in with evidence and a recovery path, and replays the same answer" do
      ids = setup_site!
      set_policy!("require")

      clock_in(ids, "loc-out-1", location: OUTSIDE)
      expect(response).to have_http_status(:conflict)
      body = response.parsed_body
      expect(body["code"]).to eq("location_outside_site")
      expect(body["error"]).to match(/about 1\d{3} m from Harbor Yard/)
      expect(body["location_check"]).to include("result" => "outside", "decision" => "blocked", "radius_meters" => 150)
      expect(body["recovery"]).to eq("recovery_kind" => "outage_shift", "recovery_source" => "location_blocked")
      expect(TenantScope.with_company(company.id) { TimekeepingShift.count }).to eq(0)
      expect(TenantScope.with_company(company.id) { TimekeepingClockAction.where(outcome_kind: "rejected").count }).to eq(1)

      clock_in(ids, "loc-out-1", location: INSIDE)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("location_outside_site")
      expect(stored_text).not_to include("13.4845")
    end

    it "handles refused and unavailable locations by the employer's choice" do
      ids = setup_site!
      set_policy!("require", "block")

      clock_in(ids, "loc-refused", location: { status: "refused" })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "location_refused")
      expect(response.parsed_body["error"]).to include("Allow location")

      clock_in(ids, "loc-missing")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "location_unavailable")
      expect(response.parsed_body.dig("location_check", "reason")).to eq("not_sent")

      clock_in(ids, "loc-vague", location: INSIDE.merge(accuracy_meters: 900))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.dig("location_check", "reason")).to eq("low_accuracy")

      set_policy!("require", "flag")
      clock_in(ids, "loc-timeout", location: { status: "unavailable", reason: "timeout" })
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("punch", "location_check")).to include(
        "result" => "unavailable", "reason" => "timeout", "decision" => "allowed_flagged"
      )
    end

    it "treats a coarse cell or IP reading as unavailable instead of rejecting it" do
      ids = setup_site!
      set_policy!("require", "block")

      clock_in(ids, "loc-coarse", location: INSIDE.merge(accuracy_meters: 250_000))
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "location_unavailable")
      expect(response.parsed_body.dig("location_check", "reason")).to eq("low_accuracy")
      expect(response.parsed_body.dig("recovery", "recovery_source")).to eq("location_blocked")

      set_policy!("require", "flag")
      clock_in(ids, "loc-coarse-flag", location: INSIDE.merge(accuracy_meters: 250_000))
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("punch", "location_check")).to include(
        "result" => "unavailable", "reason" => "low_accuracy", "decision" => "allowed_flagged"
      )
      post "/api/v1/employee/clock/out", params: { action_key: "loc-coarse-flag-out" }.to_json, headers: worker_headers
      travel 1.minute

      set_policy!("flag")
      clock_in(ids, "loc-coarse-mode-flag", location: INSIDE.merge(accuracy_meters: 20_000_000))
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("punch", "location_check")).to include("reason" => "low_accuracy", "decision" => "allowed_flagged")
      post "/api/v1/employee/clock/out", params: { action_key: "loc-coarse-mode-flag-out" }.to_json, headers: worker_headers
      travel 1.minute

      clock_in(ids, "loc-absurd", location: INSIDE.merge(accuracy_meters: 20_050_001))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_location")
    end

    describe "a worker assigned to some sites in a company with several pinned sites" do
      def create_site!(name, code)
        post "/api/v1/admin/timekeeping_assignments/sites", params: { name: name, code: code }.to_json, headers: headers_for(org_admin)
        expect(response).to have_http_status(:created), response.body
        response.parsed_body.dig("site", "id")
      end

      def pin_site!(site_id, latitude:, longitude:)
        put rules_path("/sites/#{site_id}/pin"), params: { latitude: latitude, longitude: longitude, radius_meters: 150 }.to_json,
          headers: headers_for(org_admin)
        expect(response).to have_http_status(:ok), response.body
      end

      def clock_in_without_site(key, location:)
        post "/api/v1/employee/clock/in", params: { action_key: key, location: location }.to_json, headers: worker_headers
      end

      it "judges a blank-site clock-in against the worker's own sites, not whichever pinned site they stand at" do
        ids = setup_site!
        other_department_site = create_site!("Depot", "DP")
        pin_site!(other_department_site, latitude: "13.484500", longitude: "144.750500")
        set_policy!("require", "block")

        get "/api/v1/employee/clock", headers: worker_headers
        expect(response.parsed_body.dig("location_rules", "pinned_site_ids")).to eq([ ids[:site].to_s ])

        # Standing at the unassigned Depot with no site chosen does not pass.
        clock_in_without_site("loc-multi-depot", location: OUTSIDE)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "location_outside_site")
        expect(response.parsed_body.dig("location_check", "site_id")).to eq(ids[:site].to_s)

        clock_in_without_site("loc-multi-home", location: INSIDE)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("punch", "location_check")).to include("result" => "inside", "site_id" => ids[:site].to_s)
      end

      it "does not hold a worker assigned only to an unpinned site to another department's pinned site" do
        ids = setup_site!(pin: false)
        other_department_site = create_site!("Depot", "DP")
        pin_site!(other_department_site, latitude: "13.484500", longitude: "144.750500")
        set_policy!("require", "block")

        get "/api/v1/employee/clock", headers: worker_headers
        expect(response.parsed_body.dig("location_rules", "pinned_site_ids")).to eq([])

        clock_in_without_site("loc-multi-unpinned", location: { status: "refused" })
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("punch", "location_check")).to include("result" => "no_site_pin", "decision" => "allowed")

        post "/api/v1/employee/clock/out", params: { action_key: "loc-multi-unpinned-out" }.to_json, headers: worker_headers
        travel 1.minute
        clock_in(ids, "loc-multi-unpinned-choice", location: OUTSIDE)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("punch", "location_check")).to include("result" => "no_site_pin")
      end

      it "falls back to every active pinned site for a worker with no assigned sites" do
        ids = setup_site!
        TenantScope.with_company(company.id) do
          TimekeepingWorkerAssignment.active.where(employee_id: employee.id).update_all(status: "superseded", superseded_at: Time.current, superseded_by_user_id: org_admin.id)
        end
        set_policy!("require", "block")

        get "/api/v1/employee/clock", headers: worker_headers
        expect(response.parsed_body.dig("location_rules", "pinned_site_ids")).to eq([ ids[:site].to_s ])
        clock_in_without_site("loc-unassigned-in", location: INSIDE)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("punch", "location_check")).to include("result" => "inside")
      end
    end

    it "flags but never blocks in flag mode, and checks nothing at a site without a pin" do
      ids = setup_site!
      set_policy!("flag")

      clock_in(ids, "loc-flag-out", location: OUTSIDE)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("punch", "location_check")).to include("result" => "outside", "decision" => "allowed_flagged")
      post "/api/v1/employee/clock/out", params: { action_key: "loc-flag-out-out" }.to_json, headers: worker_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("punch", "location_check")).to be_nil

      # Pins are per site: an unpinned site isn't checked even under require.
      post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Annex", code: "AX" }.to_json, headers: headers_for(org_admin)
      annex = response.parsed_body.dig("site", "id")
      put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
        params: { review_group_id: ids[:group], site_ids: [ ids[:site], annex ], primary_site_id: ids[:site], work_category_ids: [ ids[:category] ] }.to_json,
        headers: headers_for(org_admin)
      set_policy!("require")
      travel 1.minute
      clock_in(ids.merge(site: annex), "loc-annex", location: { status: "refused" })
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("punch", "location_check")).to include("result" => "no_site_pin", "decision" => "allowed")
    end

    it "rejects a malformed reading instead of treating it as unavailable" do
      ids = setup_site!
      set_policy!("require")

      [ { status: "captured", latitude: "abc", longitude: 144.75, accuracy_meters: 5 },
        { status: "teleported" },
        "13.47,144.75",
        { status: "captured", latitude: 13.47, longitude: 144.75, accuracy_meters: -1 } ].each_with_index do |location, index|
        clock_in(ids, "loc-bad-#{index}", location: location)
        expect(response).to have_http_status(:unprocessable_content), location.inspect
        expect(response.parsed_body["code"]).to eq("invalid_location")
      end
      expect(TenantScope.with_company(company.id) { TimekeepingClockAction.count }).to eq(0)
    end
  end

  describe "recovering time a location rule refused" do
    it "records the actual worked time for review, which the supervisor sees with the refused attempts" do
      ids = setup_site!
      set_policy!("require")

      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 8, 2)) do
        clock_in(ids, "loc-blocked", location: OUTSIDE)
        expect(response).to have_http_status(:conflict)
      end

      travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 16, 45)) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "loc-recover-1",
            recovery_kind: "outage_shift",
            recovery_source: "location_blocked",
            reason: "Phone put me outside the yard; I was at the loading dock all day",
            clocked_in_at: "2026-12-06T08:00:00+10:00",
            clocked_out_at: "2026-12-06T16:30:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("recovery", "recovery_source")).to eq("location_blocked")
        expect(response.parsed_body.dig("shift", "entry_source")).to eq("manual_recovery")
      end
      expect(AuditLog.where(company_id: company.id, action: "timekeeping_phone_clock#manual_recovery")).to exist

      get "/api/v1/supervisor/timekeeping_reviews", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok), response.body
      row = response.parsed_body["shifts"].sole
      expect(row["location_flagged"]).to be(true)
      expect(row["recovery_events"].sole["recovery_source"]).to eq("location_blocked")
      attempt = row["location_block_attempts"].sole
      expect(attempt["code"]).to eq("location_outside_site")
      expect(attempt["location_check"]).to include("result" => "outside", "radius_meters" => 150)
      expect(response.body).not_to include("13.4845")
      expect(response.body).not_to match(/pay_rate|hourly_rate|gross|net_pay/i)
    end

    it "includes location-flagged shifts in exceptions_only review filtering while excluding ordinary shifts" do
      ids = setup_site!
      set_policy!("flag")

      # Short on-site shift with no exceptions.
      clock_in(ids, "loc-clean-in", location: INSIDE)
      expect(response).to have_http_status(:created), response.body
      clean_shift_id = response.parsed_body.dig("shift", "id")
      travel 30.minutes
      post "/api/v1/employee/clock/out", params: { action_key: "loc-clean-out" }.to_json, headers: worker_headers
      expect(response).to have_http_status(:ok), response.body

      travel 15.minutes

      # Short off-site shift allowed in flag mode: location_flagged is the only exception.
      clock_in(ids, "loc-flagged-in", location: OUTSIDE)
      expect(response).to have_http_status(:created), response.body
      flagged_shift_id = response.parsed_body.dig("shift", "id")
      travel 30.minutes
      post "/api/v1/employee/clock/out", params: { action_key: "loc-flagged-out" }.to_json, headers: worker_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/supervisor/timekeeping_reviews", params: { exceptions_only: "true" }, headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok), response.body
      shifts = response.parsed_body["shifts"]
      expect(shifts.map { |s| s["id"] }).to eq([ flagged_shift_id ])
      expect(shifts.sole).to include("location_flagged" => true, "has_exceptions" => true)
      expect(shifts.map { |s| s["id"] }).not_to include(clean_shift_id)
    end

    it "offers the location-blocked source only for a whole shift while the rules are on" do
      ids = setup_site!
      payload = {
        recovery_kind: "outage_shift", recovery_source: "location_blocked", reason: "Location refused",
        clocked_in_at: "2026-12-05T08:00:00+10:00", clocked_out_at: "2026-12-05T16:00:00+10:00"
      }

      post "/api/v1/employee/clock/recoveries", params: payload.merge(action_key: "loc-rec-off").to_json, headers: worker_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("location_rules_off")

      set_policy!("require")
      post "/api/v1/employee/clock/recoveries",
        params: payload.merge(action_key: "loc-rec-mco", recovery_kind: "missed_clock_out", shift_id: "1").to_json, headers: worker_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_recovery_source")
      expect(TenantScope.with_company(company.id) { TimekeepingRecoveryEvent.count }).to eq(0)
      expect(ids[:site]).to be_present
    end
  end

  describe "time supervisor" do
    it "reads its own company's rules and nothing else" do
      setup_site!
      set_policy!("flag")

      get "/api/v1/supervisor/location_rules", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      body = response.parsed_body
      expect(body).to include("can_manage" => false, "place_search_available" => false)
      expect(body["policy"]["enforcement"]).to eq("flag")
      expect(body["sites"].sole.dig("pin", "radius_meters")).to eq(150)

      get "/api/v1/supervisor/location_rules", headers: headers_for(supervisor, target_company: sibling_company)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("company_context_unavailable")

      put rules_path("/policy"), params: { enforcement: "off", unavailable_action: "block" }.to_json, headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      expect(TimekeepingLocationPolicy.find_by(company_id: company.id).enforcement).to eq("flag")
    end
  end
end
