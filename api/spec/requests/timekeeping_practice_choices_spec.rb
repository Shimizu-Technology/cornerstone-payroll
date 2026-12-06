# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping practice client and task choices", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Harbor Practice Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "harbor-practice-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-practice" })
  end
  let!(:other_company) do
    create(:company, organization: organization, name: "Lagoon Practice Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "lagoon-practice-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lagoon-practice" })
  end
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_pc_mgr", email: "mgr@demo-practice.example") }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_pc_acct", email: "acct@demo-practice.example") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_pc_admin", email: "admin@demo-practice.example") }
  let!(:employee) do
    TenantScope.with_company(company.id) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@demo-practice.example") }
  end
  let!(:worker) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_pc_worker", email: "ana@demo-practice.example") }
  let!(:link) do
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active", activated_at: 2.days.ago)
    end
  end

  let(:origin) { "https://#{company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }

  def staff_headers(user, target = company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => target.id.to_s)
  end

  def worker_headers
    bearer(worker.clerk_id, azp: origin, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s, "Origin" => origin)
  end

  def clock_in(key, practice_choice)
    post "/api/v1/employee/clock/in", params: { action_key: key, practice_choice: practice_choice }, as: :json, headers: worker_headers
  end

  def choice_id(kind, source_id)
    practice_choice(company, kind, source_id).id
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |k| ENV[k] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = "ana@demo-practice.example"
    example.run
  ensure
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
    end
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)
    CompanyAssignment.create!(user: manager, company: company)
    CompanyAssignment.create!(user: accountant, company: company)
    refresh_practice_choices!(company)
  end

  describe "starting new time under a client, category and task" do
    it "offers the mirrored choices to the worker, internal client first" do
      get "/api/v1/employee/clock", headers: worker_headers

      expect(response).to have_http_status(:ok)
      choices = response.parsed_body.fetch("practice_choices")
      expect(choices["clients"].map { |c| c["name"] }).to eq([ "Internal – Cornerstone", "Alpha Co" ])
      expect(choices["clients"].first["internal"]).to be(true)
      expect(choices["tasks"]).to contain_exactly(a_hash_including("name" => "Bank reconciliation", "category_id" => choice_id("category", 10).to_s))
      expect(choices["catalog"]).to include("revision" => "rev-1", "stale" => false)
    end

    it "omits practice choices for a company that hasn't refreshed" do
      in_company { TimekeepingPracticeChoiceSync.where(company_id: company.id).delete_all }

      get "/api/v1/employee/clock", headers: worker_headers

      expect(response.parsed_body.fetch("practice_choices")).to be_nil
    end

    it "records the client, category and task with the shift and shows them on the clock" do
      clock_in("pc-1", { client_id: choice_id("client", 2), category_id: choice_id("category", 10), task_id: choice_id("task", 20) })

      expect(response).to have_http_status(:created)
      recorded = response.parsed_body.dig("shift", "practice_choice")
      expect(recorded).to include("client_name" => "Alpha Co", "category_name" => "Bookkeeping", "task_name" => "Bank reconciliation",
                                  "client_status" => "active", "internal" => false, "catalog_revision" => "rev-1")
      in_company do
        shift = TimekeepingShift.sole
        attribution = TimekeepingWorkAttribution.sole
        expect(attribution).to have_attributes(shift_id: shift.id, punch_id: shift.punches.sole.id, client_source_id: 2, category_source_id: 10, task_source_id: 20,
                                               employee_id: employee.id, work_date: shift.clock_in_work_date)
      end

      get "/api/v1/employee/clock", headers: worker_headers
      expect(response.parsed_body.dig("active_shift", "practice_choice", "client_name")).to eq("Alpha Co")
    end

    it "lets staff use the internal work choice" do
      clock_in("pc-int", { client_id: choice_id("client", 1), category_id: choice_id("category", 11) })

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("shift", "practice_choice")).to include("client_name" => "Internal – Cornerstone", "internal" => true, "category_name" => "Meetings with Dafne")
    end

    it "still clocks in with no practice choice and records no attribution" do
      post "/api/v1/employee/clock/in", params: { action_key: "pc-none" }, as: :json, headers: worker_headers

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("shift", "practice_choice")).to be_nil
      expect(in_company { TimekeepingWorkAttribution.count }).to eq(0)
    end

    it "offers a client Tax added after the clock last refreshed, once choices are refreshed" do
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"] << { "id" => 3, "name" => "Gamma Co", "client_type" => "business", "system_kind" => nil, "status" => "active",
                           "status_effective_at" => nil, "merged_into_client_id" => nil, "current_client_id" => 3 }
      get "/api/v1/employee/clock", headers: worker_headers
      expect(response.parsed_body.dig("practice_choices", "clients").map { |c| c["name"] }).not_to include("Gamma Co")

      refresh_practice_choices!(company, feed)

      get "/api/v1/employee/clock", headers: worker_headers
      expect(response.parsed_body.dig("practice_choices", "clients").map { |c| c["name"] }).to include("Gamma Co")
      clock_in("pc-new", { client_id: choice_id("client", 3) })
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("shift", "practice_choice", "client_name")).to eq("Gamma Co")
    end

    it "keeps a replayed clock-in's recorded outcome even after Tax archives the client, and refuses the same key for a different pick" do
      pick = { client_id: choice_id("client", 2), category_id: choice_id("category", 10) }
      clock_in("pc-replay", pick)
      expect(response).to have_http_status(:created)
      first = response.parsed_body

      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1]["status"] = "archived"
      refresh_practice_choices!(company, feed)

      clock_in("pc-replay", pick)
      expect(response).to have_http_status(:created)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body).to eq(first)

      clock_in("pc-replay", { client_id: choice_id("client", 1), category_id: choice_id("category", 11) })
      expect(response).to have_http_status(:conflict)
      expect(in_company { [ TimekeepingShift.count, TimekeepingWorkAttribution.count ] }).to eq([ 1, 1 ])
    end
  end

  describe "an archived, merged or stale choice" do
    it "is refused with a clear conflict and starts no time, rather than being swapped or dropped" do
      pick = { client_id: choice_id("client", 2), category_id: choice_id("category", 10) }
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1]["status"] = "archived"
      refresh_practice_choices!(company, feed)

      clock_in("pc-arch", pick)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "work_choice_retired", "name" => "Alpha Co", "kind" => "client")
      expect(in_company { [ TimekeepingShift.count, TimekeepingPunch.count, TimekeepingWorkAttribution.count ] }).to eq([ 0, 0, 0 ])

      # The same key can be used again once the worker chooses a current client.
      clock_in("pc-arch", { client_id: choice_id("client", 1), category_id: choice_id("category", 11) })
      expect(response).to have_http_status(:created)
    end

    it "names the client a merged client now belongs to" do
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1].merge!("status" => "merged", "merged_into_client_id" => 1, "current_client_id" => 1)
      refresh_practice_choices!(company, feed)

      clock_in("pc-merged", { client_id: choice_id("client", 2) })

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "work_choice_merged")
      expect(response.parsed_body["replacement"]).to include("name" => "Internal – Cornerstone")
      expect(in_company { TimekeepingShift.count }).to eq(0)
    end

    it "refuses a deactivated category or task" do
      feed = work_choices_feed(revision: "rev-2")
      feed["tasks"][0]["is_active"] = false
      refresh_practice_choices!(company, feed)

      clock_in("pc-task", { client_id: choice_id("client", 2), category_id: choice_id("category", 10), task_id: choice_id("task", 20) })

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "work_choice_retired", "kind" => "task")
    end

    it "rejects a choice from another company, an unknown id and a task without a category" do
      refresh_practice_choices!(other_company)
      foreign = practice_choice(other_company, "client", 2).id

      clock_in("pc-foreign", { client_id: foreign })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_work_choice")

      clock_in("pc-bad", { client_id: "abc" })
      expect(response).to have_http_status(:unprocessable_entity)

      clock_in("pc-nocat", { client_id: choice_id("client", 2), task_id: choice_id("task", 20) })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("category_required_for_task")
      expect(in_company { TimekeepingShift.count }).to eq(0)
    end

    it "leaves work already recorded attributed as it was when Tax renames, archives or merges the choice later" do
      clock_in("pc-hist", { client_id: choice_id("client", 2), category_id: choice_id("category", 10), task_id: choice_id("task", 20) })
      expect(response).to have_http_status(:created)
      before = in_company { TimekeepingWorkAttribution.sole.attributes }

      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1].merge!("name" => "Alpha Holdings", "status" => "merged", "merged_into_client_id" => 1, "current_client_id" => 1)
      feed["categories"][0]["is_active"] = false
      feed["tasks"][0]["is_active"] = false
      refresh_practice_choices!(company, feed)

      get "/api/v1/employee/clock", headers: worker_headers
      recorded = response.parsed_body.dig("active_shift", "practice_choice")
      expect(recorded).to include("client_name" => "Alpha Co", "category_name" => "Bookkeeping", "task_name" => "Bank reconciliation",
                                  "client_status" => "merged", "category_status" => "archived", "task_status" => "archived")
      expect(in_company { TimekeepingWorkAttribution.sole.attributes }).to eq(before)
      expect(response.parsed_body.dig("active_shift", "status")).to eq("working")

      post "/api/v1/employee/clock/out", params: { action_key: "pc-hist-out", shift_id: response.parsed_body.dig("active_shift", "id") }, as: :json, headers: worker_headers
      expect(response).to have_http_status(:ok)
      expect(in_company { TimekeepingShift.sole }.status).to eq("completed")
    end
  end

  describe "attribution evidence" do
    before { clock_in("pc-ev", { client_id: choice_id("client", 2) }) }

    it "can't be changed or deleted, and the choice it points at can't be deleted" do
      statements = {
        "UPDATE timekeeping_work_attributions SET client_name_snapshot = 'x'" => /append-only/,
        "DELETE FROM timekeeping_work_attributions" => /append-only/,
        "DELETE FROM timekeeping_practice_choices" => /cannot be deleted/
      }
      TenantScope.as_system(reason: "spec") do
        statements.each do |sql, message|
          expect { ActiveRecord::Base.transaction(requires_new: true) { ActiveRecord::Base.connection.execute(sql) } }
            .to raise_error(ActiveRecord::StatementInvalid, message)
        end
      end
    end
  end

  describe "the staff console list and refresh" do
    it "shows every mirrored choice read-only to an authorized operator" do
      get "/api/v1/admin/timekeeping_practice_choices", headers: staff_headers(manager)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body["choices"].map { |c| c["name"] }).to include("Alpha Co", "Bookkeeping", "Bank reconciliation")
      expect(response.parsed_body.dig("master", "name")).to eq("Cornerstone Tax")
      expect(response.parsed_body["catalog"]).to include("status" => "succeeded")
    end

    it "refreshes from Tax on request and reports what changed" do
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1]["name"] = "Alpha Renamed"
      allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch).and_return(feed)

      post "/api/v1/admin/timekeeping_practice_choices/refresh", headers: staff_headers(manager)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("changed" => true)
      expect(response.parsed_body["choices"].map { |c| c["name"] }).to include("Alpha Renamed")
      expect(response.parsed_body.dig("catalog", "revision")).to eq("rev-2")
    end

    it "reports a Tax outage plainly and keeps the last choices" do
      allow_any_instance_of(TaxWorkHours::ChoicesClient).to receive(:fetch).and_raise(TaxWorkHours::Error.new("network", "Timeout"))

      post "/api/v1/admin/timekeeping_practice_choices/refresh", headers: staff_headers(manager)

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body["code"]).to eq("tax_network")
      get "/api/v1/admin/timekeeping_practice_choices", headers: staff_headers(manager)
      expect(response.parsed_body["catalog"]).to include("status" => "failed", "last_error_code" => "network", "revision" => "rev-1")
      expect(response.parsed_body["choices"].size).to eq(5)
    end

    it "is denied to staff without client administration and to another company, and is off when Phone clock is off" do
      get "/api/v1/admin/timekeeping_practice_choices", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/admin/timekeeping_practice_choices/refresh", headers: staff_headers(accountant)
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/timekeeping_practice_choices", headers: staff_headers(manager, other_company)
      expect(response).to have_http_status(:forbidden)

      CompanyAssignment.create!(user: manager, company: other_company)
      get "/api/v1/admin/timekeeping_practice_choices", headers: staff_headers(manager, other_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end

    it "has no way to edit a choice" do
      choice = practice_choice(company, "client", 2)
      %i[put patch delete].each do |verb|
        public_send(verb, "/api/v1/admin/timekeeping_practice_choices/#{choice.id}", headers: staff_headers(manager))
        expect(response).to have_http_status(:not_found)
      end
      post "/api/v1/admin/timekeeping_practice_choices", params: { name: "New" }, as: :json, headers: staff_headers(manager)
      expect(response).to have_http_status(:not_found)
    end
  end
end
