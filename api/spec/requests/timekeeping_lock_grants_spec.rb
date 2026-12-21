# frozen_string_literal: true

require "rails_helper"

# W-D: who may lock a company's time. Organization admins always; other firm
# staff and client managers only with a live per-company grant; everyone's lock,
# unlock, cutoff change and grant change needs a fresh sign-in check.
RSpec.describe "Time-lock authority and grants", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization, subdomain_slug: "lock-grants") }
  let(:other_company) { create_live_demo_company(organization: organization, name: "Other", fixture_key: "lock-grants-other") }
  let(:org_admin) { staff(:org_admin) }
  let(:admin) { staff(:admin) }
  let(:accountant) { staff(:accountant, assigned: true) }
  let(:client_manager) { client("manager") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "manager@lock-grants.example,viewer@lock-grants.example,colleague@lock-grants.example"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 14)) { example.run }
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    [ company, other_company ].each do |target|
      TenantScope.with_company(target.id) do
        ModuleSwitch.turn_on_for_demo!(target, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      end
    end
  end

  def staff(role, assigned: false)
    create(:user, role: role, organization: organization, company: company, clerk_id: "user_lock_#{role}", name: role.to_s.titleize).tap do |user|
      CompanyAssignment.create!(user: user, company: company) if assigned
    end
  end

  def client(level)
    create(:user, organization: organization, company: company, role: :client, client_access_level: level,
      email: "#{level}@lock-grants.example", clerk_id: "user_lock_client_#{level}").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end

  def headers_for(user, target: company, fva: [ 0, 0 ], **claims)
    bearer(user.clerk_id, fva: fva, two_factor_enabled: true, **claims).merge("X-Company-Id" => target.id.to_s)
  end

  def call(verb, path, params = {}, as:, **header_options)
    scope = as.client? ? "client" : "admin"
    process(verb, "/api/v1/#{scope}/#{path}", params: params, headers: headers_for(as, **header_options), as: (verb == :get ? nil : :json))
    response.parsed_body
  end

  def grant_to(user, **attributes)
    TenantScope.with_company(company.id) { create(:timekeeping_lock_grant, company: company, user: user, granted_by_user: org_admin, **attributes) }
  end

  def lock_as(user, key: SecureRandom.hex(8), starts_on: "2026-12-01", ends_on: "2026-12-05", reason: "Reviewed", **options)
    call(:post, "timekeeping_period_locks", { action_key: key, starts_on: starts_on, ends_on: ends_on, reason: reason }, as: user, **options)
  end

  def unlock_as(user, id, key: SecureRandom.hex(8), reason: "Late timesheet", **options)
    call(:post, "timekeeping_period_locks/#{id}/unlock", { action_key: key, reason: reason }, as: user, **options)
  end

  def expect_refused(code = nil)
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body["code"]).to eq(code) if code
  end

  def audit(action)
    TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: action).order(:id).last }
  end

  # The staff Time lock page: the company list says who gets it, and everything
  # on it answers without shift review access.
  describe "the Time lock page for staff given a grant" do
    def company_flag(user, target: company)
      get "/api/v1/companies", headers: headers_for(user)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.fetch("companies").find { |row| row["id"] == target.id }&.fetch("can_lock_time", :absent)
    end

    it "lets an accountant with a grant load the cutoff and locks, and lock time, with no shift review access" do
      grant_to(accountant)

      expect(company_flag(accountant)).to be(true)
      call(:get, "timekeeping_reviews", as: accountant)
      expect(response).to have_http_status(:forbidden)
      body = call(:get, "timekeeping_period_locks", as: accountant)
      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("can_lock" => true, "can_unlock" => true)
      lock_as(accountant)
      expect(response).to have_http_status(:created), response.body
      unlock_as(accountant, response.parsed_body.dig("lock", "id"))
      expect(response).to have_http_status(:ok), response.body
    end

    it "keeps an accountant without a live grant out" do
      expect(company_flag(accountant)).to be(false)
      call(:get, "timekeeping_period_locks", as: accountant)
      expect_refused
      lock_as(accountant)
      expect_refused("period_lock_unauthorized")

      grant_to(accountant, granted_at: 3.days.ago, expires_at: 1.day.ago)
      expect(company_flag(accountant)).to be(false)
    end

    it "flags only the granted client, only while its phone clock is on, and never a client login" do
      CompanyAssignment.create!(user: accountant, company: other_company)
      grant_to(accountant)
      grant_to(client_manager, grantee_kind: "client")

      expect(company_flag(accountant, target: other_company)).to be(false)
      expect(company_flag(client_manager)).to eq(:absent)
      # Organization admins need no grant and use Review shifts.
      expect(company_flag(org_admin)).to be(false)

      allow(ModuleSwitch).to receive(:enabled_company_ids).and_call_original
      allow(ModuleSwitch).to receive(:enabled_company_ids).with(anything, Timekeeping::PhoneClock::SWITCH_KEY).and_return([])
      expect(company_flag(accountant)).to be(false)
    end

    it "drops the flag when the person is no longer assigned to the client's work" do
      grant_to(accountant)
      allow(Timekeeping::LockAuthority).to receive(:allowed?).and_return(false)
      expect(company_flag(accountant)).to be(false)
    end
  end

  describe "locking and unlocking" do
    it "always allows an organization admin and records that the right came from the role" do
      id = lock_as(org_admin).dig("lock", "id")
      expect(response).to have_http_status(:created), response.body
      unlock_as(org_admin, id)
      expect(response).to have_http_status(:ok), response.body
      expect(audit("timekeeping_period_lock#unlock").metadata["authority"]).to eq("source" => "role")
    end

    it "refuses a firm admin, accountant and client manager without a grant, and allows each with one" do
      [ admin, accountant, client_manager ].each_with_index do |user, index|
        expect(call(:get, "timekeeping_period_locks", as: user)).not_to include("can_lock" => true)
        lock_as(user)
        expect_refused("period_lock_unauthorized")

        grant = grant_to(user)
        expect(call(:get, "timekeeping_period_locks", as: user))
          .to include("can_lock" => true, "can_unlock" => true, "can_correct_locked_time" => true)
        id = lock_as(user, starts_on: "2026-11-0#{index + 1}", ends_on: "2026-11-0#{index + 1}").dig("lock", "id")
        expect(response).to have_http_status(:created), response.body
        expect(audit("timekeeping_period_lock#lock").metadata["authority"]).to eq("source" => "grant", "grant_id" => grant.id)
        unlock_as(user, id)
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "keeps a grant to its own company" do
      CompanyAssignment.create!(user: accountant, company: other_company)
      grant_to(accountant)
      lock_as(accountant, target: other_company)
      expect_refused("period_lock_unauthorized")
    end

    it "stops working once the grant is revoked or expired, or the login is deactivated, unassigned or no longer a manager" do
      id = lock_as(org_admin).dig("lock", "id")
      refused = -> { unlock_as(client_manager, id); expect(response).to have_http_status(:forbidden), response.body }
      allowed = -> { TenantScope.with_company(company.id) { Timekeeping::LockAuthority.allowed?(user: User.find(client_manager.id), company: company, audience: :client) } }

      grant = grant_to(client_manager, expires_at: 1.hour.from_now)
      expect(allowed.call).to be(true)
      started_at = Time.current
      travel 1.hour
      expect(allowed.call).to be(false)
      refused.call
      travel_to started_at

      TenantScope.with_company(company.id) do
        grant.update!(revoked_at: Time.current, revoked_by_user: org_admin, revocation_reason: "Left")
      end
      expect(allowed.call).to be(false)
      refused.call

      grant_to(client_manager)
      expect(allowed.call).to be(true)
      client_manager.update!(client_access_level: "viewer")
      expect(allowed.call).to be(false)
      refused.call
      client_manager.update!(client_access_level: "manager")

      client_manager.update!(active: false)
      expect(allowed.call).to be(false)
      refused_status = -> { unlock_as(client_manager, id); expect(response.status).to be_in([ 401, 403 ]) }
      refused_status.call
      client_manager.update!(active: true)

      client_manager.company_assignments.find_by!(company: company).update!(expires_at: 1.second.ago)
      expect(allowed.call).to be(false)
      refused_status.call
      expect(TenantScope.with_company(company.id) { TimekeepingPeriodLock.find(id) }).to be_locked
    end

    it "never lets staff lock time for a closed firm, or from a practice-only login" do
      super_admin = staff(:super_admin)
      allowed = ->(user) { Timekeeping::LockAuthority.allowed?(user: user, company: Company.find(company.id)) }
      TenantScope.with_company(company.id) do
        expect(allowed.call(super_admin)).to be(true)
        expect(Timekeeping::LockAuthority.can_administer?(user: super_admin, company: company)).to be(true)

        allow(org_admin).to receive(:practice_company_id?).and_return(true)
        expect(allowed.call(org_admin)).to be(false)

        organization.update_columns(status: "inactive")
        expect(allowed.call(super_admin)).to be(false)
        expect(Timekeeping::LockAuthority.can_administer?(user: super_admin, company: Company.find(company.id))).to be(false)
      end
    end

    it "doesn't carry a staff grant over to the client side or the other way round" do
      grant_to(client_manager, grantee_kind: "staff")
      lock_as(client_manager)
      expect_refused("period_lock_unauthorized")
    end

    it "rechecks the grant under the write's own locks" do
      grant = grant_to(accountant)
      service = Timekeeping::PeriodLocks.new
      TenantScope.with_company(company.id) do
        grant.update!(revoked_at: Time.current, revoked_by_user: org_admin, revocation_reason: "Left")
        expect do
          service.lock!(company: company, actor: accountant, starts_on: "2026-12-01", ends_on: "2026-12-05", reason: "x", action_key: "raced")
        end.to raise_error(Timekeeping::PeriodLocks::ForbiddenError)
      end
    end

    it "asks for a fresh sign-in check, after the permission check, and refuses Sign in as and View As" do
      grant_to(client_manager)
      [ org_admin, client_manager ].each do |user|
        lock_as(user, fva: [ 30, 30 ])
        expect_refused
        expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")
        lock_as(user, act: { "sub" => "user_support" })
        expect_refused("impersonation_forbidden")
      end
      lock_as(admin, fva: [ 30, 30 ])
      expect_refused("period_lock_unauthorized")

      id = lock_as(org_admin).dig("lock", "id")
      unlock_as(org_admin, id, fva: [ 30, 30 ])
      expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")

      TenantScope.with_company(company.id) do
        Current.set(view_as_grant: ViewAsGrant.new) do
          [ [ org_admin, :staff ], [ client_manager, :client ] ].each do |user, audience|
            expect(Timekeeping::LockAuthority.allowed?(user: user, company: company, audience: audience)).to be(false)
          end
        end
      end
    end
  end

  describe "time inside a lock" do
    it "denies can_correct_locked_time, and the override itself, to a client manager without a grant" do
      worker = create(:employee, company: company, department: nil)
      shift_id = call(:post, "timekeeping_team/staff_assisted_entries",
        { employee_id: worker.id, action_key: "record", reason: "Timesheet", recovery_source: "missed_punch",
          clocked_in_at: "2026-12-03T09:00:00+10:00", clocked_out_at: "2026-12-03T15:00:00+10:00" }, as: client_manager).dig("shift", "id")
      lock_as(org_admin)

      detail = call(:get, "timekeeping_reviews/shifts/#{shift_id}", as: client_manager)
      expect(detail["can_correct_locked_time"]).to be(false)
      expect(call(:get, "timekeeping_reviews", as: client_manager)["can_correct_locked_time"]).to be(false)
      rev = detail.dig("shift", "source_revision")
      fix = { action_key: "fix", corrected_clocked_in_at: "2026-12-03T09:00:00+10:00", corrected_clocked_out_at: "2026-12-03T14:00:00+10:00",
              reason: "Left early", expected_correction_revision: rev["correction_revision"], expected_decision_number: rev["decision_number"],
              expected_revision_token: rev["revision_token"], locked_period_override: true }
      call(:post, "timekeeping_reviews/shifts/#{shift_id}/corrections", fix, as: client_manager)
      expect_refused("period_lock_override_unauthorized")

      grant = grant_to(client_manager)
      expect(call(:get, "timekeeping_reviews", as: client_manager)["can_correct_locked_time"]).to be(true)
      call(:post, "timekeeping_reviews/shifts/#{shift_id}/corrections", fix, as: client_manager)
      expect(response).to have_http_status(:created), response.body
      expect(audit("timekeeping_period_lock#authorized_override").metadata)
        .to include("override_of" => "correction", "authority" => { "source" => "grant", "grant_id" => grant.id })

      detail = call(:get, "timekeeping_reviews/shifts/#{shift_id}", as: client_manager)
      expect(response).to have_http_status(:ok), response.body
      rev = detail.dig("shift", "source_revision")
      call(:post, "timekeeping_reviews/shifts/#{shift_id}/decisions",
        { action_key: "approve", review_status: "approved", reason: "Checked", expected_correction_revision: rev["correction_revision"],
          expected_decision_number: rev["decision_number"], expected_revision_token: rev["revision_token"], locked_period_override: true },
        as: client_manager)
      expect(response).to have_http_status(:created), response.body
      expect(audit("timekeeping_period_lock#authorized_override").metadata)
        .to include("override_of" => "decision", "authority" => { "source" => "grant", "grant_id" => grant.id })
    end
  end

  # Client managers see "Cornerstone" for the firm's locks and unlocks, never a
  # staff name or reason; their own team's entries keep names and reasons.
  describe "what client managers see of locked dates" do
    let(:staff_reason) { "Firm close for the Guam payroll run" }
    let(:team_reason) { "Our timesheets are checked" }

    before do
      org_admin.update!(name: "Rina Firmstaff")
      client_manager.update!(name: "Tomas Teamlead")
      grant_to(client_manager, grantee_kind: "client")
    end

    def lock_row(body, starts_on) = body.fetch("locks").find { |row| row["starts_on"] == starts_on }

    it "shows the client team's own entries in full and the firm's as Cornerstone, in the list and in every response" do
      staff_lock = lock_as(org_admin, starts_on: "2026-12-01", ends_on: "2026-12-02", reason: staff_reason)["lock"]
      team_lock = lock_as(client_manager, starts_on: "2026-12-03", ends_on: "2026-12-04", reason: team_reason)
      expect(response).to have_http_status(:created), response.body
      expect(team_lock["lock"]).to include("locked_by" => "Tomas Teamlead", "locked_by_kind" => "your_team", "lock_reason" => team_reason)

      # The client unlocks the firm's lock: the answer names them, not the firm.
      unlocked = unlock_as(client_manager, staff_lock["id"], reason: "Missed punch fixed")["lock"]
      expect(response).to have_http_status(:ok), response.body
      expect(unlocked).to include("locked_by" => "Cornerstone", "locked_by_kind" => "cornerstone", "lock_reason" => nil,
        "unlocked_by" => "Tomas Teamlead", "unlocked_by_kind" => "your_team", "unlock_reason" => "Missed punch fixed")
      # The firm unlocks the client's lock.
      unlock_as(org_admin, team_lock.dig("lock", "id"), reason: "Firm correction for an audit")
      expect(response).to have_http_status(:ok), response.body

      body = call(:get, "timekeeping_period_locks", as: client_manager)
      expect(response).to have_http_status(:ok), response.body
      expect(lock_row(body, "2026-12-01")).to include("locked_by" => "Cornerstone", "lock_reason" => nil,
        "unlocked_by" => "Tomas Teamlead", "unlock_reason" => "Missed punch fixed")
      expect(lock_row(body, "2026-12-03")).to include("locked_by" => "Tomas Teamlead", "lock_reason" => team_reason,
        "unlocked_by" => "Cornerstone", "unlocked_by_kind" => "cornerstone", "unlock_reason" => nil)
      expect(lock_row(body, "2026-12-03")).to include("locked_at", "unlocked_at", "status" => "unlocked", "ends_on" => "2026-12-04")
      expect(response.body).not_to include("Rina Firmstaff", staff_reason, "Firm correction for an audit", org_admin.email)

      # A refusal carries the lock too: the firm's unlock stays hidden there.
      unlock_as(client_manager, team_lock.dig("lock", "id"))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.dig("lock")).to include("unlocked_by" => "Cornerstone", "unlock_reason" => nil)
      expect(response.body).not_to include("Rina Firmstaff", "Firm correction for an audit")

      # A lock the firm still holds, refused for overlapping: dates only.
      held = lock_as(org_admin, starts_on: "2026-12-05", ends_on: "2026-12-05", reason: staff_reason)
      lock_as(client_manager, starts_on: "2026-12-05", ends_on: "2026-12-05", reason: team_reason)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["locked_period"]).to eq("id" => held.dig("lock", "id"), "starts_on" => "2026-12-05", "ends_on" => "2026-12-05")
      expect(response.body).not_to include("Rina Firmstaff", staff_reason)
    end

    it "keeps every name and reason for staff" do
      staff_lock = lock_as(org_admin, starts_on: "2026-12-01", ends_on: "2026-12-02", reason: staff_reason)["lock"]
      lock_as(client_manager, starts_on: "2026-12-03", ends_on: "2026-12-04", reason: team_reason)
      unlock_as(client_manager, staff_lock["id"], reason: "Missed punch fixed")

      body = call(:get, "timekeeping_period_locks", as: org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(lock_row(body, "2026-12-01")).to include("locked_by" => "Rina Firmstaff", "locked_by_kind" => "cornerstone", "lock_reason" => staff_reason,
        "unlocked_by" => "Tomas Teamlead", "unlocked_by_kind" => "your_team", "unlock_reason" => "Missed punch fixed")
      expect(lock_row(body, "2026-12-03")).to include("locked_by" => "Tomas Teamlead", "locked_by_kind" => "your_team", "lock_reason" => team_reason,
        "unlocked_by" => nil, "unlocked_by_kind" => nil)
    end

    it "never treats another company's client login as this company's team, and keeps each company's list to itself" do
      outsider = create(:user, organization: organization, company: other_company, role: :client, client_access_level: "manager",
        name: "Odile Otherco", email: "viewer@lock-grants.example", clerk_id: "user_lock_other_manager")
      CompanyAssignment.create!(user: outsider, company: other_company)
      # A row with no recorded kind (as from before kinds were recorded) reads as the firm's.
      TenantScope.with_company(company.id) do
        TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 11, 1), ends_on: Date.new(2026, 11, 2), status: "locked",
          lock_reason: "Other company's note", locked_by_user: outsider, locked_at: 1.day.ago, action_key: "outsider-lock", request_fingerprint: "f" * 64)
      end
      lock_as(client_manager, starts_on: "2026-12-03", ends_on: "2026-12-04", reason: team_reason)

      body = call(:get, "timekeeping_period_locks", as: client_manager)
      expect(lock_row(body, "2026-11-01")).to include("locked_by" => "Cornerstone", "locked_by_kind" => "cornerstone", "lock_reason" => nil)
      expect(response.body).not_to include("Odile Otherco", "Other company's note")

      call(:get, "timekeeping_period_locks", as: outsider, target: company)
      expect(response).to have_http_status(:forbidden)
      expect(response.body).not_to include("Tomas Teamlead", team_reason)
    end

    # Which side made a change is recorded when it is made, never read from
    # the actor's role or assignments later.
    it "keeps a firm lock hidden after the staff login that made it becomes one of the client's managers" do
      accountant.update!(name: "Sam Formerstaff")
      grant_to(accountant)
      lock_as(accountant, starts_on: "2026-12-01", ends_on: "2026-12-02", reason: staff_reason)
      expect(response).to have_http_status(:created), response.body
      accountant.update_columns(role: User.roles[:client], client_access_level: "manager")

      body = call(:get, "timekeeping_period_locks", as: client_manager)
      expect(response).to have_http_status(:ok), response.body
      expect(lock_row(body, "2026-12-01")).to include("locked_by" => "Cornerstone", "locked_by_kind" => "cornerstone", "lock_reason" => nil)
      expect(response.body).not_to include("Sam Formerstaff", staff_reason)
    end

    it "keeps the client team's lock theirs after the manager who made it loses their assignment" do
      colleague = create(:user, organization: organization, company: company, role: :client, client_access_level: "manager",
        name: "Lena Colleague", email: "colleague@lock-grants.example", clerk_id: "user_lock_colleague")
      CompanyAssignment.create!(user: colleague, company: company)
      lock_as(client_manager, starts_on: "2026-12-03", ends_on: "2026-12-04", reason: team_reason)
      expect(response).to have_http_status(:created), response.body
      # Removed from the company (the row is deleted) and moved to another one.
      client_manager.company_assignments.find_by!(company: company).destroy!
      client_manager.update_columns(company_id: other_company.id)

      body = call(:get, "timekeeping_period_locks", as: colleague)
      expect(response).to have_http_status(:ok), response.body
      expect(lock_row(body, "2026-12-03")).to include("locked_by" => "Tomas Teamlead", "locked_by_kind" => "your_team", "lock_reason" => team_reason)
    end
  end

  describe "managing grants" do
    it "lets an organization admin grant, list and revoke with an audit trail" do
      accountant && client_manager && admin
      body = call(:get, "timekeeping_lock_grants", as: org_admin)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(body["candidates"].map { |row| [ row["id"], row["kind"] ] })
        .to contain_exactly([ admin.id.to_s, "staff" ], [ accountant.id.to_s, "staff" ], [ client_manager.id.to_s, "client" ])

      grant = call(:post, "timekeeping_lock_grants", { user_id: accountant.id, reason: "Closes this client", expires_on: "2026-12-31" }, as: org_admin)["grant"]
      expect(response).to have_http_status(:created), response.body
      expect(grant).to include("status" => "active", "in_effect" => true, "kind" => "staff", "expires_on" => "2026-12-31")
      expect(audit("timekeeping_lock_grant#granted").metadata).to include("grantee_user_id" => accountant.id, "reason" => "Closes this client")
      call(:post, "timekeeping_lock_grants", { user_id: accountant.id, reason: "Again" }, as: org_admin)
      expect(response).to have_http_status(:conflict)

      accountant.company_assignments.find_by!(company: company).update!(expires_at: 1.second.ago)
      expect(call(:get, "timekeeping_lock_grants", as: org_admin)["grants"].sole).to include("status" => "active", "in_effect" => false)

      call(:post, "timekeeping_lock_grants/#{grant['id']}/revoke", { reason: " " }, as: org_admin)
      expect(response).to have_http_status(:unprocessable_entity)
      revoked = call(:post, "timekeeping_lock_grants/#{grant['id']}/revoke", { reason: "Moved teams" }, as: org_admin)["grant"]
      expect(revoked).to include("status" => "revoked", "revoked_by" => org_admin.name, "revocation_reason" => "Moved teams")
      expect(audit("timekeeping_lock_grant#revoked").metadata).to include("reason" => "Moved teams")
      call(:post, "timekeeping_lock_grants/#{grant['id']}/revoke", { reason: "Again" }, as: org_admin)
      expect(response).to have_http_status(:conflict)
    end

    it "always lists every unrevoked grant, live ones first, however much history there is" do
      stub_const("Timekeeping::LockGrants::LIST_LIMIT", 1)
      expired = grant_to(admin, granted_at: 1.hour.ago, expires_at: 1.minute.ago)
      live = grant_to(accountant, granted_at: 2.days.ago)
      2.times { |index| grant_to(client_manager, granted_at: (index + 1).hours.ago, revoked_at: index.minutes.ago, revoked_by_user: org_admin, revocation_reason: "Done") }

      grants = call(:get, "timekeeping_lock_grants", as: org_admin)["grants"]
      expect(grants.map { |row| [ row["id"], row["status"] ] })
        .to eq([ [ live.id.to_s, "active" ], [ expired.id.to_s, "expired" ], [ grants.last["id"], "revoked" ] ])
    end

    it "replaces an expired grant, keeping the old one as history" do
      old = grant_to(accountant, granted_at: 2.days.ago, expires_at: 1.day.ago)
      call(:post, "timekeeping_lock_grants", { user_id: accountant.id, reason: "Another month" }, as: org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(TenantScope.with_company(company.id) { old.reload }).to have_attributes(
        revoked?: true, revocation_reason: "Expired, replaced by a new grant"
      )
    end

    it "says the role changed when it replaces a grant from the person's old side" do
      old = grant_to(accountant, grantee_kind: "client")
      call(:post, "timekeeping_lock_grants", { user_id: accountant.id, reason: "Joined the firm" }, as: org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(TenantScope.with_company(company.id) { old.reload.revocation_reason }).to eq("Role changed, replaced by a new grant")
    end

    it "refuses everyone else, with or without a grant, and any request without a fresh sign-in check" do
      grant_to(admin)
      grant_to(accountant)
      input = { user_id: client_manager.id, reason: "x" }
      [ admin, accountant ].each do |user|
        %w[timekeeping_lock_grants timekeeping_lock_grants/1/revoke].each { |path| call(:post, path, input, as: user); expect_refused }
        call(:get, "timekeeping_lock_grants", as: user)
        expect_refused
      end
      process(:post, "/api/v1/admin/timekeeping_lock_grants", params: input, headers: headers_for(client_manager), as: :json)
      expect_refused

      %w[timekeeping_lock_grants timekeeping_lock_grants/1/revoke].each do |path|
        call(:post, path, input, as: org_admin, fva: [ 30, 30 ])
        expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")
        call(:post, path, input, as: org_admin, act: { "sub" => "user_support" })
        expect_refused
      end
      expect(TenantScope.with_company(company.id) { TimekeepingLockGrant.where(user: client_manager) }).to be_empty
    end

    it "refuses people who could not use it, bad dates, and another company's grant" do
      elsewhere = create(:organization)
      outsider = create(:user, role: :accountant, organization: elsewhere, company: create(:company, organization: elsewhere),
        clerk_id: "user_lock_outsider")
      unassigned = create(:user, role: :manager, organization: organization, company: other_company, clerk_id: "user_lock_unassigned")
      [ outsider, unassigned, client("viewer"), org_admin ].each do |user|
        call(:post, "timekeeping_lock_grants", { user_id: user.id, reason: "x" }, as: org_admin)
        expect(response.parsed_body["code"]).to eq("invalid_user"), user.role
      end
      [ "2026-12-06", "soon", "2026-13-01" ].each do |date|
        call(:post, "timekeeping_lock_grants", { user_id: accountant.id, reason: "x", expires_on: date }, as: org_admin)
        expect(response.parsed_body["code"]).to eq("invalid_expiry"), date
      end

      grant = grant_to(accountant)
      call(:post, "timekeeping_lock_grants/#{grant.id}/revoke", { reason: "x" }, as: org_admin, target: other_company)
      expect(response).to have_http_status(:not_found)
    end
  end
end
