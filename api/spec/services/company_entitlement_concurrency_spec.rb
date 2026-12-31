# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p1.06: company writers re-read PlatformEntitlements after their locks, so a
# concurrent entitlement write under the canonical order (Organization FOR
# SHARE -> Company FOR UPDATE for a company row, Organization FOR NO KEY
# UPDATE for an organization row) either commits first and is seen, or waits
# for the writer. Real connections, no deadlocks, no lock-order errors, and
# no unentitled write slips through.
RSpec.describe "Company entitlement enforcement concurrency", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @workers = []
    TenantScope.as_system(reason: "Create entitlement concurrency fixtures") do
      token = SecureRandom.hex(4)
      @organization = create(:organization, slug: "p106-org-#{token}", client_limit: 5)
      @company = create(:company, organization: @organization, name: "P1-06 Co #{token}", payroll_environment: "live",
        auto_create_fit_check: false)
      @admin = create(:user, company: @company, organization: @organization, role: "org_admin",
        email: "p106-admin-#{token}@example.test", clerk_id: "p106_admin_#{token}")
      @owner = create(:user, company: @company, organization: @organization, role: "super_admin",
        email: "p106-owner-#{token}@example.test", clerk_id: "p106_owner_#{token}")
      @client = create(:user, company: @company, organization: @organization, role: "client", client_access_level: "manager",
        email: "p106-client-#{token}@example.test", clerk_id: "p106_client_#{token}")
      CompanyAssignment.create!(user: @client, company: @company)
      @start = PayrollBusinessClock.today + 7
      create(:pay_period, company: @company, start_date: @start, end_date: @start + 13, pay_date: @start + 18)
      assigner.assign_company!(company: @company, plan_key: "portals_hr", enforcement_mode: "enforced")
    end
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    TenantScope.as_system(reason: "Remove entitlement concurrency fixtures") do
      pool.with_connection do |connection|
        connection.transaction do
          company_ids = [ @company.id ]
          connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
          CompanyModuleSwitch.where(company_id: company_ids).delete_all
          connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          PortalNotificationDelivery.where(company_id: company_ids).delete_all
          PortalNotificationEvent.where(company_id: company_ids).delete_all
          ClientPortalMessage.where(company_id: company_ids).delete_all
          ClientPortalThread.where(company_id: company_ids).delete_all
          ClientOperatingProfile.where(company_id: company_ids).delete_all
          PayPeriod.where(company_id: company_ids).delete_all
          CompanyEntitlement.where(company_id: company_ids).delete_all
          OrganizationEntitlement.where(organization_id: @organization.id).delete_all
          with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: @organization.id).delete_all }
          with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_ids).delete_all }
          CompanyAssignment.where(company_id: company_ids).delete_all
          User.where(id: [ @admin.id, @owner.id, @client.id ]).delete_all
          Organization.where(id: @organization.id).update_all(primary_company_id: nil)
          Company.where(id: company_ids).delete_all
          Organization.where(id: @organization.id).delete_all
        end
      end
    end
  end

  def assigner
    PlatformEntitlements::InitialAssigner.new(actor: @owner, reason: "Concurrency spec plan change")
  end

  def worker(&block)
    thread = Thread.new do
      pool.with_connection { TenantScope.with_company(@company.id, &block) }
    end
    thread.report_on_exception = false
    @workers << thread
    thread
  end

  def system_worker(&block)
    thread = Thread.new do
      pool.with_connection { TenantScope.as_system(reason: "Entitlement concurrency worker", &block) }
    end
    thread.report_on_exception = false
    @workers << thread
    thread
  end

  def backend_pid
    ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def outcome(thread)
    Timeout.timeout(15) { thread.value }
  end

  def wait_until_blocked(waiter, holder)
    Timeout.timeout(10) do
      pool.with_connection do |connection|
        sleep 0.01 until connection.select_value("SELECT #{Integer(holder)} = ANY(pg_blocking_pids(#{Integer(waiter)}))")
      end
    end
  end

  # Runs the entitlement write inside an open transaction and holds its locks
  # until released.
  def hold_entitlement_write(ready, release, &write)
    system_worker do
      ApplicationRecord.transaction do
        write.call
        ready << backend_pid
        pop(release)
      end
      :committed
    end
  end

  def revoke_portals_and_hr!
    assigner.assign_company!(company: @company, plan_key: "base", enforcement_mode: "enforced")
  end

  # The writer under test, reporting its connection first so the spec can
  # wait until it is blocked behind the entitlement write.
  def refusal_or(result, started, &block)
    worker do
      started << backend_pid
      block.call
      result
    rescue PlatformEntitlements::ModuleNotEntitled => error
      error.as_json
    end
  end

  def client_portal_writer
    client = User.find(@client.id)
    Class.new(ActionController::API) do
      include ClientPortalAccess
      public :client_portal_write_locks
      define_method(:current_user) { client }
    end.new
  end

  def race_against_revoke(&writer_block)
    ready = Queue.new
    release = Queue.new
    started = Queue.new
    holder = hold_entitlement_write(ready, release) { revoke_portals_and_hr! }
    holder_pid = pop(ready)

    writer = refusal_or(:written, started, &writer_block)
    wait_until_blocked(pop(started), holder_pid)
    release << true

    expect(outcome(holder)).to eq(:committed)
    outcome(writer)
  end

  it "refuses ModuleSwitch.turn_on! queued behind a revoke of Portals & HR" do
    result = race_against_revoke { ModuleSwitch.turn_on!(@company, "hr.checklists", actor: @admin, expected_id: nil) }

    expect(result).to include(code: "module_not_entitled", module_key: "company.portals_and_hr", switch_key: "hr.checklists")
    expect(TenantScope.with_company(@company.id) { CompanyModuleSwitch.where(company_id: @company.id).count }).to eq(0)
  end

  it "refuses ClientOperatingProfiles::UpdateService turning the client portal on behind a revoke" do
    TenantScope.with_company(@company.id) do
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(@company, effective_on: PayrollBusinessClock.today - 30)
          .merge(client_portal_enabled: false, reason: "Portal off")
      )
    end
    result = race_against_revoke do
      ClientOperatingProfiles::UpdateService.new(company: Company.find(@company.id), actor: @admin, effective_on: @start.iso8601,
        changes: { "client_portal_enabled" => true }, reason: "Open the portal", lock_version: 0).call
    end

    expect(result).to include(code: "module_not_entitled", switch_key: "client_portal_enabled")
    expect(TenantScope.with_company(@company.id) { ClientOperatingProfile.where(company_id: @company.id).pluck(:client_portal_enabled) }).to eq([ false ])
  end

  it "refuses a client portal write behind a revoke" do
    result = race_against_revoke do
      client_portal_writer.client_portal_write_locks(Company.find(@company.id), expected_organization_id: @organization.id) do
        ClientPortalThread.create!(company_id: @company.id, created_by: @client, subject: "Payroll question")
      end
    end

    expect(result).to include(code: "module_not_entitled", module_key: "company.portals_and_hr")
    expect(TenantScope.with_company(@company.id) { ClientPortalThread.where(company_id: @company.id).count }).to eq(0)
  end

  it "makes a revoke wait for a turn_on! and a client portal write that already hold their locks" do
    [
      -> { ModuleSwitch.turn_on!(@company, "hr.checklists", actor: @admin, expected_id: nil) },
      lambda do
        client_portal_writer.client_portal_write_locks(Company.find(@company.id), expected_organization_id: @organization.id) do
          ClientPortalThread.create!(company_id: @company.id, created_by: @client, subject: "Before the downgrade")
        end
      end
    ].each_with_index do |write, index|
      TenantScope.as_system(reason: "Restore the plan") { assigner.assign_company!(company: @company, plan_key: "portals_hr", enforcement_mode: "enforced") } if index.positive?
      ready = Queue.new
      release = Queue.new
      writer = worker do
        ApplicationRecord.transaction do
          write.call
          ready << backend_pid
          pop(release)
        end
        :written
      end
      writer_pid = pop(ready)

      started = Queue.new
      revoke = system_worker do
        started << backend_pid
        revoke_portals_and_hr!
        :committed
      end
      wait_until_blocked(pop(started), writer_pid)
      release << true

      expect(outcome(writer)).to eq(:written)
      expect(outcome(revoke)).to eq(:committed)
    end

    TenantScope.with_company(@company.id) do
      expect(CompanyModuleSwitch.where(company_id: @company.id).open.pluck(:key)).to eq([ "hr.checklists" ])
      expect(ClientPortalThread.where(company_id: @company.id).pluck(:subject)).to eq([ "Before the downgrade" ])
      expect(PlatformEntitlements.for_company(Company.find(@company.id)).plan_key).to eq("base")
    end
  end

  it "refuses an organization-owned switch behind an organization enforcement flip (Organization FOR NO KEY UPDATE)" do
    ready = Queue.new
    release = Queue.new
    started = Queue.new
    holder = hold_entitlement_write(ready, release) do
      assigner.assign_organization!(organization: Organization.find(@organization.id), enforcement_mode: "enforced")
    end
    holder_pid = pop(ready)

    writer = refusal_or(:turned_on, started) do
      ModuleSwitch.turn_on!(@company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: @admin, expected_id: nil)
    end
    wait_until_blocked(pop(started), holder_pid)
    release << true

    expect(outcome(holder)).to eq(:committed)
    expect(outcome(writer)).to include(code: "module_not_entitled", module_key: "org.firm_ops", enforcement_scope: "organization")
    expect(TenantScope.with_company(@company.id) { CompanyModuleSwitch.where(company_id: @company.id).count }).to eq(0)
  end
end
