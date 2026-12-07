# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::AccountingHandoffMeasurements", type: :request do
  let(:path) { "/api/v1/admin/accounting_handoff_measurements" }

  let!(:organization) { create(:organization, status: "active") }
  let!(:other_organization) { create(:organization, status: "active") }
  let!(:company_a) { create(:company, organization: organization, name: "Harbor Lane Bakery") }
  let!(:company_b) { create(:company, organization: organization, name: "Tidepool Hardware") }
  let!(:demo_company) do
    create(:company, organization: organization, name: "Coral Demo Co", payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "rekeying-demo" })
  end
  let!(:foreign_company) { create(:company, organization: other_organization, name: "Other Firm Client") }

  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company_a, name: "Admin Operator") }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company_a, name: "Assigned Accountant") }
  let!(:client_user) { create(:user, :with_client_assignment, role: :client, organization: organization, company: company_a) }
  let!(:foreign_admin) { create(:user, role: :org_admin, organization: other_organization, company: foreign_company) }

  let!(:run_a) { create(:pay_period, :committed, company: company_a, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }
  let!(:run_b) { create(:pay_period, :committed, company: company_b) }
  let!(:draft_a) { create(:pay_period, company: company_a, status: "draft") }

  before do
    create(:company_assignment, user: accountant, company: company_a)
    register_import_on!(company_a, org_admin)
    register_import_on!(company_b, org_admin)
    ModuleSwitch.turn_on_for_demo!(demo_company, ModuleSwitch::REGISTER_IMPORT_KEY, actor: org_admin, expected_id: nil)
    act_as(org_admin)
  end

  def act_as(user)
    @acting_user = user
    allow_any_instance_of(Api::V1::Admin::AccountingHandoffMeasurementsController).to receive(:current_user) { User.find(@acting_user.id) }
  end

  def log!(company, minutes, errors = 0, **extra)
    AccountingHandoffMeasurement.create!(company: company, minutes_spent: minutes, error_count: errors,
      recorded_by: org_admin, recorded_at: Time.current, **extra)
  end

  def json
    response.parsed_body
  end

  describe "access" do
    it "forbids client users on every endpoint" do
      measurement = log!(company_a, 30)
      act_as(client_user)

      get path
      expect(response).to have_http_status(:forbidden)
      get "#{path}/availability"
      expect(response).to have_http_status(:forbidden)
      post path, params: { company_id: company_a.id, minutes_spent: 30 }
      expect(response).to have_http_status(:forbidden)
      delete "#{path}/#{measurement.id}"
      expect(response).to have_http_status(:forbidden)
      expect(AccountingHandoffMeasurement.count).to eq(1)
    end

    it "refuses companies outside the staff member's access" do
      post path, params: { company_id: foreign_company.id, minutes_spent: 30 }
      expect(response).to have_http_status(:not_found)

      act_as(accountant)
      post path, params: { company_id: company_b.id, minutes_spent: 30 }
      expect(response).to have_http_status(:not_found)
      get path, params: { company_id: company_b.id }
      expect(response).to have_http_status(:not_found)
      expect(AccountingHandoffMeasurement.count).to eq(0)
    end

    it "re-checks access inside the lock and saves nothing when it changed" do
      allow(CompanyStaffAccess).to receive(:active_staff_for_company?).and_return(false)

      post path, params: { company_id: company_a.id, minutes_spent: 30 }

      expect(response).to have_http_status(:forbidden)
      expect(json["code"]).to eq("company_context_unavailable")
      expect(AccountingHandoffMeasurement.count).to eq(0)
    end
  end

  describe "POST" do
    it "logs a session against a committed run, recording the staff member and an audit entry" do
      expect do
        post path, params: { measurement: { company_id: company_a.id, pay_period_id: run_a.id, minutes_spent: 55,
          error_count: 2, error_notes: "Two memo lines keyed to the wrong class" } }
      end.to change(AuditLog.where(action: "accounting_handoff_measurements#create"), :count).by(1)

      expect(response).to have_http_status(:created), response.body
      measurement = AccountingHandoffMeasurement.find(json.dig("data", "id"))
      expect(measurement).to have_attributes(company_id: company_a.id, pay_period_id: run_a.id, minutes_spent: 55,
        error_count: 2, target_system: "quickbooks", recorded_by_id: org_admin.id)
    end

    it "defaults errors to zero and accepts a session without a pay period" do
      post path, params: { company_id: company_a.id, minutes_spent: 20 }

      expect(response).to have_http_status(:created), response.body
      expect(AccountingHandoffMeasurement.last).to have_attributes(error_count: 0, pay_period_id: nil)
    end

    it "rejects zero or negative minutes and negative error counts" do
      [
        { minutes_spent: 0 },
        { minutes_spent: -15 },
        { minutes_spent: "" },
        { minutes_spent: 30, error_count: -1 },
        { minutes_spent: 30, error_count: "2.5" }
      ].each do |payload|
        post path, params: { company_id: company_a.id }.merge(payload)
        expect(response).to have_http_status(:unprocessable_entity), "#{payload.inspect} -> #{response.status}"
      end
      expect(AccountingHandoffMeasurement.count).to eq(0)
    end

    it "refuses another client's pay period as not found and an uncommitted one as invalid" do
      post path, params: { company_id: company_a.id, pay_period_id: run_b.id, minutes_spent: 30 }
      expect(response).to have_http_status(:not_found)

      post path, params: { company_id: company_a.id, pay_period_id: "abc", minutes_spent: 30 }
      expect(response).to have_http_status(:not_found)

      post path, params: { company_id: company_a.id, pay_period_id: draft_a.id, minutes_spent: 30 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to include("committed payroll")
      expect(AccountingHandoffMeasurement.count).to eq(0)
    end

    it "refuses ids beyond the bigint range without a server error" do
      post path, params: { company_id: company_a.id, pay_period_id: "9223372036854775808", minutes_spent: 30 }
      expect(response).to have_http_status(:not_found)

      post path, params: { company_id: "9223372036854775808", minutes_spent: 30 }
      expect(response).to have_http_status(:unprocessable_entity)

      delete "#{path}/9223372036854775808"
      expect(response).to have_http_status(:not_found)

      get path, params: { company_id: "9223372036854775808" }
      expect(response).to have_http_status(:unprocessable_entity)
      get path, params: { active_company_id: "9999999999999999999" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(AccountingHandoffMeasurement.count).to eq(0)
    end

    it "refuses array or object values instead of silently dropping them" do
      post path, params: { measurement: { company_id: company_a.id, pay_period_id: [ run_a.id ], minutes_spent: 30 } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to eq("Pay period must be a single value")

      post path, params: { company_id: company_a.id, minutes_spent: { value: 30 } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      get path, params: { company_id: [ company_a.id ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(AccountingHandoffMeasurement.count).to eq(0)
    end

    it "refuses logging while payroll.register_import is off" do
      register_import_off!(company_a, org_admin)

      post path, params: { company_id: company_a.id, minutes_spent: 30 }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["code"]).to eq("register_import_off")
      expect(AccountingHandoffMeasurement.count).to eq(0)
    end

    it "takes the canonical lock chain through ModuleSwitch.with_open_locks" do
      expect(ModuleSwitch).to receive(:with_open_locks)
        .with(having_attributes(id: company_a.id), [ ModuleSwitch::REGISTER_IMPORT_KEY ], hash_including(expected_organization_id: organization.id))
        .and_call_original

      post path, params: { company_id: company_a.id, minutes_spent: 30 }
      expect(response).to have_http_status(:created)
    end
  end

  describe "DELETE" do
    it "removes a logged session while the switch is on and keeps it while off" do
      keep = log!(company_a, 30)
      remove = log!(company_a, 40)

      expect do
        delete "#{path}/#{remove.id}"
      end.to change(AuditLog.where(action: "accounting_handoff_measurements#destroy", record_id: remove.id), :count).by(1)
      expect(response).to have_http_status(:no_content)
      expect(AccountingHandoffMeasurement.pluck(:id)).to eq([ keep.id ])
      audit = AuditLog.find_by!(action: "accounting_handoff_measurements#destroy")
      expect(audit).to have_attributes(company_id: company_a.id, user_id: org_admin.id)
      expect(audit.metadata).to include("minutes_spent" => 40)

      register_import_off!(company_a, org_admin)
      delete "#{path}/#{keep.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["code"]).to eq("register_import_off")
      expect(AccountingHandoffMeasurement.exists?(keep.id)).to be(true)
    end

    it "hides another firm's session" do
      foreign = AccountingHandoffMeasurement.create!(company: foreign_company, minutes_spent: 10,
        recorded_by: foreign_admin, recorded_at: Time.current)

      delete "#{path}/#{foreign.id}"

      expect(response).to have_http_status(:not_found)
      expect(AccountingHandoffMeasurement.exists?(foreign.id)).to be(true)
    end
  end

  describe "GET firm summary" do
    before do
      # Harbor Lane: odd count. 10, 20, 40 -> median 20, mean 23.3, 70 min.
      log!(company_a, 10, 0, pay_period: run_a)
      log!(company_a, 20, 2)
      log!(company_a, 40, 0)
      # Tidepool: even count. 15, 25, 30, 50 -> median 27.5, mean 30.0, 120 min.
      log!(company_b, 15, 1)
      log!(company_b, 25, 0)
      log!(company_b, 30, 0)
      log!(company_b, 50, 0)
      # Demo sessions never reach live totals.
      log!(demo_company, 100, 5)
      log!(demo_company, 200, 0)
    end

    it "computes live firm metrics and per-client breakdowns excluding demo companies" do
      get path

      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("summary", "live")).to eq(
        "runs_logged" => 7, "median_minutes" => 25.0, "mean_minutes" => 27.1, "total_minutes" => 190,
        "total_hours" => 3.17, "total_errors" => 3, "runs_with_errors" => 2, "error_rate" => 0.2857,
        "errors_per_run" => 0.43
      )
      expect(json.dig("summary", "demo")).to be_nil
      expect(json.dig("summary", "demo_runs_logged")).to eq(2)

      by_client = json["by_client"].index_by { |row| row["company_name"] }
      expect(by_client.keys).to eq([ "Harbor Lane Bakery", "Tidepool Hardware" ])
      expect(by_client["Harbor Lane Bakery"]).to include("demo" => false, "runs_logged" => 3, "median_minutes" => 20.0,
        "mean_minutes" => 23.3, "total_hours" => 1.17, "total_errors" => 2, "error_rate" => 0.3333)
      expect(by_client["Tidepool Hardware"]).to include("runs_logged" => 4, "median_minutes" => 27.5,
        "mean_minutes" => 30.0, "total_hours" => 2.0, "total_errors" => 1, "error_rate" => 0.25)

      expect(json["sessions"].size).to eq(7)
      expect(json["sessions"].pluck("demo").uniq).to eq([ false ])
      with_run = json["sessions"].find { |session| session.dig("pay_period", "id") == run_a.id }
      expect(with_run).to include("company_name" => "Harbor Lane Bakery", "target_system_label" => "QuickBooks",
        "recorded_by_name" => "Admin Operator")
      expect(with_run["pay_period"]).to include("pay_date" => "2026-11-20")
    end

    it "adds demo totals, rows and badges only when asked, leaving live totals unchanged" do
      get path, params: { include_demo: "true" }

      expect(json.dig("summary", "live", "runs_logged")).to eq(7)
      expect(json.dig("summary", "demo")).to include("runs_logged" => 2, "median_minutes" => 150.0, "mean_minutes" => 150.0,
        "total_hours" => 5.0, "total_errors" => 5, "error_rate" => 0.5)
      demo_row = json["by_client"].find { |row| row["company_id"] == demo_company.id }
      expect(demo_row).to include("demo" => true, "runs_logged" => 2)
      expect(json["sessions"].count { |session| session["demo"] }).to eq(2)
      expect(json.dig("meta", "filters", "include_demo")).to be(true)
    end

    it "shows the demo company's own metrics when it is selected" do
      get path, params: { company_id: demo_company.id }

      expect(json.dig("summary", "live", "runs_logged")).to eq(0)
      expect(json.dig("summary", "live", "median_minutes")).to be_nil
      expect(json.dig("summary", "demo", "runs_logged")).to eq(2)
      expect(json["by_client"].pluck("company_id")).to eq([ demo_company.id ])
    end

    it "filters by client and rejects an unknown accounting system" do
      get path, params: { company_id: company_b.id }
      expect(json.dig("summary", "live")).to include("runs_logged" => 4, "median_minutes" => 27.5)

      get path, params: { company_id: company_b.id, include_demo: "true" }
      expect(json.dig("summary", "demo")).to be_nil
      expect(json.dig("summary", "demo_runs_logged")).to eq(0)

      get path, params: { target_system: "other" }
      expect(json.dig("summary", "live", "runs_logged")).to eq(0)

      get path, params: { target_system: "sage" }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "keeps logged sessions readable after the switch is turned off" do
      register_import_off!(company_a, org_admin)

      get path, headers: { "X-Company-Id" => company_a.id.to_s }

      expect(json.dig("summary", "live", "runs_logged")).to eq(7)
      company_row = json.dig("meta", "companies").find { |company| company["id"] == company_a.id }
      expect(company_row).to include("can_log" => false, "has_measurements" => true)
      expect(json.dig("meta", "active_company")).to include("id" => company_a.id, "can_log" => false, "pay_periods" => [])
    end

    it "returns the active client's committed runs for the log form" do
      get path, headers: { "X-Company-Id" => company_a.id.to_s }

      active = json.dig("meta", "active_company")
      expect(active).to include("id" => company_a.id, "can_log" => true, "demo" => false)
      expect(active["pay_periods"].pluck("id")).to eq([ run_a.id ])

      get path, params: { active_company_id: company_b.id }
      expect(json.dig("meta", "active_company", "pay_periods").pluck("id")).to eq([ run_b.id ])
    end

    it "never shows the name of a recorder who is no longer in the client's organization" do
      mover = create(:user, role: :manager, organization: organization, company: company_a, name: "Departed Reviewer")
      moved = AccountingHandoffMeasurement.create!(company: company_a, minutes_spent: 12, recorded_by: mover, recorded_at: Time.current)
      mover.update_columns(organization_id: other_organization.id)

      get path

      expect(response.body).not_to include("Departed Reviewer")
      expect(response.body).not_to include(mover.email)
      session = json["sessions"].find { |row| row["id"] == moved.id }
      expect(session).to include("recorded_by_name" => nil)
      expect(session).not_to have_key("recorded_by_id")
    end

    it "does not show another organization's sessions" do
      AccountingHandoffMeasurement.create!(company: foreign_company, minutes_spent: 999, recorded_by: foreign_admin,
        recorded_at: Time.current)

      get path, params: { include_demo: "true" }

      expect(json["sessions"].pluck("company_id")).not_to include(foreign_company.id)
      expect(json.dig("summary", "live", "runs_logged")).to eq(7)
    end

    it "uses a fixed number of queries regardless of clients and sessions" do
      count_queries = lambda do
        queries = 0
        counter = lambda do |*, payload|
          queries += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) || payload[:cached]
        end
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
          get path, params: { include_demo: "true" }, headers: { "X-Company-Id" => company_a.id.to_s }
        end
        expect(response).to have_http_status(:ok)
        queries
      end

      count_queries.call # warm up per-process caches
      baseline = count_queries.call
      3.times do |index|
        extra = create(:company, organization: organization, name: "Extra Client #{index}")
        register_import_on!(extra, User.find(org_admin.id))
        extra_run = create(:pay_period, :committed, company: extra)
        2.times { |offset| log!(extra, 10 + offset, offset, pay_period: extra_run) }
      end
      mover = create(:user, role: :manager, organization: organization, company: company_a)
      AccountingHandoffMeasurement.create!(company: company_b, minutes_spent: 5, recorded_by: mover, recorded_at: Time.current)

      expect(count_queries.call).to eq(baseline)
    end
  end

  describe "GET availability" do
    it "is true while a client has the switch on, and stays true for retained sessions after switch-off" do
      get "#{path}/availability"
      expect(json["available"]).to be(true)

      [ company_a, company_b ].each { |company| register_import_off!(company, org_admin) }
      ModuleSwitch.turn_off!(demo_company, ModuleSwitch::REGISTER_IMPORT_KEY, actor: org_admin,
        expected_id: CompanyModuleSwitch.open.find_by!(company_id: demo_company.id).id, reason: "Demo done")
      get "#{path}/availability"
      expect(json["available"]).to be(false)

      log!(company_a, 30)
      get "#{path}/availability"
      expect(json["available"]).to be(true)
    end

    it "is false for a firm with no switch on and no sessions" do
      act_as(foreign_admin)

      get "#{path}/availability"

      expect(json["available"]).to be(false)
    end
  end
end
