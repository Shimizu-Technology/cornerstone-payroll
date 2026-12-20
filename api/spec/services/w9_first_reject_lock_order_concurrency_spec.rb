# frozen_string_literal: true

require "rails_helper"
require "timeout"

# On real connections: staff rejecting a new-hire request while a manager
# requests a W-9 first. Both take the company first, so the second one waits
# and then sees what the first committed; neither deadlocks.
RSpec.describe "Reject and Request a W-9 first lock order", :postgres_concurrency do
  self.use_transactional_tests = false

  include W9SpecHelpers
  include OnboardingSlice2Helpers

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    stub_w9_fingerprint_key!
    @workers = []
    @company = create(:company, name: "Lock Sample #{SecureRandom.hex(4)}")
    @admin = create(:user, role: :org_admin, company: @company, organization: @company.organization)
    @manager = create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: @company,
      organization: @company.organization)
    slice2_gates_on!(@company, @admin)
    scoped do
      @hire = create(:employee, company: @company, department: create(:department, company: @company),
        status: "inactive", portal_pending_approval: true)
      @request = create(:employee_change_request, company: @company, employee: @hire, requested_by: @manager, request_kind: "create")
    end
  end

  after do
    @workers.each { |thread| thread.join(15) || raise("A worker is still running") }
    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      tables = connection.select_values(<<~SQL)
        SELECT c.table_name FROM information_schema.columns c
        JOIN information_schema.tables t USING (table_schema, table_name)
        WHERE c.table_schema = 'public' AND c.column_name = 'company_id' AND t.table_type = 'BASE TABLE'
      SQL
      tables.each { |table| connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id = #{@company.id}") }
      Company.where(id: @company.id).delete_all
      Organization.where(id: @company.organization_id).delete_all
    end
  end

  def scoped(&) = TenantScope.with_company(@company.id, &)

  # Runs the block on its own connection; its value is the block's, or the error.
  def worker(pids: nil)
    thread = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET lock_timeout = '10s'")
        pids << connection.select_value("SELECT pg_backend_pid()") if pids
        scoped { yield }
      rescue StandardError => error
        error
      ensure
        connection.execute("RESET lock_timeout")
      end
    end
    @workers << thread
    thread
  end

  def wait_until_blocked(pids)
    pid = Timeout.timeout(10) { pids.pop }
    Timeout.timeout(10) do
      sleep 0.02 until pool.with_connection do |connection|
        connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
      end == "Lock"
    end
  end

  def value(thread) = Timeout.timeout(20) { thread.value }

  # As the admin controller does: the decision and its audit record commit together.
  def reject!
    EmployeeChangeRequest.transaction do
      EmployeeChangeRequest.find(@request.id).reject!(actor: User.find(@admin.id), review_notes: "Synthetic")
      AuditLog.record!(user: @admin, company_id: @company.id, action: "employee_change_requests#reject",
        record_type: "employee_change_requests", record_id: @request.id, metadata: { employee_id: @hire.id })
    end
    :rejected
  end

  def request_w9_first!
    W9IntakeContractors::RequestW9First.call!(company: Company.find(@company.id), actor: User.find(@manager.id),
      employee: Employee.find(@hire.id), attrs: { contractor_type: "individual" })
  end

  it "makes a reject that arrives during Request a W-9 first wait for it, then refuses it" do
    held = Queue.new
    release = Queue.new
    allow(OnboardingFormAccess).to receive(:lock_company!).and_wrap_original do |original, *args|
      original.call(*args).tap do
        held << true
        Timeout.timeout(15) { release.pop }
      end
    end
    w9_first = worker { request_w9_first! }
    Timeout.timeout(10) { held.pop }
    pids = Queue.new
    rejection = worker(pids: pids) { reject! }
    wait_until_blocked(pids)
    release << true

    expect(value(w9_first)).to be_a(W9IntakeContractors::RequestW9First::Result)
    expect(value(rejection)).to be_a(ActiveRecord::RecordInvalid)
    scoped do
      expect(@request.reload.status).to eq("superseded")
      expect(@hire.reload.w9_intake_pending).to be(true)
      expect(AuditLog.where(action: "employee_change_requests#reject", record_id: @request.id)).to be_empty
    end
  end

  it "makes Request a W-9 first wait for a reject that came first, then refuses it" do
    held = Queue.new
    release = Queue.new
    rejection = worker do
      EmployeeChangeRequest.transaction do
        reject!.tap do
          held << true
          Timeout.timeout(15) { release.pop }
        end
      end
    end
    Timeout.timeout(10) { held.pop }
    pids = Queue.new
    w9_first = worker(pids: pids) { request_w9_first! }
    wait_until_blocked(pids)
    release << true

    expect(value(rejection)).to eq(:rejected)
    expect(value(w9_first)).to be_a(W9IntakeContractors::Conflict)
    scoped do
      expect(@request.reload.status).to eq("rejected")
      expect(@hire.reload.w9_intake_pending).to be(false)
    end
  end
end
