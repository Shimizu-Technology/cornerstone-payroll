# frozen_string_literal: true

require "rails_helper"

# W-D: how a company uses the time cutoff (off, remind, lock), the rule behind
# it, and the cutoff for client managers.
RSpec.describe "Time cutoff mode and the client cutoff", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization, subdomain_slug: "cutoff-mode") }
  let(:org_admin) { staff(:org_admin) }
  let(:client_manager) do
    create(:user, organization: organization, company: company, role: :client, client_access_level: "manager",
      email: "manager@cutoff-mode.example", clerk_id: "user_mode_client").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
  end
  let(:guam) { Time.find_zone!("Pacific/Guam") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "manager@cutoff-mode.example"
    travel_to(guam.local(2026, 12, 16, 9, 0)) { example.run }
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company, confirmed_by: org_admin, time_tracking_cutoff_days: 3)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
    end
  end

  def staff(role)
    create(:user, role: role, organization: organization, company: company, clerk_id: "user_mode_#{role}").tap do |user|
      CompanyAssignment.create!(user: user, company: company) unless role == :org_admin
    end
  end

  def headers_for(user, fva: [ 0, 0 ], **claims)
    bearer(user.clerk_id, fva: fva, two_factor_enabled: true, **claims).merge("X-Company-Id" => company.id.to_s)
  end

  def call(verb, path, params = {}, as:, **header_options)
    scope = as.client? ? "client" : "admin"
    process(verb, "/api/v1/#{scope}/#{path}", params: params, headers: headers_for(as, **header_options), as: (verb == :get ? nil : :json))
    response.parsed_body
  end

  def set_mode(mode, as: org_admin, version: 1, reason: "Client asked", **options)
    call(:post, "timekeeping_cutoff_mode", { mode: mode, reason: reason, expected_version: version }, as: as, **options)
  end

  def stored_mode = Timekeeping::CutoffMode.for(company)

  def move_cutoff(as:, request_id: SecureRandom.uuid, version: 0, at: guam.local(2026, 12, 18, 12, 0), reason: "Holiday", **options)
    call(:post, "timekeeping_cutoff/changes", {
      pay_period_id: pay_period.id, lock_action: "change", cutoff_at: at.iso8601, reason: reason,
      request_id: request_id, expected_notice_version: version
    }, as: as, **options)
  end

  def grant_to(user)
    TenantScope.with_company(company.id) { create(:timekeeping_lock_grant, company: company, user: user, granted_by_user: org_admin) }
  end

  describe "the mode" do
    it "is off by default, and an organization admin changes it with a reason, audited" do
      expect(call(:get, "timekeeping_cutoff_mode", as: org_admin))
        .to eq("mode" => "off", "modes" => %w[off remind lock], "lock_enforced" => false, "version" => 1, "clock_on" => true)
      call(:get, "timekeeping_cutoff", as: org_admin)
      expect(response).to have_http_status(:not_found)

      expect(set_mode("remind")).to include("mode" => "remind", "version" => 2)
      expect(response.headers["Cache-Control"]).to include("no-store")
      audit = TenantScope.with_company(company.id) { AuditLog.where(action: "timekeeping_cutoff#mode_changed").sole }
      expect(audit).to have_attributes(user_id: org_admin.id, company_id: company.id)
      expect(audit.metadata).to include("from" => "off", "to" => "remind", "reason" => "Client asked", "version_from" => 1, "version_to" => 2)
      expect(call(:get, "timekeeping_cutoff", as: org_admin)).to include("enabled" => true, "can_manage" => true)

      # The same mode again changes nothing; a stale version is a conflict.
      expect(set_mode("remind", version: 2)).to include("version" => 2)
      set_mode("off", version: 1)
      expect(response).to have_http_status(:conflict)
      expect(set_mode("lock", version: 2)).to include("mode" => "lock", "lock_enforced" => false)
    end

    it "refuses bad input" do
      { "soft" => "invalid_cutoff_mode", nil => "invalid_cutoff_mode" }.each do |mode, code|
        expect(set_mode(mode)["code"]).to eq(code)
      end
      expect(set_mode("remind", reason: " ")["code"]).to eq("invalid_reason")
      expect(set_mode("remind", reason: "x" * 501)["code"]).to eq("invalid_reason")
      expect(stored_mode).to eq("off")
    end

    it "refuses every other staff member, even with a time-lock grant, and sessions without a fresh sign-in check" do
      %i[admin manager accountant].each do |role|
        user = staff(role)
        grant_to(user)
        call(:get, "timekeeping_cutoff_mode", as: user)
        expect(response).to have_http_status(:forbidden), role.to_s
        set_mode("remind", as: user)
        expect(response).to have_http_status(:forbidden), role.to_s
      end

      expect(set_mode("remind", fva: [ 99_999, 99_999 ]).dig("clerk_error", "reason")).to eq("reverification-error")
      expect(response).to have_http_status(:forbidden)
      set_mode("remind", act: { sub: "user_support" })
      expect(response).to have_http_status(:forbidden)
      expect(stored_mode).to eq("off")
    end

    it "can't be changed through the general policy settings endpoint" do
      process(:get, "/api/v1/admin/timekeeping_policy_settings", headers: headers_for(org_admin))
      expect(response.parsed_body["settings"]).not_to have_key("time_cutoff_mode")
      process(:put, "/api/v1/admin/timekeeping_policy_settings", params: { settings: { time_cutoff_mode: "lock" }, expected_version: 1 },
        headers: headers_for(org_admin), as: :json)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["code"]).to eq("unknown_policy_setting")
      expect(Timekeeping::PolicySettings::BREAK_FIELDS + TimekeepingPolicySetting::SETTING_FIELDS).not_to include("time_cutoff_mode")
      expect(stored_mode).to eq("off")
    end
  end

  describe "client managers" do
    before { set_time_cutoff_mode!(company, "remind") }

    it "see and acknowledge the cutoff, and move it only with a grant and a fresh sign-in check" do
      body = call(:get, "timekeeping_cutoff", as: client_manager)
      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("can_manage" => false)
      expect(body["cutoff"]).to include("pending_approval_scope" => "company", "stage" => "48h")
      expect(body["cutoff"]).not_to have_key("history")

      call(:post, "timekeeping_cutoff/acknowledge", body["notice"].slice("notice_id", "stage"), as: client_manager)
      expect(response).to have_http_status(:ok), response.body
      acknowledgement = TenantScope.with_company(company.id) { TimekeepingCutoffAcknowledgement.sole }
      expect(acknowledgement).to have_attributes(surface: "client", stage: "48h", user_id: client_manager.id)

      expect(move_cutoff(as: client_manager)["code"]).to eq("cutoff_forbidden")
      expect(response).to have_http_status(:forbidden)

      grant = grant_to(client_manager)
      expect(move_cutoff(as: client_manager, fva: [ 99_999, 99_999 ]).dig("clerk_error", "reason")).to eq("reverification-error")
      body = move_cutoff(as: client_manager)
      expect(response).to have_http_status(:created), response.body
      expect(body).to include("can_manage" => true)
      # Their own change: who and why, never record ids.
      expect(body["cutoff"]["history"].sole).to include("actor_kind" => "your_team", "actor_name" => client_manager.name, "reason" => "Holiday")
      expect(body["cutoff"]["history"].sole).not_to have_key("id")
      event = TenantScope.with_company(company.id) { TimekeepingCutoffEvent.sole }
      seen = call(:get, "timekeeping_cutoff", as: client_manager)
      expect(seen["cutoff"]["history"]).to eq(body["cutoff"]["history"])
      expect(call(:get, "timekeeping_cutoff", as: org_admin)["cutoff"]["history"].sole)
        .to include("id" => event.id, "reason" => event.reason, "actor_name" => event.actor_name, "actor_kind" => "your_team")

      # The firm's change: Cornerstone, what changed and when, never who or why.
      org_admin.update!(name: "Rina Firmstaff")
      move_cutoff(as: org_admin, version: 1, at: guam.local(2026, 12, 18, 10, 0), reason: "Firm schedule note")
      expect(response).to have_http_status(:created), response.body
      firm_change, own_change = call(:get, "timekeeping_cutoff", as: client_manager)["cutoff"]["history"]
      expect(firm_change.keys).to contain_exactly("action", "cutoff_at", "previous_cutoff_at", "created_at", "actor_kind")
      expect(firm_change["actor_kind"]).to eq("cornerstone")
      expect(own_change).to include("actor_kind" => "your_team", "reason" => "Holiday")
      expect(response.body).not_to include("Firm schedule note", "Rina Firmstaff")
      audit = TenantScope.with_company(company.id) { AuditLog.where(action: "timekeeping_cutoff#change", user_id: client_manager.id).sole }
      expect(audit.metadata["authority"]).to eq("source" => "grant", "grant_id" => grant.id)

      TenantScope.with_company(company.id) do
        grant.update!(revoked_at: Time.current, revoked_by_user: org_admin, revocation_reason: "Left")
      end
      expect(move_cutoff(as: client_manager, version: 2)["code"]).to eq("cutoff_forbidden")
    end

    it "have no way to read or change the mode" do
      grant_to(client_manager)
      process(:post, "/api/v1/admin/timekeeping_cutoff_mode", params: { mode: "off", reason: "x", expected_version: 1 },
        headers: headers_for(client_manager), as: :json)
      expect(response).to have_http_status(:forbidden)
      expect(stored_mode).to eq("remind")
    end
  end

  describe "the pay schedule's lock rule" do
    def save_schedule(as:, days:, **header_options)
      call(:put, "pay_schedule_settings", { pay_schedule_settings: {
        effective_on: "2026-12-20",
        pay_schedule: { frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0, period_anchor_date: "2026-12-20",
                        pay_date_rule: "days_after_period_end", pay_date_offset_days: 5, payroll_cutoff_days_before: 7,
                        time_tracking_cutoff_rule: current_schedule.time_tracking_cutoff_rule, time_tracking_cutoff_days: days,
                        payroll_cutoff_at_minutes: current_schedule.payroll_cutoff_at_minutes, timezone: "Pacific/Guam", notes: "Confirmed" },
        workweek: { starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", notes: "Confirmed" }
      } }, as: as, **header_options)
    end

    def current_schedule
      TenantScope.with_company(company.id) { CompanyPaySchedule.find_by!(company_id: company.id, ends_on: nil) }
    end

    it "needs an organization admin's own fresh sign-in check while the cutoff is on" do
      set_time_cutoff_mode!(company, "remind")
      [ staff(:admin), staff(:manager) ].each do |user|
        expect(save_schedule(as: user, days: 2)["code"]).to eq("cutoff_rule_forbidden"), user.role
        expect(response).to have_http_status(:forbidden)
      end

      body = save_schedule(as: org_admin, days: 2, fva: [ 30, 30 ])
      expect(response).to have_http_status(:forbidden)
      expect(body.dig("clerk_error", "reason")).to eq("reverification-error")
      expect(save_schedule(as: org_admin, days: 2, act: { "sub" => "user_support" })["error"]).to match(/Exit Sign in as/)
      expect(response).to have_http_status(:forbidden)
      expect(current_schedule.time_tracking_cutoff_days).to eq(3)

      save_schedule(as: org_admin, days: 2)
      expect(response).to have_http_status(:ok), response.body
      expect(current_schedule.time_tracking_cutoff_days).to eq(2)
    end

    it "asks for nothing extra when the lock rule stays the same or the cutoff is off" do
      save_schedule(as: staff(:admin), days: 2, fva: [ 30, 30 ])
      expect(response).to have_http_status(:ok), response.body
    end

    it "lets other staff save the rest of the schedule while the cutoff is on" do
      set_time_cutoff_mode!(company, "lock")
      save_schedule(as: staff(:admin), days: 3, fva: [ 30, 30 ])
      expect(response).to have_http_status(:ok), response.body
    end
  end
end
