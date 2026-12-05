# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 canonical lock chain and retained evidence concurrency", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:phase1_key) { ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY }

  before do
    TenantScope.as_system(reason: "Create Phase 1 concurrency fixtures") do
      @token = SecureRandom.hex(4)
      @organization = create(:organization, slug: "p1-lock-org-#{@token}", client_limit: 5)
      @company = create(:company,
        organization: @organization,
        name: "Phase 1 Demo Co #{@token}",
        payroll_environment: "live",
        demo: true,
        subdomain_slug: "p1-demo-#{@token}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p1-lock-#{@token}" })
      @actor = create(:user,
        company: @company,
        organization: @organization,
        role: "org_admin",
        email: "p1-lock-#{@token}@example.test",
        clerk_id: "p1_lock_admin_#{@token}")
    end
    TenantScope.with_company(@company.id) do
      @phase1_switch = ModuleSwitch.turn_on_for_demo!(@company, phase1_key, actor: @actor, expected_id: nil)
      @checklists_switch = ModuleSwitch.turn_on_for_demo!(@company, "hr.checklists", actor: @actor, expected_id: nil)
    end
    @workers = []
  end

  after do
    @workers&.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end
    next unless @company

    TenantScope.as_system(reason: "Remove Phase 1 concurrency fixtures") do
      pool.with_connection do |connection|
        connection.transaction do
          PortalMessageAttachment.where(company_id: @company.id).delete_all
          ClientPortalMessage.where(company_id: @company.id).delete_all
          ClientPortalThread.where(company_id: @company.id).delete_all
          connection.execute("ALTER TABLE client_documents DISABLE TRIGGER retained_client_documents_delete")
          connection.execute("ALTER TABLE client_documents DISABLE TRIGGER hard_retained_client_documents_update")
          ClientDocument.where(company_id: @company.id).delete_all
          connection.execute("ALTER TABLE client_documents ENABLE TRIGGER hard_retained_client_documents_update")
          connection.execute("ALTER TABLE client_documents ENABLE TRIGGER retained_client_documents_delete")
          EmployeeAppClerkRevocation.where(organization_id: @organization.id).delete_all
          connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
          CompanyModuleSwitch.where(company_id: @company.id).delete_all
          connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          AuditLog.where(organization_id: @organization.id).delete_all
          User.where(id: @actor.id).delete_all
          Company.where(id: @company.id).delete_all
          Organization.where(id: @organization.id).delete_all
        end
      end
    end
  end

  def worker(&block)
    thread = Thread.new do
      pool.with_connection do
        TenantScope.with_company(@company.id, &block)
      end
    end
    @workers << thread
    thread
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def outcome(thread)
    Timeout.timeout(10) { thread.value }
  end

  def pg_pid
    pool.with_connection { |connection| connection.select_value("SELECT pg_backend_pid()").to_i }
  end

  def wait_until_blocked(waiter, holder)
    Timeout.timeout(10) do
      pool.with_connection do |connection|
        until connection.select_value("SELECT #{Integer(holder)} = ANY(pg_blocking_pids(#{Integer(waiter)}))")
          sleep 0.01
        end
      end
    end
  end

  it "serializes ModuleSwitch.with_open_locks and concurrent ModuleSwitch.turn_off! without deadlocking" do
    holding, release, closing = Array.new(3) { Queue.new }

    writer = worker do
      ModuleSwitch.with_open_locks(@company, [ phase1_key, "hr.checklists" ]) do |locked|
        holding << pg_pid
        pop(release)
        locked.fetch(:activations).transform_values(&:id)
      end
    end

    holder_pid = pop(holding)
    closer = worker do
      closing << pg_pid
      ModuleSwitch.turn_off!(@company, phase1_key, actor: @actor, expected_id: @phase1_switch.id, reason: "Concurrent switch-off")
    end

    wait_until_blocked(pop(closing), holder_pid)
    release << true

    expect(outcome(writer)).to eq(
      phase1_key => @phase1_switch.id,
      "hr.checklists" => @checklists_switch.id
    )
    expect(outcome(closer)).not_to be_open

    TenantScope.with_company(@company.id) do
      expect(ModuleSwitch.on?(@company, phase1_key)).to be(false)
      expect(ModuleSwitch.on?(@company, "hr.checklists")).to be(true)
    end
  ensure
    release << true
  end

  it "serializes ModuleSwitch.with_open_locks and concurrent EmployeeAppSwitch::DemoStop on organization -> company without deadlocking" do
    holding, release, stopping = Array.new(3) { Queue.new }

    writer = worker do
      ModuleSwitch.with_open_locks(@company, [ phase1_key ]) do |locked|
        holding << pg_pid
        pop(release)
        locked.fetch(:company).id
      end
    end

    holder_pid = pop(holding)
    stopper = Thread.new do
      pool.with_connection do |conn|
        stopping << conn.select_value("SELECT pg_backend_pid()").to_i
        TenantScope.as_system(reason: "Concurrent DemoStop against with_open_locks") do
          EmployeeAppSwitch::DemoStop.call(
            organization: Organization.find(@organization.id),
            actor: User.find(@actor.id),
            reason: "Emergency demo stop during payroll commit lock"
          )
        end
      end
    end
    @workers << stopper

    wait_until_blocked(pop(stopping), holder_pid)
    release << true

    expect(outcome(writer)).to eq(@company.id)
    expect { outcome(stopper) }.not_to raise_error
  ensure
    release << true
  end

  it "serializes concurrent ClientDocument#retain_as_evidence! and #archive_or_destroy! cleanly in both race orderings" do
    doc1, doc2 = TenantScope.with_company(@company.id) do
      first = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean")
      second = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean")
      thread = create(:client_portal_thread, company: @company)
      create(:client_portal_message, company: @company, client_portal_thread: thread, client_document: second)
      [ first, second ]
    end

    # Race ordering 1: retain_as_evidence! acquires row lock first -> archive_or_destroy! raises RetainedEvidenceError.
    holding1, release1, archiving1 = Array.new(3) { Queue.new }
    retainer1 = worker do
      ClientDocument.transaction do
        locked_doc = ClientDocument.lock.find(doc1.id)
        holding1 << pg_pid
        pop(release1)
        locked_doc.retain_as_evidence!
      end
    end
    holder1 = pop(holding1)
    archiver1 = worker do
      archiving1 << pg_pid
      ClientDocument.find(doc1.id).archive_or_destroy!(actor: User.find(@actor.id))
    rescue ClientDocument::RetainedEvidenceError => e
      e
    end
    wait_until_blocked(pop(archiving1), holder1)
    release1 << true

    expect(outcome(retainer1).evidence_retained?).to be(true)
    expect(outcome(archiver1)).to be_a(ClientDocument::RetainedEvidenceError)
    TenantScope.with_company(@company.id) do
      expect(doc1.reload).to have_attributes(evidence_retained: true, archived_at: nil)
    end

    # Race ordering 2: archive_or_destroy! acquires row lock first and archives -> retain_as_evidence! raises Blocked.
    holding2, release2, retaining2 = Array.new(3) { Queue.new }
    archiver2 = worker do
      ClientDocument.transaction do
        locked_doc = ClientDocument.lock.find(doc2.id)
        holding2 << pg_pid
        pop(release2)
        locked_doc.archive_or_destroy!(actor: User.find(@actor.id))
      end
    end
    holder2 = pop(holding2)
    retainer2 = worker do
      retaining2 << pg_pid
      ClientDocument.find(doc2.id).retain_as_evidence!
    rescue ClientDocumentScanner::Blocked => e
      e
    end
    wait_until_blocked(pop(retaining2), holder2)
    release2 << true

    expect(outcome(archiver2)).to eq(:archived)
    expect(outcome(retainer2)).to be_a(ClientDocumentScanner::Blocked)
    TenantScope.with_company(@company.id) do
      expect(doc2.reload.evidence_retained?).to be(false)
      expect(doc2.archived_at).to be_present
    end
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end
end
