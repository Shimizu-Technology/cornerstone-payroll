# frozen_string_literal: true

require "rails_helper"

# AP-1 Phase 3 acceptance on real companies. A real, active company running
# live payroll gets clock rules, hours alerts, work category switches,
# ordinary-shift auto-approval and reversible review batches only once an
# admin turns on timekeeping.clock_rules for it, on top of Phone clock and
# cutoff notices (Timekeeping::ClockRules.opted_in?). Until then, and again
# once it is turned off, the company runs exactly as before, whatever rule
# rows exist. Staff reviewers and the company's own client managers see the
# same alerts and batches; a client manager never reaches another company.
RSpec.describe "Clock rules for a real company that opts in", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:key) { ModuleSwitch::CLOCK_RULES_KEY }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Acceptance Co", payroll_environment: "live", subdomain_slug: "acceptance-co")
  end
  let!(:neighbor) do
    create(:company, organization: organization, name: "Neighbor Co", payroll_environment: "live", subdomain_slug: "neighbor-co")
  end
  # Phone clock only (Cornerstone Tax's shape), for the activation order check.
  let!(:phone_only) do
    create(:company, organization: organization, name: "Phone Only Co", payroll_environment: "live", subdomain_slug: "phone-only-co")
  end
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_ap1_owner") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_ap1_manager") }
  let!(:client_manager) do
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
      email: "manager@acceptance-co.example", clerk_id: "user_ap1_client").tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end
  let(:session_claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:readiness) { ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" } }

  around do |example|
    travel_to(guam.local(2026, 12, 15, 8, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: manager, company: neighbor, granted_by: org_admin)

    @team = {}
    [ company, neighbor ].each do |target|
      enable_employee_app!(target, subdomain: true)
      go_live!(target)
      TenantScope.with_company(target.id) do
        ModuleSwitch.turn_on!(target, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: org_admin, expected_id: nil)
      end
      @team[target.id] = build_team!(target)
    end
    TenantSubdomainRegistry.invalidate!
  end

  def go_live!(target)
    TenantScope.with_company(target.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: target, actor: org_admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(target).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(
        company: target, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
      )
      ModuleSwitch.turn_on!(target, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
        checks: readiness, session_claims: session_claims)
    end
  end

  # One worker on the phone clock, reviewed by the staff manager, who may
  # work Desk or Phones.
  def build_team!(target)
    slug = target.subdomain_slug
    employee = create(:employee, company: target, department: nil, first_name: "Dana", last_name: "Lim")
    worker_user = create(:user, role: :portal_employee, organization: organization, company: target, clerk_id: "user_ap1_#{slug}_dana")
    link = EmployeeAccountLink.create!(user: worker_user, company: target, employee: employee, status: "active")
    TenantScope.with_company(target.id) do
      group = TimekeepingReviewGroup.create!(company: target, name: "Front Office", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: target, review_group: group, user: manager, status: "active",
        assigned_by_user: org_admin, assigned_at: 10.days.ago)
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { org_admin }
      site = TimekeepingSite.find(assignments.create_site!(company: target, params: { name: "Front Office", code: "FO" }, authorize: auth)[:id])
      desk = TimekeepingWorkCategory.find(assignments.create_work_category!(company: target, params: { name: "Desk", code: "DK" }, authorize: auth)[:id])
      phones = TimekeepingWorkCategory.find(
        assignments.create_work_category!(company: target, params: { name: "Phones", code: "PH" }, authorize: auth)[:id]
      )
      assignments.assign_worker!(company: target, employee_id: employee.id,
        params: { site_ids: [ site.id ], primary_site_id: site.id, work_category_ids: [ desk.id, phones.id ], review_group_id: group.id,
                  flexible_hours: false },
        authorize: auth)
      EmployeeWorkProfile.create!(
        company: target, employee: employee, effective_on: Date.new(2026, 1, 1), pay_basis: "hourly", overtime_status: "nonexempt",
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: 30.days.ago, notes: "Confirmed hourly profile",
        standard_weekly_hours: 40
      )
      { employee: employee, worker_user: worker_user, link: link, site: site, desk: desk, phones: phones, group: group }
    end
  end

  def team(target = company) = @team.fetch(target.id)

  def turn_clock_rules_on!(target = company)
    TenantScope.with_company(target.id) do
      latest = CompanyModuleSwitch.where(company_id: target.id, key: key).order(id: :desc).pick(:id)
      ModuleSwitch.turn_on!(target, key, actor: org_admin, expected_id: latest)
    end
  end

  def turn_clock_rules_off!(target = company)
    TenantScope.with_company(target.id) do
      ModuleSwitch.turn_off!(target, key, actor: org_admin, expected_id: ModuleSwitch.open_activation_id(target, key),
        reason: "Acceptance finished")
    end
  end

  def staff_headers(user = org_admin, target: company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => target.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def client_headers(target: company)
    bearer(client_manager.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => target.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def phone_headers(target = company)
    bearer(team(target)[:worker_user].clerk_id).merge("X-Employee-Link-Id" => team(target)[:link].id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def expect_switched_off
    expect(response).to have_http_status(:not_found), response.body
    expect(response.parsed_body["code"]).to eq("module_switched_off")
  end

  # Phone clock stays on, so the review-batch endpoints answer with their own code.
  def expect_batches_switched_off
    expect(response).to have_http_status(:not_found), response.body
    expect(response.parsed_body).to include("code" => "review_batches_switched_off",
                                            "error" => "Review batches are switched off for this company.")
  end

  def at(day, hour, minute = 0, &block)
    travel_to(guam.local(2026, 12, day, hour, minute), &block)
  end

  def clock_in(action_key, target = company)
    post "/api/v1/employee/clock/in",
      params: { action_key: action_key, site_id: team(target)[:site].id.to_s, work_category_id: team(target)[:desk].id.to_s }.to_json,
      headers: phone_headers(target)
  end

  def clock_in!(action_key, target = company)
    clock_in(action_key, target)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("shift", "id")
  end

  def clock_out!(action_key, target = company)
    post "/api/v1/employee/clock/out", params: { action_key: action_key }.to_json, headers: phone_headers(target)
    expect(response).to have_http_status(:ok), response.body
  end

  def switch_category(action_key, target = company)
    post "/api/v1/employee/clock/category_switches",
      params: { action_key: action_key, work_category_id: team(target)[:phones].id.to_s }.to_json, headers: phone_headers(target)
  end

  def schedule!(date, start_minutes, end_minutes, target: company, early: 30)
    post "/api/v1/admin/timekeeping_schedule_board/shifts",
      params: { employee_ids: [ team(target)[:employee].id ], work_dates: [ date ], start_time_minutes: start_minutes,
                end_time_minutes: end_minutes, early_clock_in_minutes: early }.to_json,
      headers: staff_headers(target: target)
    expect(response).to have_http_status(:created), response.body
  end

  def save_rules!(**rules)
    get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    current = response.parsed_body
    body = %w[early_clock_in_minutes schedule_required daily_alert_minutes weekly_alert_minutes auto_approve_ordinary_shifts
      auto_approve_max_minutes].to_h { |field| [ field.to_sym, current[field] ] }
    put "/api/v1/admin/timekeeping_clock_rules", params: body.merge(rules, expected_lock_version: current["lock_version"]).to_json,
      headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  # The review list as the staff manager ("admin") or the client manager ("client") sees it.
  def review_list(base, target: company)
    get "/api/v1/#{base}/timekeeping_reviews", headers: base == "client" ? client_headers(target: target) : staff_headers(manager, target: target)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def review_row(base, shift_id)
    review_list(base).fetch("shifts").find { |row| row["id"] == shift_id.to_s }
  end

  def bulk_item(base, shift_id)
    headers = base == "client" ? client_headers : staff_headers(manager)
    get "/api/v1/#{base}/timekeeping_reviews/shifts/#{shift_id}", headers: headers
    expect(response).to have_http_status(:ok), response.body
    revision = response.parsed_body.dig("shift", "source_revision")
    { shift_id: shift_id, expected_correction_revision: revision["correction_revision"],
      expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"] }
  end

  def bulk_approve(base, action_key, shift_ids)
    post "/api/v1/#{base}/timekeeping_reviews/bulk_decisions",
      params: { action_key: action_key, review_status: "approved", reason: "Verified", items: shift_ids.map { |id| bulk_item(base, id) } }.to_json,
      headers: base == "client" ? client_headers : staff_headers(manager)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def company_summary(target = company)
    get "/api/v1/companies", headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("companies").find { |row| row["id"] == target.id }
  end

  def batch_count(target = company)
    TenantScope.with_company(target.id) { TimekeepingReviewBatch.where(company_id: target.id).count }
  end

  # Every rule on, the strictest it can be, written straight to the database.
  def strict_rules_row!
    TenantScope.with_company(company.id) do
      TimekeepingClockRule.create!(company: company, early_clock_in_minutes: 0, schedule_required: true,
        daily_alert_minutes: 1, weekly_alert_minutes: 1, auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480,
        updated_by_user: org_admin)
    end
  end

  describe "with Phone clock and cutoff notices on and clock rules off (the default)" do
    it "changes nothing for the company, its staff, its client managers or its workers, whatever rule rows exist" do
      strict_rules_row!
      expect(company.demo?).to be(false)
      expect(Timekeeping::RealCompanyRollout.opted_in?(company)).to be(true)
      expect(ModuleSwitch.on?(company, key)).to be(false)
      expect(Timekeeping::ClockRules.opted_in?(company)).to be(false)
      expect(Timekeeping::ClockRules.available?(company)).to be(false)
      expect(TenantScope.with_company(company.id) { Timekeeping::ClockRules.for(company) }).to eq(Timekeeping::ClockRules::DEFAULT)

      expect(company_summary).to include("phone_clock_on" => true, "cutoff_controls_on" => true, "clock_rules_on" => false)
      # The Workforce history hint answers what ExternalWorkforceHistory::Gate does, without a query per company.
      [ company, phone_only ].each do |target|
        expect(company_summary(target)["external_workforce_history_enabled"]).to eq(ExternalWorkforceHistory::Gate.enabled?(target))
      end
      expect(company_summary["external_workforce_history_enabled"]).to be(true)
      expect(company_summary(phone_only)).to include("phone_clock_on" => false, "external_workforce_history_enabled" => false)
      guide = Timekeeping::RolesAccessGuide.payload(company: company, viewer: org_admin).fetch(:roles).to_json
      expect(guide).not_to include("undo approval batches")

      get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
      expect_switched_off
      put "/api/v1/admin/timekeeping_clock_rules",
        params: { early_clock_in_minutes: 5, schedule_required: false, daily_alert_minutes: nil, weekly_alert_minutes: nil,
                  expected_lock_version: 0 }.to_json,
        headers: staff_headers
      expect_switched_off

      get "/api/v1/employee/context", headers: phone_headers
      expect(response.parsed_body.fetch("features")).to include("phone_clock" => true)
      expect(response.parsed_body.fetch("features")).not_to have_key("clock_rules")

      # Unscheduled, with Required schedule and a zero early window saved: the clock-in goes through as before.
      shift_id = at(15, 9) { clock_in!("off-in") }
      at(15, 10) do
        switch_category("off-switch")
        expect_switched_off
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(manager)
        expect(response.parsed_body.fetch("working").sole.keys).not_to include("allowed_work_categories")
        get "/api/v1/client/timekeeping_team/whos_working", headers: client_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.fetch("working").sole.keys).not_to include("allowed_work_categories")
      end
      # Auto-approval saved on, but the ordinary shift stays pending.
      at(15, 13) { clock_out!("off-out") }

      %w[admin client].each do |base|
        list = review_list(base)
        expect(list["review_batches_available"]).to be(false)
        expect(list.fetch("summary")).not_to have_key("hours_alert_count")
        row = list.fetch("shifts").find { |item| item["id"] == shift_id.to_s }
        expect(row.keys).not_to include("hours_alert", "work_category")
        expect(row["current_review_status"]).to eq("pending") if row.key?("current_review_status")
      end
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift_id)).to be_empty
        expect(TimekeepingWorkCategorySwitch.where(company_id: company.id)).to be_empty
      end

      get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(manager)
      expect_batches_switched_off
      get "/api/v1/client/timekeeping_reviews/batches", headers: client_headers
      expect_batches_switched_off

      # Bulk review stays on the one-decision-per-shift path, with no batch to undo.
      result = bulk_approve("admin", "off-bulk", [ shift_id ])
      expect(result).not_to have_key("batch")
      expect(result["summary"]).to include("saved" => 1)
      expect(batch_count).to eq(0)
    end

    it "refuses to turn clock rules on before cutoff notices, or for a company that isn't active" do
      go_live!(phone_only)
      expect do
        TenantScope.with_company(phone_only.id) { ModuleSwitch.turn_on!(phone_only, key, actor: org_admin, expected_id: nil) }
      end.to raise_error(ModuleSwitch::Invalid, /Turn on Timekeeping cutoff notices & reminders first/)

      expect(ModuleSwitch.clock_rules_activation_blocker(company)).to be_nil
      company.update!(active: false)
      expect(ModuleSwitch.clock_rules_activation_blocker(company)).to eq(ModuleSwitch::CLOCK_RULES_READINESS_BLOCKER)
      expect { turn_clock_rules_on! }.to raise_error(ModuleSwitch::Error)
      expect(CompanyModuleSwitch.where(key: key)).to be_empty
    end
  end

  describe "with timekeeping.clock_rules on" do
    before { turn_clock_rules_on! }

    it "opens the clock rules page, scheduled clocking rules, category switches and hours alerts for staff and client managers" do
      expect(Timekeeping::ClockRules.opted_in?(company)).to be(true)
      expect(Timekeeping::ClockRules.available?(company)).to be(true)
      expect(company_summary).to include("clock_rules_on" => true)
      # Turning it on for one company opens nothing for the other.
      expect(Timekeeping::ClockRules.available?(neighbor)).to be(false)
      expect(company_summary(neighbor)).to include("clock_rules_on" => false)

      saved = save_rules!(early_clock_in_minutes: 5, schedule_required: true, daily_alert_minutes: 60, weekly_alert_minutes: nil)
      expect(saved).to include("early_clock_in_minutes" => 5, "schedule_required" => true, "daily_alert_minutes" => 60, "lock_version" => 1)
      TenantScope.with_company(company.id) do
        expect(AuditLog.where(company_id: company.id, action: "timekeeping_clock_rules#update").count).to eq(1)
      end

      # Required schedule: an unscheduled clock-in is refused.
      at(15, 8, 30) do
        clock_in("on-unscheduled")
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("schedule_required")
      end
      schedule!("2026-12-15", 600, 720)
      # The company's 5-minute window replaces the shift's own 30 minutes.
      at(15, 9, 50) do
        clock_in("on-too-early")
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("clock_in_too_early")
      end
      shift_id = at(15, 9, 56) { clock_in!("on-in") }

      at(15, 10, 30) do
        switch_category("on-switch")
        expect(response).to have_http_status(:created), response.body
      end
      at(15, 10, 45) do
        get "/api/v1/admin/timekeeping_team/whos_working", headers: staff_headers(manager)
        expect(response.parsed_body.fetch("working").sole).to include("work_category_name" => "Phones")
        expect(response.parsed_body.fetch("working").sole.fetch("allowed_work_categories").pluck("name")).to contain_exactly("Desk", "Phones")
        get "/api/v1/client/timekeeping_team/whos_working", headers: client_headers
        expect(response).to have_http_status(:ok), response.body
        client_row = response.parsed_body.fetch("working").sole
        expect(client_row).to include("work_category_name" => "Phones")
        # The client manager sees the live category and, since AP-5, the categories to switch to.
        expect(client_row.fetch("allowed_work_categories").pluck("name")).to contain_exactly("Desk", "Phones")
      end
      at(15, 12) { clock_out!("on-out") }

      # The worker's own Recent shifts lists the switch while clock rules is on (PR-D #7).
      at(15, 12, 5) do
        get "/api/v1/employee/clock", headers: phone_headers
        expect(response).to have_http_status(:ok), response.body
        recent = response.parsed_body.fetch("recent_shifts").find { |row| row["id"] == shift_id.to_s }
        expect(recent.fetch("work_category_switches").map { |row| row.slice("from_work_category_name", "to_work_category_name") })
          .to eq([ { "from_work_category_name" => "Desk", "to_work_category_name" => "Phones" } ])
      end

      at(15, 12, 5) do
        %w[admin client].each do |base|
          list = review_list(base)
          expect(list.dig("summary", "hours_alert_count")).to eq(1), base
          row = list.fetch("shifts").find { |item| item["id"] == shift_id.to_s }
          expect(row.dig("hours_alert", "triggered")).to be(true), base
          expect(row.dig("hours_alert", "daily", "exceeded")).to be(true), base

          get "/api/v1/#{base}/timekeeping_reviews/shifts/#{shift_id}", headers: base == "client" ? client_headers : staff_headers(manager)
          expect(response).to have_http_status(:ok), response.body
          expect(response.parsed_body.dig("shift", "history").pluck("kind")).to include("work_category_switch")
        end
      end

      # Turning the switch back off closes the gate again, whatever was saved.
      turn_clock_rules_off!
      expect(Timekeeping::ClockRules.available?(company)).to be(false)
      expect(TenantScope.with_company(company.id) { Timekeeping::ClockRules.for(company) }).to eq(Timekeeping::ClockRules::DEFAULT)
      expect(company_summary).to include("clock_rules_on" => false)
      get "/api/v1/admin/timekeeping_clock_rules", headers: staff_headers
      expect_switched_off
      at(15, 12, 10) do
        %w[admin client].each do |base|
          list = review_list(base)
          expect(list.fetch("summary")).not_to have_key("hours_alert_count")
          expect(list.fetch("shifts").find { |item| item["id"] == shift_id.to_s }.keys).not_to include("hours_alert", "work_category")
        end
      end
      # Switched off, the same history no longer names the switch.
      at(15, 12, 10) do
        get "/api/v1/employee/clock", headers: phone_headers
        expect(response).to have_http_status(:ok), response.body
        recent = response.parsed_body.fetch("recent_shifts").find { |row| row["id"] == shift_id.to_s }
        expect(recent.fetch("work_category_switches")).to eq([])
        expect(response.parsed_body.fetch("recent_shifts").to_json).not_to include("Phones")
      end
      # An unscheduled day: the clock-in goes through again, and category switches are closed.
      at(16, 9) { clock_in!("after-off-in") }
      at(16, 10) do
        switch_category("after-off-switch")
        expect_switched_off
      end
    end

    it "auto-approves ordinary shifts and runs reversible review batches for staff and client managers" do
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
      schedule!("2026-12-15", 540, 660)
      auto_id = at(15, 9) { clock_in!("auto-in") }
      at(15, 11) { clock_out!("auto-out") }
      TenantScope.with_company(company.id) do
        decision = TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: auto_id).sole
        expect(decision).to have_attributes(review_status: "approved", decision_source: "auto_approval")
      end

      save_rules!(auto_approve_ordinary_shifts: false)
      schedule!("2026-12-16", 540, 660)
      schedule!("2026-12-17", 540, 660)
      first_id = at(16, 9) { clock_in!("batch-1-in") }
      at(16, 11) { clock_out!("batch-1-out") }
      second_id = at(17, 9) { clock_in!("batch-2-in") }
      at(17, 11) { clock_out!("batch-2-out") }

      at(17, 11, 5) do
        %w[admin client].each do |base|
          expect(review_list(base)["review_batches_available"]).to be(true), base
        end

        staff_batch = bulk_approve("admin", "staff-batch", [ first_id ])
        expect(staff_batch.dig("batch", "id")).to be_present
        get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.fetch("batches").pluck("id")).to include(staff_batch.dig("batch", "id"))
        post "/api/v1/admin/timekeeping_reviews/batches/#{staff_batch.dig('batch', 'id')}/undo",
          params: { action_key: "staff-undo", reason: "Recheck" }.to_json, headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["results"].sole).to include("outcome" => "reverted", "review_status" => "pending")

        client_batch = bulk_approve("client", "client-batch", [ first_id, second_id ])
        expect(client_batch["summary"]).to include("saved" => 2)
        client_batch_id = client_batch.dig("batch", "id")
        get "/api/v1/client/timekeeping_reviews/batches", headers: client_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.fetch("batches").pluck("id")).to include(client_batch_id)
        post "/api/v1/client/timekeeping_reviews/batches/#{client_batch_id}/undo",
          params: { action_key: "client-undo", reason: "Recheck" }.to_json, headers: client_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["results"].pluck("outcome")).to all(eq("reverted"))
      end
      expect(batch_count).to eq(2)

      # Off again: no batch list or undo, and bulk review is back on the legacy path.
      turn_clock_rules_off!
      expect(Timekeeping::RolesAccessGuide.payload(company: company, viewer: org_admin).fetch(:roles).to_json)
        .not_to include("undo approval batches")
      at(17, 11, 10) do
        %w[admin client].each do |base|
          expect(review_list(base)["review_batches_available"]).to be(false), base
        end
        get "/api/v1/client/timekeeping_reviews/batches", headers: client_headers
        expect_batches_switched_off
        post "/api/v1/admin/timekeeping_reviews/batches/1/undo", params: { action_key: "late-undo", reason: "No" }.to_json,
          headers: staff_headers(manager)
        expect_batches_switched_off
        legacy = bulk_approve("admin", "legacy-after-off", [ first_id ])
        expect(legacy).not_to have_key("batch")
      end
      expect(batch_count).to eq(2)
    end

    # Each write holds the open switch (ModuleSwitch.with_open_or_skip on
    # timekeeping.clock_rules, FOR SHARE until its transaction commits). That
    # a switch-off on another connection really waits for such a hold is
    # spec/services/timekeeping/clock_rules_switch_off_concurrency_spec.rb.
    it "holds the open clock rules switch on every write path, so a switch-off can't land between the check and the write" do
      held = -> { have_received(:with_open_or_skip).with(having_attributes(id: company.id), key) }
      spy_on_switch = lambda do
        RSpec::Mocks.space.proxy_for(ModuleSwitch).reset
        allow(ModuleSwitch).to receive(:with_open_or_skip).and_call_original
      end

      spy_on_switch.call
      save_rules!(auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
      expect(ModuleSwitch).to held.call.at_least(:once)

      # Auto-approval at clock-out holds the switch, and approves the ordinary shift.
      schedule!("2026-12-15", 540, 660)
      at(15, 9) { clock_in!("lock-auto-in") }
      spy_on_switch.call
      at(15, 11) { clock_out!("lock-auto-out") }
      expect(ModuleSwitch).to held.call.at_least(:once)
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, decision_source: "auto_approval").count).to eq(1)
      end

      save_rules!(auto_approve_ordinary_shifts: false)
      schedule!("2026-12-16", 540, 660)
      shift_id = at(16, 9) { clock_in!("lock-in") }
      spy_on_switch.call
      at(16, 9, 30) do
        switch_category("lock-switch")
        expect(response).to have_http_status(:created), response.body
      end
      expect(ModuleSwitch).to held.call.at_least(:once)
      at(16, 11) { clock_out!("lock-out") }

      # The batch holds it once for its whole transaction, and again on every row's decision.
      spy_on_switch.call
      batch_id = at(16, 11, 5) { bulk_approve("client", "lock-batch", [ shift_id ]).dig("batch", "id") }
      expect(ModuleSwitch).to held.call.at_least(2).times

      spy_on_switch.call
      at(16, 11, 6) do
        post "/api/v1/client/timekeeping_reviews/batches/#{batch_id}/undo",
          params: { action_key: "lock-undo", reason: "Recheck" }.to_json, headers: client_headers
        expect(response).to have_http_status(:ok), response.body
      end
      expect(ModuleSwitch).to held.call.at_least(:once)
    end

    # Kiosk work switches (AP-2) go through the same CategorySwitches.record!,
    # so a real company's tablet switch also holds the open clock rules switch.
    it "switches work on the kiosk while clock rules is on, holding the switch, and refuses once it is off" do
      kiosk_headers = lambda do |token, session = nil|
        { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => token }.tap { |h| h["X-Kiosk-Session-Token"] = session if session }
      end
      put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "pin_only" }.to_json, headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/timekeeping_kiosks", params: { site_id: team[:site].id, name: "Front Tablet" }.to_json, headers: staff_headers
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
        headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:created), response.body
      device = response.parsed_body.fetch("device_token")
      post "/api/v1/admin/timekeeping_kiosks/workers/#{team[:employee].id}/pin", params: {}.to_json, headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      pin = response.parsed_body.fetch("pin")
      sign_in = lambda do
        post "/api/v1/kiosk/sessions", params: { pin: pin }.to_json, headers: kiosk_headers.call(device)
        expect(response).to have_http_status(:created), response.body
        response.parsed_body
      end

      schedule!("2026-12-15", 540, 660)
      shift_id = at(15, 9) do
        session = sign_in.call
        post "/api/v1/kiosk/clock/in", params: { action_key: "kiosk-ap1-in", work_category_id: team[:desk].id,
                                                  assignment_version: session.dig("worker", "assignment_version") }.to_json,
          headers: kiosk_headers.call(device, session.fetch("session_token"))
        expect(response).to have_http_status(:created), response.body
        response.parsed_body.dig("shift", "id")
      end

      allow(ModuleSwitch).to receive(:with_open_or_skip).and_call_original
      at(15, 9, 30) do
        session = sign_in.call
        expect(session.dig("worker", "work_switch", "current_work_category")).to eq("id" => team[:desk].id.to_s, "name" => "Desk")
        post "/api/v1/kiosk/shifts/#{shift_id}/category_switches",
          params: { action_key: "kiosk-ap1-switch", work_category_id: team[:phones].id }.to_json,
          headers: kiosk_headers.call(device, session.fetch("session_token"))
        expect(response).to have_http_status(:created), response.body
      end
      expect(ModuleSwitch).to have_received(:with_open_or_skip).with(having_attributes(id: company.id), key).at_least(:once)
      TenantScope.with_company(company.id) do
        row = TimekeepingWorkCategorySwitch.where(company_id: company.id).sole
        expect(row).to have_attributes(capture_channel: "kiosk", actor_user_id: nil, to_work_category_id: team[:phones].id)
      end

      turn_clock_rules_off!
      at(15, 10) do
        session = sign_in.call
        expect(session.dig("worker", "work_switch")).to be_nil
        post "/api/v1/kiosk/shifts/#{shift_id}/category_switches",
          params: { action_key: "kiosk-ap1-switch-off", work_category_id: team[:desk].id }.to_json,
          headers: kiosk_headers.call(device, session.fetch("session_token"))
        expect(response).to have_http_status(:not_found), response.body
        expect(response.parsed_body["code"]).to eq("work_switch_unavailable")
      end
      TenantScope.with_company(company.id) do
        expect(TimekeepingWorkCategorySwitch.where(company_id: company.id).count).to eq(1)
      end
    end

    it "refuses the rest of a batch once clock rules is switched off part-way, and keeps the saved part undoable" do
      # A new batch is all or nothing in one transaction that holds clock rules throughout; only a
      # batch an earlier release left unfinished still runs row by row, as here.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
        service.send(:process_review_batch, **kwargs)
      end
      schedule!("2026-12-16", 540, 660)
      schedule!("2026-12-17", 540, 660)
      first_id = at(16, 9) { clock_in!("mid-1-in") }
      at(16, 11) { clock_out!("mid-1-out") }
      second_id = at(17, 9) { clock_in!("mid-2-in") }
      at(17, 11) { clock_out!("mid-2-out") }

      at(17, 11, 5) do
        items = [ bulk_item("admin", first_id), bulk_item("admin", second_id) ]
        # An admin switches clock rules off after the first row's decision committed.
        rows_decided = 0
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:decide_shift!).and_wrap_original do |original, **kwargs|
          turn_clock_rules_off! if kwargs[:review_batch_id] && (rows_decided += 1) == 2
          original.call(**kwargs)
        end
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
          params: { action_key: "mid-batch", review_status: "approved", reason: "Verified", items: items }.to_json,
          headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body
        expect(body["summary"]).to include("requested" => 2, "saved" => 1, "refused" => 1)
        expect(body["results"].find { |row| row["shift_id"] == second_id.to_s })
          .to include("outcome" => "refused", "code" => "module_switched_off")
        batch_id = body.dig("batch", "id")

        TenantScope.with_company(company.id) do
          batch = TimekeepingReviewBatch.find(batch_id)
          expect(batch.finalized_at).to be_present
          expect(batch.saved_count).to eq(1)
          expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: second_id)).to be_empty
          expect(TimekeepingShiftReviewDecision.where(company_id: company.id, review_batch_id: batch_id).pluck(:shift_id)).to eq([ first_id.to_i ])
        end

        # Off: no batch list or undo, and an identical retry is refused rather than re-run outside the batch.
        get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(manager)
        expect_batches_switched_off
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
          params: { action_key: "mid-batch", review_status: "approved", reason: "Verified", items: items }.to_json,
          headers: staff_headers(manager)
        expect_batches_switched_off
        TenantScope.with_company(company.id) do
          expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: second_id)).to be_empty
        end
        # Back on: an identical retry replays the batch and keeps the switch-off explanation.
        turn_clock_rules_on!
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
          params: { action_key: "mid-batch", review_status: "approved", reason: "Verified", items: items }.to_json,
          headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body["results"].find { |row| row["shift_id"] == second_id.to_s })
          .to include("outcome" => "refused", "code" => "module_switched_off",
            "message" => "Review batches were switched off for this company, so this shift was not saved.")
        # The saved part is listed and undoable, nothing stranded.
        get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(manager)
        expect(response.parsed_body.fetch("batches").pluck("id")).to include(batch_id)
        post "/api/v1/admin/timekeeping_reviews/batches/#{batch_id}/undo",
          params: { action_key: "mid-undo", reason: "Recheck" }.to_json, headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["results"].sole).to include("shift_id" => first_id.to_s, "outcome" => "reverted")
      end
    end

    it "keeps refusing the rest of a batch after a switch-off even if clock rules reopens before the next row" do
      # A new batch is all or nothing in one transaction that holds clock rules throughout; only a
      # batch an earlier release left unfinished still runs row by row, as here.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
        service.send(:process_review_batch, **kwargs)
      end
      %w[2026-12-16 2026-12-17 2026-12-18].each { |day| schedule!(day, 540, 660) }
      ids = [ 16, 17, 18 ].map do |day|
        id = at(day, 9) { clock_in!("reopen-#{day}-in") }
        at(day, 11) { clock_out!("reopen-#{day}-out") }
        id
      end

      at(18, 11, 5) do
        items = ids.map { |id| bulk_item("admin", id) }
        # Clock rules closes before the second row and is back on before the third.
        rows_decided = 0
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:decide_shift!).and_wrap_original do |original, **kwargs|
          next original.call(**kwargs) unless kwargs[:review_batch_id] && (rows_decided += 1) == 2

          turn_clock_rules_off!
          begin
            original.call(**kwargs)
          ensure
            turn_clock_rules_on!
          end
        end
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
          params: { action_key: "reopen-batch", review_status: "approved", reason: "Verified", items: items }.to_json,
          headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body
        expect(rows_decided).to eq(2)
        expect(body["summary"]).to include("requested" => 3, "saved" => 1, "refused" => 2)
        rows = body["results"].index_by { |row| row["shift_id"] }
        ids.drop(1).each do |id|
          expect(rows[id.to_s]).to include("outcome" => "refused", "code" => "module_switched_off",
            "message" => "Review batches were switched off for this company, so this shift was not saved.")
        end
        TenantScope.with_company(company.id) do
          expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: ids.drop(1))).to be_empty
        end
      end
    end

    it "counts an interrupted batch's committed decisions when a retry resumes it after clock rules closes" do
      schedule!("2026-12-16", 540, 660)
      schedule!("2026-12-17", 540, 660)
      first_id = at(16, 9) { clock_in!("int-1-in") }
      at(16, 11) { clock_out!("int-1-out") }
      second_id = at(17, 9) { clock_in!("int-2-in") }
      at(17, 11) { clock_out!("int-2-out") }

      at(17, 11, 5) do
        payload = { action_key: "int-batch", review_status: "approved", reason: "Verified",
                    items: [ bulk_item("admin", first_id), bulk_item("admin", second_id) ] }.to_json
        interrupted = Class.new(StandardError)
        # The interrupted request ran row by row, as the release before all-or-nothing batches did;
        # the retry takes today's path, which finds the unfinished batch and resumes it.
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
          service.send(:process_review_batch, **kwargs)
        end

        # The first request saves Shift A's decision in the batch, then dies before Shift B and finalization.
        # The retry passes the batch check, then clock rules closes before its first row.
        phase = :interrupt
        rows_decided = 0
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:decide_shift!).and_wrap_original do |original, **kwargs|
          if kwargs[:review_batch_id]
            rows_decided += 1
            raise interrupted, "connection lost" if phase == :interrupt && rows_decided == 2

            if phase == :retry
              phase = :done
              turn_clock_rules_off!
            end
          end
          original.call(**kwargs)
        end
        begin
          post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(manager)
          expect(response).to have_http_status(:internal_server_error)
        rescue interrupted
          nil
        end
        batch = TenantScope.with_company(company.id) { TimekeepingReviewBatch.find_by!(company_id: company.id, action_key: "int-batch") }
        expect(batch.finalized_at).to be_nil
        TenantScope.with_company(company.id) do
          expect(TimekeepingShiftReviewDecision.where(company_id: company.id, review_batch_id: batch.id).pluck(:shift_id)).to eq([ first_id.to_i ])
        end

        phase = :retry
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch).and_call_original
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["summary"]).to include("requested" => 2, "saved" => 0, "replayed" => 1, "refused" => 1)
        rows = response.parsed_body["results"].index_by { |row| row["shift_id"] }
        expect(rows[first_id.to_s]).to include("outcome" => "replayed", "review_status" => "approved")
        expect(rows[second_id.to_s]).to include("outcome" => "refused", "code" => "module_switched_off")

        TenantScope.with_company(company.id) do
          sealed = batch.reload
          expect(sealed.finalized_at).to be_present
          expect(sealed.saved_count).to eq(1)
          expect(sealed.refused_count).to eq(1)
          expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: second_id)).to be_empty
        end

        turn_clock_rules_on!
        post "/api/v1/admin/timekeeping_reviews/batches/#{batch.id}/undo",
          params: { action_key: "int-undo", reason: "Recheck" }.to_json, headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["results"].sole).to include("shift_id" => first_id.to_s, "outcome" => "reverted")
      end
    end

    it "shows an interrupted batch's committed decision only to a reviewer who still covers its review group" do
      back = TenantScope.with_company(company.id) do
        TimekeepingReviewGroup.create!(company: company, name: "Back Office", status: "active", created_by_user: org_admin).tap do |group|
          TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: manager, status: "active",
            assigned_by_user: org_admin, assigned_at: 10.days.ago)
        end
      end
      expect(back).to be_persisted
      schedule!("2026-12-16", 540, 660)
      schedule!("2026-12-17", 540, 660)
      first_id = at(16, 9) { clock_in!("lost-1-in") }
      at(16, 11) { clock_out!("lost-1-out") }
      second_id = at(17, 9) { clock_in!("lost-2-in") }
      at(17, 11) { clock_out!("lost-2-out") }

      at(17, 11, 5) do
        payload = { action_key: "lost-batch", review_status: "approved", reason: "Verified",
                    items: [ bulk_item("admin", first_id), bulk_item("admin", second_id) ] }.to_json
        interrupted = Class.new(StandardError)
        # The interrupted request ran row by row, as the release before all-or-nothing batches did;
        # the retry takes today's path, which finds the unfinished batch and resumes it.
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
          service.send(:process_review_batch, **kwargs)
        end
        rows_decided = 0
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:decide_shift!).and_wrap_original do |original, **kwargs|
          raise interrupted, "connection lost" if kwargs[:review_batch_id] && (rows_decided += 1) == 2

          original.call(**kwargs)
        end
        begin
          post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(manager)
        rescue interrupted
          nil
        end
        committed = TenantScope.with_company(company.id) do
          TimekeepingShiftReviewDecision.find_by!(company_id: company.id, shift_id: first_id, decision_source: "bulk_batch")
        end

        # The reviewer loses the Front Office group (keeping Back Office), then retries.
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch).and_call_original

        TenantScope.with_company(company.id) do
          TimekeepingReviewGroupReviewer.find_by!(company_id: company.id, review_group_id: team[:group].id, user_id: manager.id)
            .update!(status: "revoked", revoked_at: Time.current, revoked_by_user: org_admin)
        end
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload, headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        rows = response.parsed_body["results"].index_by { |row| row["shift_id"] }
        expect(rows[first_id.to_s]).to include("outcome" => "refused", "code" => "review_group_unauthorized")
        expect(rows[first_id.to_s].keys).not_to include("decision_id", "decision_number", "review_status")
        # Exclude shift_id so a sequence collision between decisions.id and shifts.id cannot false-fail.
        expect(response.parsed_body.except("results").to_json).not_to include(%("#{committed.id}"))
        response.parsed_body["results"].each do |row|
          expect(row.except("shift_id").to_json).not_to include(%("#{committed.id}"))
        end
        expect(response.parsed_body["summary"]).to include("saved" => 0, "replayed" => 0, "refused" => 2)
        # The batch itself (its counts and lost groups) is left out of the response.
        expect(response.parsed_body["batch"]).to be_nil
        expect(response.parsed_body).not_to have_key("batch")

        TenantScope.with_company(company.id) do
          batch = TimekeepingReviewBatch.find_by!(company_id: company.id, action_key: "lost-batch")
          expect(batch).to have_attributes(saved_count: 1, refused_count: 1)
          expect(batch.finalized_at).to be_present
          expect(batch.results_snapshot.find { |row| row["shift_id"] == first_id.to_s })
            .to include("outcome" => "saved", "decision_id" => committed.id.to_s)
          expect(batch.results_snapshot.to_json).not_to include("reconciled")
          expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: second_id)).to be_empty
        end
      end
    end

    it "withholds a row saved earlier in the same batch once the reviewer loses its group mid-batch" do
      # A new batch is all or nothing in one transaction that holds clock rules throughout; only a
      # batch an earlier release left unfinished still runs row by row, as here.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:process_atomic_review_batch) do |service, **kwargs|
        service.send(:process_review_batch, **kwargs)
      end
      TenantScope.with_company(company.id) do
        back = TimekeepingReviewGroup.create!(company: company, name: "Back Office", status: "active", created_by_user: org_admin)
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: back, user: manager, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      schedule!("2026-12-16", 540, 660)
      schedule!("2026-12-17", 540, 660)
      first_id = at(16, 9) { clock_in!("rev-1-in") }
      at(16, 11) { clock_out!("rev-1-out") }
      second_id = at(17, 9) { clock_in!("rev-2-in") }
      at(17, 11) { clock_out!("rev-2-out") }

      at(17, 11, 5) do
        items = [ bulk_item("admin", first_id), bulk_item("admin", second_id) ]
        rows_decided = 0
        allow_any_instance_of(Timekeeping::ShiftReview).to receive(:decide_shift!).and_wrap_original do |original, **kwargs|
          if kwargs[:review_batch_id] && (rows_decided += 1) == 2
            TenantScope.with_company(company.id) do
              TimekeepingReviewGroupReviewer.find_by!(company_id: company.id, review_group_id: team[:group].id, user_id: manager.id)
                .update!(status: "revoked", revoked_at: Time.current, revoked_by_user: org_admin)
            end
          end
          original.call(**kwargs)
        end
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
          params: { action_key: "rev-batch", review_status: "approved", reason: "Verified", items: items }.to_json,
          headers: staff_headers(manager)
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body
        rows = body["results"].index_by { |row| row["shift_id"] }
        expect(rows[first_id.to_s]).to include("outcome" => "refused", "code" => "review_group_unauthorized", "details" => {})
        expect(rows[first_id.to_s].keys).not_to include("decision_id", "decision_number", "review_status", "revision_token")
        expect(rows[second_id.to_s]).to include("outcome" => "refused", "code" => "review_group_unauthorized")
        expect(body["summary"]).to include("saved" => 0, "refused" => 2)
        expect(body).not_to have_key("batch")

        TenantScope.with_company(company.id) do
          batch = TimekeepingReviewBatch.find_by!(company_id: company.id, action_key: "rev-batch")
          committed = TimekeepingShiftReviewDecision.find_by!(company_id: company.id, shift_id: first_id, review_batch_id: batch.id)
          # The saved row's decision must not leak into the response. Compare decision ids only
          # (`*decision_id` values and the `id` of any nested `*decision` object): a shift id in
          # the response can share the same number.
          leaked = []
          walk = lambda do |node|
            case node
            when Hash
              node.each do |key, value|
                leaked << value.to_s if key.to_s.end_with?("decision_id")
                leaked << value["id"].to_s if key.to_s.end_with?("decision") && value.is_a?(Hash) && value.key?("id")
                walk.call(value)
              end
            when Array then node.each { |value| walk.call(value) }
            end
          end
          walk.call(body)
          expect(leaked).not_to include(committed.id.to_s)
          expect(batch).to have_attributes(saved_count: 1, refused_count: 1, review_group_ids: [ team[:group].id ])
          expect(batch.results_snapshot.find { |row| row["shift_id"] == first_id.to_s }).to include("outcome" => "saved")
        end
      end
    end

    it "runs both bulk review paths under one company-wide lock per action key" do
      schedule!("2026-12-16", 540, 660)
      schedule!("2026-12-17", 540, 660)
      schedule!("2026-12-18", 540, 660)
      shifts = { 16 => nil, 17 => nil, 18 => nil }.to_h do |day, _|
        id = at(day, 9) { clock_in!("lockkey-#{day}-in") }
        at(day, 11) { clock_out!("lockkey-#{day}-out") }
        [ day, id ]
      end
      staff_shift, client_shift, legacy_shift = shifts.values_at(16, 17, 18)
      stub_const("Timekeeping::ShiftReview::BULK_LOCK_WAIT_SECONDS", 0.2)
      keys = %w[held-staff held-client held-legacy]
      held = Queue.new
      release = Queue.new
      # Another request, by anyone, owns each key; no actor is part of it.
      holders = keys.map do |held_key|
        Thread.new do
          DedicatedAdvisoryLock.with_lock(Timekeeping::ShiftReview.bulk_action_lock_key(company.id, held_key), wait_seconds: 5) do
            held << true
            release.pop(timeout: 10)
          end
        end
      end
      3.times { expect(held.pop(timeout: 10)).to be(true) }

      payload = ->(held_key, base, shift_id) do
        { action_key: held_key, review_status: "approved", reason: "Verified", items: [ bulk_item(base, shift_id) ] }.to_json
      end
      expect_in_progress = lambda do
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("bulk_review_in_progress")
      end

      at(18, 11, 5) do
        # Batch path (clock rules on), staff and client manager alike.
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload.call("held-staff", "admin", staff_shift),
          headers: staff_headers(manager)
        expect_in_progress.call
        post "/api/v1/client/timekeeping_reviews/bulk_decisions", params: payload.call("held-client", "client", client_shift),
          headers: client_headers
        expect_in_progress.call
        # Legacy path (clock rules off) waits on the same lock instead of deciding outside it.
        turn_clock_rules_off!
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions", params: payload.call("held-legacy", "admin", legacy_shift),
          headers: staff_headers(manager)
        expect_in_progress.call
      end
      TenantScope.with_company(company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shifts.values)).to be_empty
        expect(TimekeepingReviewBatch.where(company_id: company.id)).to be_empty
      end

      release << true << true << true
      holders.each { |thread| thread.join(5) }
      at(18, 11, 10) do
        legacy = bulk_approve("admin", "held-legacy", [ legacy_shift ])
        expect(legacy).not_to have_key("batch")
        expect(legacy["summary"]).to include("saved" => 1)

        turn_clock_rules_on!
        staff = bulk_approve("admin", "held-staff", [ staff_shift ])
        expect(staff.dig("batch", "id")).to be_present
        expect(staff["summary"]).to include("saved" => 1)
        client = bulk_approve("client", "held-client", [ client_shift ])
        expect(client.dig("batch", "id")).to be_present
        expect(client["summary"]).to include("saved" => 1)
      end
    ensure
      3.times { release&.push(true) }
      holders&.each { |thread| thread.join(2) }
    end

    it "lets a client manager switch a worker's work category in their own company only, never as a viewer or once clock rules is off (AP-5)" do
      path = "/api/v1/client/timekeeping_team/staff_assisted_category_switches"
      turn_clock_rules_on!(neighbor)
      schedule!("2026-12-15", 540, 660)
      schedule!("2026-12-15", 540, 660, target: neighbor)
      own_shift = at(15, 9) { clock_in!("cs-in") }
      neighbor_shift = at(15, 9) { clock_in!("cs-nb-in", neighbor) }
      switch_body = lambda do |target, shift_id, action_key, minute|
        { employee_id: team(target)[:employee].id, shift_id: shift_id, action_key: action_key,
          work_category_id: team(target)[:phones].id.to_s, switched_at: guam.local(2026, 12, 15, 10, minute).iso8601,
          reason: "Moved to the phones" }.to_json
      end
      switch_count = ->(target) { TenantScope.with_company(target.id) { TimekeepingWorkCategorySwitch.where(company_id: target.id).count } }
      viewer = create(:user, role: :client, client_access_level: "viewer", organization: organization, company: company,
        email: "viewer@acceptance-co.example", clerk_id: "user_ap5_client_viewer").tap do |user|
        CompanyAssignment.create!(user: user, company: company)
      end

      at(15, 10, 30) do
        # (b) Company B (same organization, clock rules on too): not listed and not switchable, by either company header.
        post path, params: switch_body.call(neighbor, neighbor_shift, "x-nb-header", 0), headers: client_headers(target: neighbor)
        expect(response).to have_http_status(:forbidden), response.body
        post path, params: switch_body.call(neighbor, neighbor_shift, "x-own-header", 0), headers: client_headers
        expect(response).to have_http_status(:not_found), response.body
        expect(response.parsed_body["code"]).to eq("employee_not_found")
        get "/api/v1/client/timekeeping_team/whos_working", headers: client_headers
        expect(response.parsed_body.fetch("working").pluck("shift_id")).to eq([ own_shift.to_s ])
        expect(switch_count.call(neighbor)).to eq(0)

        # (c) A client viewer is refused with no write, and so is a Sign in as session.
        post path, params: switch_body.call(company, own_shift, "viewer-switch", 0),
          headers: bearer(viewer.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
            .merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:forbidden), response.body
        post path, params: switch_body.call(company, own_shift, "act-switch", 0),
          headers: bearer(client_manager.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_support" })
            .merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:forbidden), response.body
        expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
        expect(switch_count.call(company)).to eq(0)

        # (a) The client manager switches their own worker at Company A.
        post path, params: switch_body.call(company, own_shift, "client-switch", 0), headers: client_headers
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body).to include("action" => "staff_assisted_switch_work_category", "saved" => true)
        expect(response.parsed_body.dig("switch", "to_work_category_name")).to eq("Phones")
        expect(switch_count.call(company)).to eq(1)
        TenantScope.with_company(company.id) do
          row = TimekeepingWorkCategorySwitch.find_by!(company_id: company.id, client_action_key: "client-switch")
          expect(row).to have_attributes(actor_user_id: client_manager.id, capture_channel: "manual_recovery", shift_id: own_shift.to_i)
        end
        post path, params: switch_body.call(company, own_shift, "client-switch", 0), headers: client_headers
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(switch_count.call(company)).to eq(1)
      end

      # (d) Clock rules off for Company A: refused, nothing written.
      turn_clock_rules_off!
      at(15, 10, 50) do
        post path, params: switch_body.call(company, own_shift, "client-switch-off", 40), headers: client_headers
        expect(response).to have_http_status(:not_found), response.body
        expect(response.parsed_body["code"]).to eq("module_switched_off")
        get "/api/v1/client/timekeeping_team/whos_working", headers: client_headers
        expect(response.parsed_body.fetch("working").sole).not_to have_key("allowed_work_categories")
      end
      expect(switch_count.call(company)).to eq(1)
    end

    it "keeps a client manager of one company out of another company that also has clock rules on" do
      turn_clock_rules_on!(neighbor)
      expect(Timekeeping::ClockRules.available?(neighbor)).to be(true)
      schedule!("2026-12-15", 540, 660, target: neighbor)
      neighbor_shift = at(15, 9) { clock_in!("nb-in", neighbor) }
      at(15, 11) { clock_out!("nb-out", neighbor) }
      neighbor_batch = at(15, 11, 5) do
        get "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_shift}", headers: staff_headers(manager, target: neighbor)
        revision = response.parsed_body.dig("shift", "source_revision")
        post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
          params: { action_key: "nb-batch", review_status: "approved", reason: "Verified",
                    items: [ { shift_id: neighbor_shift, expected_correction_revision: revision["correction_revision"],
                               expected_decision_number: revision["decision_number"],
                               expected_revision_token: revision["revision_token"] } ] }.to_json,
          headers: staff_headers(manager, target: neighbor)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.dig("batch", "id")
      end
      expect(neighbor_batch).to be_present

      at(15, 11, 10) do
        [
          [ :get, "/api/v1/client/timekeeping_reviews", nil ],
          [ :get, "/api/v1/client/timekeeping_reviews/batches", nil ],
          [ :get, "/api/v1/client/timekeeping_reviews/shifts/#{neighbor_shift}", nil ],
          [ :get, "/api/v1/client/timekeeping_team/whos_working", nil ],
          [ :post, "/api/v1/client/timekeeping_reviews/batches/#{neighbor_batch}/undo", { action_key: "x-undo", reason: "No" } ],
          [ :post, "/api/v1/client/timekeeping_reviews/bulk_decisions",
            { action_key: "x-bulk", review_status: "approved", reason: "No",
              items: [ { shift_id: neighbor_shift, expected_correction_revision: 0, expected_decision_number: 1,
                         expected_revision_token: "0" * 64 } ] } ]
        ].each do |verb, path, params|
          process(verb, path, params: params&.to_json, headers: client_headers(target: neighbor))
          expect(response.status).to be_in([ 403, 404 ]), "#{verb} #{path}: #{response.status} #{response.body}"
          expect(response.body).not_to include("Dana", "hours_alert")
        end

        # From its own company, the client manager still can't reach the neighbor's shift or batch.
        get "/api/v1/client/timekeeping_reviews/shifts/#{neighbor_shift}", headers: client_headers
        expect(response.status).to be_in([ 403, 404 ])
        post "/api/v1/client/timekeeping_reviews/batches/#{neighbor_batch}/undo",
          params: { action_key: "own-x-undo", reason: "No" }.to_json, headers: client_headers
        expect(response.status).to be_in([ 403, 404 ])
        expect(review_list("client").fetch("shifts")).to be_empty
      end

      TenantScope.with_company(neighbor.id) do
        batch = TimekeepingReviewBatch.find(neighbor_batch)
        expect(batch.undone_at).to be_nil
        expect(TimekeepingShiftReviewDecision.where(company_id: neighbor.id, shift_id: neighbor_shift).pluck(:review_status)).to eq([ "approved" ])
      end
    end
  end
end
