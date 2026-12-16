# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 canonical lock chain and retained evidence concurrency", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:phase1_key) { ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY }

  before do
    @verification_tables = ensure_verified_test_tax_years(2026)
    @extra_org_ids = []
    @extra_company_ids = []
    @extra_user_ids = []
    TenantScope.as_system(reason: "Create Phase 1 concurrency fixtures") do
      @token = SecureRandom.hex(4)
      @organization = create(:organization, slug: "p1-lock-org-#{@token}", client_limit: 5)
      @company = create(:company,
        organization: @organization,
        name: "Phase 1 Demo Co #{@token}",
        payroll_environment: "live",
        demo: true,
        auto_create_fit_check: false,
        subdomain_slug: "p1-demo-#{@token}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p1-lock-#{@token}" })
      @live_company = create(:company,
        organization: @organization,
        name: "Phase 1 Live Co #{@token}",
        payroll_environment: "live",
        demo: false,
        auto_create_fit_check: false)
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

    if @company
      company_ids = ([ @company.id, @live_company&.id ] + Array(@extra_company_ids)).compact.uniq
      org_ids = ([ @organization.id ] + Array(@extra_org_ids)).compact.uniq
      user_ids = ([ @actor.id ] + Array(@extra_user_ids)).compact.uniq

      TenantScope.as_system(reason: "Remove Phase 1 concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            pay_period_ids = PayPeriod.where(company_id: company_ids).pluck(:id)
            payroll_item_ids = PayrollItem.where(company_id: company_ids).pluck(:id)
            employee_ids = Employee.where(company_id: company_ids).pluck(:id)

            disposition_ids = TimeTrackingCorrectionDisposition.where(company_id: company_ids).pluck(:id)
            connection.execute("ALTER TABLE time_tracking_correction_receipts DISABLE TRIGGER immutable_time_tracking_correction_receipts")
            TimeTrackingCorrectionReceipt.where(time_tracking_correction_disposition_id: disposition_ids).delete_all
            connection.execute("ALTER TABLE time_tracking_correction_receipts ENABLE TRIGGER immutable_time_tracking_correction_receipts")

            connection.execute("ALTER TABLE time_tracking_correction_dispositions DISABLE TRIGGER immutable_time_tracking_correction_dispositions")
            TimeTrackingCorrectionDisposition.where(id: disposition_ids).delete_all
            connection.execute("ALTER TABLE time_tracking_correction_dispositions ENABLE TRIGGER immutable_time_tracking_correction_dispositions")

            connection.execute("ALTER TABLE time_tracking_entry_allocations DISABLE TRIGGER source_earning_capture_immutable")
            TimeTrackingEntryAllocation.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE time_tracking_entry_allocations ENABLE TRIGGER source_earning_capture_immutable")

            TimeTrackingImport.where(pay_period_id: pay_period_ids).delete_all
            TimeTrackingEmployeeMapping.where(company_id: company_ids).delete_all
            TimeTrackingSource.where(company_id: company_ids).delete_all

            connection.execute("ALTER TABLE payroll_filing_events DISABLE TRIGGER payroll_filing_events_append_only")
            PayrollFilingEvent.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE payroll_filing_events ENABLE TRIGGER payroll_filing_events_append_only")
            PayrollFilingRecord.where(company_id: company_ids).delete_all
            packet_ids = QuarterlyCompliancePacket.where(company_id: company_ids).pluck(:id)
            QuarterlyComplianceTask.where(quarterly_compliance_packet_id: packet_ids).delete_all
            QuarterlyCompliancePacket.where(id: packet_ids).delete_all

            PortalNotificationDelivery.where(company_id: company_ids).delete_all
            PortalNotificationEvent.where(company_id: company_ids).delete_all
            PortalMessageAttachment.where(company_id: company_ids).delete_all
            PayrollSubmissionPeriod.where(company_id: company_ids).update_all(client_portal_thread_id: nil)
            PayrollSubmissionPeriod.where(company_id: company_ids).delete_all
            PortalThreadReadReceipt.where(client_portal_thread_id: ClientPortalThread.where(company_id: company_ids).select(:id)).delete_all
            ClientPortalMessage.where(company_id: company_ids).delete_all
            ClientPortalThread.where(company_id: company_ids).delete_all
            EmployeeDocumentRequirement.where(company_id: company_ids).delete_all
            PortalDocumentReadReceipt.where(client_document_id: ClientDocument.where(company_id: company_ids).select(:id)).delete_all
            connection.execute("ALTER TABLE client_documents DISABLE TRIGGER retained_client_documents_delete")
            connection.execute("ALTER TABLE client_documents DISABLE TRIGGER hard_retained_client_documents_update")
            ClientDocument.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE client_documents ENABLE TRIGGER hard_retained_client_documents_update")
            connection.execute("ALTER TABLE client_documents ENABLE TRIGGER retained_client_documents_delete")

            connection.execute("ALTER TABLE check_events DISABLE TRIGGER check_events_append_only")
            CheckEvent.where(payroll_item_id: payroll_item_ids).delete_all
            connection.execute("ALTER TABLE check_events ENABLE TRIGGER check_events_append_only")

            PayrollLiabilityEntry.where(company_id: company_ids).delete_all
            PayrollLiabilityPosting.where(company_id: company_ids).delete_all
            PayrollItemEarning.where(payroll_item_id: payroll_item_ids).delete_all if defined?(PayrollItemEarning)
            PayrollItemDeduction.where(payroll_item_id: payroll_item_ids).delete_all
            PayrollItemFicaBasisProof.where(company_id: company_ids).delete_all if defined?(PayrollItemFicaBasisProof)
            PayrollItem.where(id: payroll_item_ids).update_all(correction_for_payroll_item_id: nil)
            PayrollItem.where(id: payroll_item_ids).delete_all
            EmployeeYtdTotal.where(employee_id: employee_ids).delete_all
            CompanyYtdTotal.where(company_id: company_ids).delete_all
            PayPeriodCorrectionEvent.where(company_id: company_ids).delete_all
            begin
              connection.execute("ALTER TABLE payroll_run_receipts DISABLE TRIGGER payroll_run_receipts_append_only")
              PayrollRunReceipt.where(company_id: company_ids).delete_all
            ensure
              connection.execute("ALTER TABLE payroll_run_receipts ENABLE TRIGGER payroll_run_receipts_append_only")
            end
            PayPeriod.where(id: pay_period_ids).update_all(source_pay_period_id: nil, superseded_by_id: nil)
            PayPeriod.where(id: pay_period_ids).delete_all
            EmployeeWageRateVersion.where(employee_id: employee_ids).delete_all if defined?(EmployeeWageRateVersion)
            EmployeeWageRate.where(employee_id: employee_ids).delete_all
            EmployeeCompensationChange.where(employee_id: employee_ids).delete_all
            Employee.where(id: employee_ids).delete_all
            Department.where(company_id: company_ids).delete_all
            CompanyWorkweek.where(company_id: company_ids).delete_all

            EmployeeAppClerkRevocation.where(organization_id: org_ids).delete_all
            connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
            CompanyModuleSwitch.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: org_ids).delete_all }
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_ids).delete_all }
            CompanyAssignment.where(user_id: user_ids).delete_all
            CompanyAssignment.where(company_id: company_ids).delete_all
            User.where(id: user_ids).delete_all
            Organization.where(id: org_ids).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: org_ids).delete_all
            OrganizationEntitlement.where(organization_id: org_ids).delete_all
            Company.where(id: company_ids).where.not(migration_source_company_id: nil).delete_all
            Company.where(id: company_ids).delete_all
            Organization.where(id: org_ids).delete_all
          end
        end
      end
    end
  ensure
    Array(@verification_tables).each(&:destroy!)
  end

  def worker(company_id: @company.id, &block)
    thread = Thread.new do
      pool.with_connection do
        TenantScope.with_company(company_id, &block)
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

  it "fails closed immediately with OrganizationChanged on organization mismatch at top-level and nested without retrying" do
    other_org = TenantScope.as_system(reason: "Create second org for transfer test") do
      create(:organization, slug: "p1-transfer-org-#{@token}", client_limit: 5)
    end
    @extra_org_ids << other_org.id

    [ false, true ].each do |requires_new|
      stale_company = TenantScope.with_company(@company.id) { Company.find(@company.id) }
      stale_company.organization_id = other_org.id
      lock_attempts = 0
      block_ran = false

      allow(Company).to receive(:lock).and_wrap_original do |original, *args|
        relation = original.call(*args)
        allow(relation).to receive(:find).with(@company.id).and_wrap_original do |find_original, id|
          lock_attempts += 1
          find_original.call(id)
        end
        relation
      end

      expect do
        TenantScope.with_company(@company.id) do
          ModuleSwitch.with_open_locks(stale_company, [ phase1_key ], requires_new: requires_new) do
            block_ran = true
          end
        end
      end.to raise_error(ModuleSwitch::OrganizationChanged, /organization changed/)

      expect(lock_attempts).to eq(1)
      expect(block_ran).to be(false)
    end

    # Nested inside an outer transaction with requires_new: true also fails closed immediately.
    stale_nested = TenantScope.with_company(@company.id) { Company.find(@company.id) }
    stale_nested.organization_id = other_org.id
    nested_block_ran = false
    expect do
      TenantScope.with_company(@company.id) do
        CompanyModuleSwitch.transaction do
          ModuleSwitch.with_open_locks(stale_nested, [ phase1_key ], requires_new: true) do
            nested_block_ran = true
          end
        end
      end
    end.to raise_error(ModuleSwitch::OrganizationChanged, /organization changed/)
    expect(nested_block_ran).to be(false)
  end

  it "serializes concurrent ClientDocument#retain_as_evidence! and #archive_or_destroy! cleanly in both race orderings" do
    doc1, doc2 = TenantScope.with_company(@company.id) do
      first = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean", file_key: "client_documents/test/p1_#{@token}_retain_1.csv")
      second = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean", file_key: "client_documents/test/p1_#{@token}_retain_2.csv")
      thread = create(:client_portal_thread, company: @company, created_by: @actor)
      create(:client_portal_message, company: @company, client_portal_thread: thread, client_document: second, author: @actor)
      [ first, second ]
    end

    # Race ordering 1: retain_as_evidence! holds canonical locks first -> archive_or_destroy! raises RetainedEvidenceError.
    holding1, release1, archiving1 = Array.new(3) { Queue.new }
    retainer1 = worker do
      ModuleSwitch.with_open_locks(@company, []) do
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

    # Race ordering 2: archive_or_destroy! holds canonical locks first and archives -> retain_as_evidence! raises Blocked.
    holding2, release2, retaining2 = Array.new(3) { Queue.new }
    archiver2 = worker do
      ModuleSwitch.with_open_locks(@company, []) do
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

  it "races PayrollFilingEvidenceRecorder against ClientDocument#archive_or_destroy! in both orderings without attaching archived documents" do
    doc_recorder_first, doc_archive_first = TenantScope.with_company(@live_company.id) do
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: @live_company, year: 2026, quarter: 2, user: @actor)
      packet.quarterly_compliance_tasks.update_all(status: "ready_to_file")

      department = Department.create!(company: @live_company, name: "Compliance")
      employee = create(:employee, company: @live_company, department: department)
      first = create(:client_document, company: @live_company, uploaded_by: @actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean", file_key: "client_documents/test/p1_#{@token}_filing_1.csv")
      second = create(:client_document, company: @live_company, employee: employee, uploaded_by: @actor, category: "filing_evidence", visible_to_client: false, scan_status: "clean", file_key: "client_documents/test/p1_#{@token}_filing_2.csv")
      create(:employee_document_requirement, company: @live_company, employee: employee, client_document: second, created_by: @actor, status: "received", received_at: Time.current)
      [ first, second ]
    end

    source = PayrollFilingSourceSnapshot::Result.new(
      snapshot: { schema_version: "v1", company_id: @live_company.id },
      fingerprint: "a" * 64
    )
    allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: source))

    # Ordering 1: PayrollFilingEvidenceRecorder wins -> PayrollFilingEvent exists, evidence_retained=true, archived_at=nil, archive raises RetainedEvidenceError.
    holding1, release1, archiving1 = Array.new(3) { Queue.new }
    allow(PayrollFilingEvent).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
      event = original.call(*args, **kwargs)
      if event.evidence_document_id == doc_recorder_first.id
        holding1 << pg_pid
        pop(release1)
      end
      event
    end

    recorder1 = worker(company_id: @live_company.id) do
      PayrollFilingEvidenceRecorder.new(
        company: Company.find(@live_company.id),
        actor: User.find(@actor.id),
        evidence_document: ClientDocument.find(doc_recorder_first.id),
        attributes: {
          filing_type: "w1",
          tax_year: 2026,
          quarter: 2,
          event_type: "submitted",
          occurred_at: Time.current.iso8601,
          reference_number: "W1-RACE-1",
          preparer_name: "Race Preparer",
          signer_name: "Race Signer",
          idempotency_key: SecureRandom.uuid
        }
      ).call
    end

    holder1 = pop(holding1)
    archiver1 = worker(company_id: @live_company.id) do
      archiving1 << pg_pid
      ClientDocument.find(doc_recorder_first.id).archive_or_destroy!(actor: User.find(@actor.id))
    rescue ClientDocument::RetainedEvidenceError => e
      e
    end
    wait_until_blocked(pop(archiving1), holder1)
    release1 << true

    recorded_event = outcome(recorder1)
    expect(recorded_event).to be_a(PayrollFilingEvent)
    expect(outcome(archiver1)).to be_a(ClientDocument::RetainedEvidenceError)
    TenantScope.with_company(@live_company.id) do
      expect(doc_recorder_first.reload).to have_attributes(evidence_retained: true, archived_at: nil)
      expect(PayrollFilingEvent.where(company_id: @live_company.id, evidence_document_id: doc_recorder_first.id)).to exist
    end

    # Ordering 2: real ClientDocument#archive_or_destroy! wins -> document archived, evidence_retained=false, recorder fails without creating an event.
    holding2, release2, recording2 = Array.new(3) { Queue.new }
    paused_archive = false
    allow_any_instance_of(ClientDocument).to receive(:hard_retained_evidence?).and_wrap_original do |original|
      result = original.call
      if !paused_archive && original.receiver.id == doc_archive_first.id
        paused_archive = true
        holding2 << pg_pid
        pop(release2)
      end
      result
    end

    archiver2 = worker(company_id: @live_company.id) do
      ClientDocument.find(doc_archive_first.id).archive_or_destroy!(actor: User.find(@actor.id))
    end

    holder2 = pop(holding2)
    recorder2 = worker(company_id: @live_company.id) do
      recording2 << pg_pid
      PayrollFilingEvidenceRecorder.new(
        company: Company.find(@live_company.id),
        actor: User.find(@actor.id),
        evidence_document: ClientDocument.find(doc_archive_first.id),
        attributes: {
          filing_type: "swica",
          tax_year: 2026,
          quarter: 2,
          event_type: "submitted",
          occurred_at: Time.current.iso8601,
          reference_number: "SWICA-RACE-2",
          preparer_name: "Race Preparer",
          signer_name: "Race Signer",
          idempotency_key: SecureRandom.uuid
        }
      ).call
    rescue PayrollFilingEvidenceRecorder::Error => e
      e
    end
    wait_until_blocked(pop(recording2), holder2)
    release2 << true

    expect(outcome(archiver2)).to eq(:archived)
    expect(outcome(recorder2)).to be_a(PayrollFilingEvidenceRecorder::Error)
    TenantScope.with_company(@live_company.id) do
      expect(doc_archive_first.reload.archived_at).to be_present
      expect(doc_archive_first.evidence_retained?).to be(false)
      expect(PayrollFilingEvent.where(company_id: @live_company.id, evidence_document_id: doc_archive_first.id)).to be_empty
    end
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end

  it "serializes real DemoCompany::Seed#run_and_commit! commit against concurrent ModuleSwitch.turn_off! and DemoStop without deadlocking" do
    period = nil
    TenantScope.with_company(@company.id) do
      department = Department.create!(company: @company, name: "Kitchen")
      employee = create(:employee, company: @company, department: department)
      period = create(:pay_period,
        company: @company,
        status: "approved",
        approved_at: Time.current,
        approved_by_id: @actor.id,
        start_date: Date.new(2026, 6, 1),
        end_date: Date.new(2026, 6, 14),
        pay_date: Date.new(2026, 6, 19))
      create(:payroll_item,
        company: @company,
        pay_period: period,
        employee: employee,
        gross_pay: 1_200,
        net_pay: 1_008.20,
        withholding_tax: 100,
        social_security_tax: 74.40,
        medicare_tax: 17.40,
        employer_social_security_tax: 74.40,
        employer_medicare_tax: 17.40)
    end

    holding, release, closing, stopping = Array.new(4) { Queue.new }
    paused_once = false
    allow_any_instance_of(PayPeriod).to receive(:lock!).and_wrap_original do |original, *args|
      result = original.call(*args)
      if !paused_once && result.id == period.id
        paused_once = true
        holding << pg_pid
        pop(release)
      end
      result
    end

    seeder = worker(company_id: @company.id) do
      seed_service = DemoCompany::Seed.new(organization: Organization.find(@organization.id), actor: User.find(@actor.id))
      seed_service.send(:run_and_commit!, PayPeriod.find(period.id), [], {})
    end

    holder_pid = pop(holding)
    closer = worker(company_id: @company.id) do
      closing << pg_pid
      ModuleSwitch.turn_off!(Company.find(@company.id), phase1_key, actor: User.find(@actor.id), expected_id: @phase1_switch.id, reason: "Concurrent turn off during seed commit")
    end
    stopper = Thread.new do
      pool.with_connection do |conn|
        stopping << conn.select_value("SELECT pg_backend_pid()").to_i
        TenantScope.as_system(reason: "Concurrent DemoStop during seed commit") do
          EmployeeAppSwitch::DemoStop.call(
            organization: Organization.find(@organization.id),
            actor: User.find(@actor.id),
            reason: "Emergency demo stop during seed commit"
          )
        end
      end
    end
    @workers << stopper

    wait_until_blocked(pop(closing), holder_pid)
    wait_until_blocked(pop(stopping), holder_pid)
    release << true

    expect(outcome(seeder)).to be(true)
    expect(outcome(closer)).not_to be_open
    expect { outcome(stopper) }.not_to raise_error

    TenantScope.with_company(@company.id) do
      expect(period.reload).to be_committed
      expect(ModuleSwitch.on?(@company, phase1_key)).to be(false)
    end
  ensure
    release << true if defined?(release) && release
  end

  it "serializes real TimeTracking::ExactLineCorrectionService#confirm! against concurrent ModuleSwitch.turn_off! without deadlocking" do
    live_switch = nil
    next_import = nil
    original_import = nil
    source = nil
    preview = nil

    TenantScope.with_company(@live_company.id) do
      live_switch = ModuleSwitch.turn_on!(@live_company, phase1_key, actor: @actor, expected_id: nil)
      department = Department.create!(company: @live_company, name: "Operations")
      employee = create(:employee, company: @live_company, department: department, pay_rate: 25, pay_frequency: "biweekly", filing_status: "single", allowances: 0)
      create(:employee_wage_rate, employee: employee, rate: 25, label: "Flight Hours", is_primary: true)
      workweek = CompanyWorkweek.create!(
        company: @live_company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: "2026-01-01", confirmation_status: "confirmed", confirmed_by: @actor,
        notes: "Verified test workweek", confirmed_at: Time.current
      )
      instance_id = SecureRandom.uuid
      user_uuid = SecureRandom.uuid
      source = create(:time_tracking_source,
        company: @live_company, source_type: "custom",
        remote_source_identifier: "fixture_time", expected_source_instance_id: instance_id,
        source_protocol: "shimizu_time_payroll", source_protocol_version: "1.0",
        source_capabilities: %w[finalized_batch_v2 exact_line_receipts_v2], identity_verified_at: Time.current)
      original_period = create(:pay_period, company: @live_company, start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-10-30")
      next_period = create(:pay_period, company: @live_company, start_date: "2026-10-16", end_date: "2026-10-31", pay_date: "2026-11-15")
      original_item = create(:payroll_item,
        company: @live_company, employee: employee, pay_period: original_period,
        pay_rate: 25, hours_worked: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0)
      PayrollCalculator.for(employee, original_item).calculate
      original_item.save!
      original_period.update!(status: "committed", committed_at: Time.current)
      employee.ytd_totals_for(2026).add_payroll_item!(original_item)
      CompanyYtdTotal.find_or_create_by!(company: @live_company, year: 2026).add_payroll_item!(original_item)
      @live_company.assign_check_numbers!([ original_item ])
      original_item.reload
      original_item.update!(check_printed_at: Time.current)
      original_item.mark_delivered!(expected_fingerprint: original_item.issue_fingerprint, expected_check_number: original_item.check_number, expected_net_pay: original_item.net_pay,
        user: @actor, delivered_on: original_item.pay_period.pay_date, delivery_method: "hand_delivery",
        attestation: true, evidence_reference: "Synthetic verified original delivery"
      )

      build_import = lambda do |period, hours, kind, batch_id, status:|
        raw = build_aire_batch_payload(batch_id: batch_id, start_date: period.start_date.iso8601, end_date: period.end_date.iso8601)
        raw["source"] = "fixture_time"
        raw["integration"] = {
          "protocol" => "shimizu_time_payroll", "protocol_version" => "1.0",
          "source_instance_id" => instance_id, "source_type" => "fixture_time",
          "capabilities" => %w[finalized_batch_v2 exact_line_receipts_v2]
        }
        raw["exclusions"] = []
        row = raw["employees"].first
        row["source_user_uuid"] = user_uuid
        line = row["adjustments"].first
        line["source_user_uuid"] = user_uuid
        line["source_kind"] = kind
        line["source_time_entry_version"] = kind == "current" ? 0 : 1
        %w[total_hours regular_hours].each { |k| row[k] = hours; line[k] = hours; raw["summary"][k] = hours }
        raw["summary"]["exclusion_count"] = 0
        raw["summary"]["current_count"] = kind == "current" ? 1 : 0
        raw["summary"]["correction_count"] = kind == "correction" ? 1 : 0
        raw["issues"]["pending_approval_count"] = 0
        raw["issues"]["negative_adjustment_count"] = hours.negative? ? 1 : 0
        raw["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(raw.except("export"))
        processed = TimeTracking::BatchImportPreviewService.new(pay_period: period, source: source).send(:process, raw, workweek: workweek)
        create(:time_tracking_import,
          pay_period: period, time_tracking_source: source, status: status,
          external_batch_id: batch_id, external_batch_checksum: raw["export"]["checksum"],
          source_payload_hash: raw["export"]["checksum"], contract_version: "2.0",
          source_cutoff_at: Time.iso8601(raw["cutoff_at"]),
          raw_payload: raw, processed_payload: processed)
      end

      original_import = build_import.call(original_period, 4, "current", "ORIGINAL", status: "applied")
      next_import = build_import.call(next_period, -1, "correction", "NEXT", status: "previewed")
      TimeTrackingEmployeeMapping.create!(company: @live_company, time_tracking_source: source, employee: employee, source_user_id: "42", source_user_uuid: user_uuid)
      TimeTracking::EntryAllocationRecorder.new(
        time_tracking_import: original_import, payroll_item: original_item,
        source_employee: original_import.raw_payload["employees"].first
      ).call

      allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch) do |_client, batch_id:|
        batch_id == "NEXT" ? next_import.raw_payload : original_import.raw_payload
      end

      preview = TimeTracking::ExactLineCorrectionService.new(
        import: next_import, actor: @actor, source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500"
      ).preview
    end

    holding, release, closing, stopping = Array.new(4) { Queue.new }
    paused_once = false
    allow_any_instance_of(PayPeriod).to receive(:lock!).and_wrap_original do |original, *args|
      if !paused_once && original.receiver.id == next_import.pay_period_id
        paused_once = true
        holding << pg_pid
        pop(release)
      end
      original.call(*args)
    end

    confirmer = worker(company_id: @live_company.id) do
      TimeTracking::ExactLineCorrectionService.new(
        import: TimeTrackingImport.find(next_import.id),
        actor: User.find(@actor.id),
        source_user_id: "42",
        source_time_entry_id: "101",
        line_key: "7:2500"
      ).confirm!(
        preview_token: preview[:preview_token],
        reason: "Source hours corrected during switch contention",
        acknowledge_accounting_only: true
      )
    end

    holder_pid = pop(holding)

    # Verify ExactLineCorrectionService#confirm! already holds Organization (FOR SHARE),
    # Company (FOR UPDATE), and open CompanyModuleSwitch (FOR SHARE) locks BEFORE locking pay_periods.
    pool.with_connection do |conn|
      held_relation_locks = conn.select_rows(<<~SQL).group_by(&:first).transform_values { |rows| rows.map(&:last) }
        SELECT c.relname, l.mode
        FROM pg_locks l
        JOIN pg_class c ON c.oid = l.relation
        WHERE l.pid = #{Integer(holder_pid)}
          AND l.locktype = 'relation'
          AND l.granted = TRUE
      SQL

      expect(held_relation_locks.fetch("organizations", [])).to include("RowShareLock")
      expect(held_relation_locks.fetch("companies", [])).to include("RowShareLock")
      expect(held_relation_locks.fetch("company_module_switches", [])).to include("RowShareLock")
      expect(held_relation_locks.fetch("pay_periods", [])).not_to include("RowShareLock")

      TenantScope.as_system(reason: "Probe exact row lock modes held by ExactLineCorrectionService#confirm!") do
        # Exact Organization row is locked FOR SHARE (blocks FOR UPDATE and FOR NO KEY UPDATE, allows FOR SHARE and FOR KEY SHARE).
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM organizations WHERE id = #{Integer(@organization.id)} FOR UPDATE NOWAIT")
          end
        end.to raise_error(ActiveRecord::LockWaitTimeout)
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM organizations WHERE id = #{Integer(@organization.id)} FOR NO KEY UPDATE NOWAIT")
          end
        end.to raise_error(ActiveRecord::LockWaitTimeout)
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM organizations WHERE id = #{Integer(@organization.id)} FOR SHARE NOWAIT")
          end
        end.not_to raise_error
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM organizations WHERE id = #{Integer(@organization.id)} FOR KEY SHARE NOWAIT")
          end
        end.not_to raise_error

        # Exact Company row is locked FOR UPDATE (blocks FOR KEY SHARE).
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM companies WHERE id = #{Integer(@live_company.id)} FOR KEY SHARE NOWAIT")
          end
        end.to raise_error(ActiveRecord::LockWaitTimeout)

        # Exact open CompanyModuleSwitch row is locked FOR SHARE (blocks FOR UPDATE and FOR NO KEY UPDATE, allows FOR SHARE).
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM company_module_switches WHERE id = #{Integer(live_switch.id)} FOR UPDATE NOWAIT")
          end
        end.to raise_error(ActiveRecord::LockWaitTimeout)
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM company_module_switches WHERE id = #{Integer(live_switch.id)} FOR NO KEY UPDATE NOWAIT")
          end
        end.to raise_error(ActiveRecord::LockWaitTimeout)
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM company_module_switches WHERE id = #{Integer(live_switch.id)} FOR SHARE NOWAIT")
          end
        end.not_to raise_error

        # PayPeriod is not yet locked.
        expect do
          conn.transaction(requires_new: true) do
            conn.execute("SELECT id FROM pay_periods WHERE id = #{Integer(next_import.pay_period_id)} FOR UPDATE NOWAIT")
          end
        end.not_to raise_error
      end
    end

    closer = worker(company_id: @live_company.id) do
      closing << pg_pid
      ModuleSwitch.turn_off!(Company.find(@live_company.id), phase1_key, actor: User.find(@actor.id), expected_id: live_switch.id, reason: "Concurrent turn off during exact line correction")
    end
    stopper = Thread.new do
      pool.with_connection do |conn|
        stopping << conn.select_value("SELECT pg_backend_pid()").to_i
        TenantScope.as_system(reason: "Concurrent DemoStop during exact line correction") do
          EmployeeAppSwitch::DemoStop.call(
            organization: Organization.find(@organization.id),
            actor: User.find(@actor.id),
            reason: "Emergency demo stop during exact line correction"
          )
        end
      end
    end
    @workers << stopper

    wait_until_blocked(pop(closing), holder_pid)
    wait_until_blocked(pop(stopping), holder_pid)
    release << true

    disposition = outcome(confirmer)
    expect(disposition).to be_persisted
    expect(disposition.corrective_payroll_item.gross_pay).to eq(-25)
    expect(outcome(closer)).not_to be_open
    expect { outcome(stopper) }.not_to raise_error

    TenantScope.with_company(@live_company.id) do
      expect(ModuleSwitch.on?(@live_company, phase1_key)).to be(false)
    end
  ensure
    release << true if defined?(release) && release
  end

  it "serializes Admin::ClientDocumentsController#destroy against review, unarchive, and opened without deadlocking" do
    review_doc, unarchive_doc, opened_doc, reverse_doc = TenantScope.with_company(@live_company.id) do
      thread = create(:client_portal_thread, company: @live_company, created_by: @actor)
      docs = %w[review unarchive opened reverse].map do |label|
        doc = create(:client_document,
          company: @live_company,
          uploaded_by: @actor,
          scan_status: "clean",
          file_key: "client_documents/test/p1_#{@token}_#{label}.txt")
        create(:client_portal_message, company: @live_company, client_portal_thread: thread, client_document: doc, author: @actor)
        doc.update!(archived_at: 1.minute.ago, archived_by: @actor) if label == "unarchive"
        doc
      end
      docs
    end

    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_user_id).and_return(@actor.id)

    headers = { "X-Company-Id" => @live_company.id.to_s }
    request_worker = lambda do |method, path, pid_queue = nil|
      thread = Thread.new do
        pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i if pid_queue
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.public_send(method, path, headers: headers)
          session.response.status
        end
      end
      @workers << thread
      thread
    end

    # Race each document mutator/tracker holding locks first against concurrent destroy.
    [
      [ review_doc, :post, "/api/v1/admin/client_documents/#{review_doc.id}/review", 200 ],
      [ unarchive_doc, :post, "/api/v1/admin/client_documents/#{unarchive_doc.id}/unarchive", 200 ],
      [ opened_doc, :post, "/api/v1/admin/client_documents/#{opened_doc.id}/opened", 204 ]
    ].each do |doc, method, action_path, expected_status|
      holding, release, destroying = Array.new(3) { Queue.new }
      paused = false
      allow(PortalActivity).to receive(:record!).and_wrap_original do |original, *args, **kwargs|
        if !paused && kwargs[:record]&.id == doc.id && kwargs[:action] != "admin_client_documents#archive"
          paused = true
          holding << pg_pid
          pop(release)
        end
        original.call(*args, **kwargs)
      end

      actor_thread = request_worker.call(method, action_path)
      holder_pid = pop(holding)
      destroyer_thread = request_worker.call(:delete, "/api/v1/admin/client_documents/#{doc.id}", destroying)
      wait_until_blocked(pop(destroying), holder_pid)
      release << true

      expect(outcome(actor_thread)).to eq(expected_status)
      expect(outcome(destroyer_thread)).to eq(200)
      TenantScope.with_company(@live_company.id) do
        expect(doc.reload.archived_at).to be_present
      end
    ensure
      release << true if defined?(release) && release
    end

    # Reverse ordering: destroy holds canonical locks first while review waits on Company FOR UPDATE,
    # then review sees the archived document and returns 422 cleanly without deadlocking.
    holding_rev, release_rev, reviewing_rev = Array.new(3) { Queue.new }
    paused_rev = false
    allow_any_instance_of(ClientDocument).to receive(:hard_retained_evidence?).and_wrap_original do |original|
      result = original.call
      if !paused_rev && original.receiver.id == reverse_doc.id
        paused_rev = true
        holding_rev << pg_pid
        pop(release_rev)
      end
      result
    end

    destroy_first = request_worker.call(:delete, "/api/v1/admin/client_documents/#{reverse_doc.id}")
    holder_rev_pid = pop(holding_rev)
    review_second = request_worker.call(:post, "/api/v1/admin/client_documents/#{reverse_doc.id}/review", reviewing_rev)
    wait_until_blocked(pop(reviewing_rev), holder_rev_pid)
    release_rev << true

    expect(outcome(destroy_first)).to eq(200)
    expect(outcome(review_second)).to eq(422)
  ensure
    release_rev << true if defined?(release_rev) && release_rev
  end

  it "serializes standalone CompanyAssignmentsController#create against bulk_update adding the same grant without deadlocking" do
    target_a, target_b = TenantScope.as_system(reason: "Create concurrency assignment targets") do
      [
        create(:user, company: @live_company, organization: @organization, role: "accountant",
          email: "assign-race-a-#{@token}@example.test", clerk_id: "assign_race_a_#{@token}"),
        create(:user, company: @live_company, organization: @organization, role: "accountant",
          email: "assign-race-b-#{@token}@example.test", clerk_id: "assign_race_b_#{@token}")
      ]
    end
    @extra_user_ids.concat([ target_a.id, target_b.id ])

    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user_id).and_return(@actor.id)

    headers = { "X-Company-Id" => @live_company.id.to_s }
    request_worker = lambda do |method, path, params:, pid_queue: nil|
      thread = Thread.new do
        pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i if pid_queue
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.public_send(method, path, params: params, headers: headers, as: :json)
          session.response.status
        end
      end
      @workers << thread
      thread
    end

    # Ordering 1: standalone create locks User first -> bulk_update waits on User lock and retains the created grant.
    holding1, release1, bulking1 = Array.new(3) { Queue.new }
    paused1 = false
    allow(User).to receive(:lock).and_wrap_original do |original, *args|
      relation = original.call(*args)
      allow(relation).to receive(:find).and_wrap_original do |find_original, id|
        locked = find_original.call(id)
        if !paused1 && id.to_i == target_a.id
          paused1 = true
          holding1 << pg_pid
          pop(release1)
        end
        locked
      end
      relation
    end

    creator1 = request_worker.call(:post, "/api/v1/admin/company_assignments",
      params: { company_assignment: { user_id: target_a.id, company_id: @company.id } })
    holder1 = pop(holding1)
    bulker1 = request_worker.call(:put, "/api/v1/admin/company_assignments/bulk_update",
      params: { user_id: target_a.id, company_ids: [ @company.id ] }, pid_queue: bulking1)
    wait_until_blocked(pop(bulking1), holder1)
    release1 << true

    expect(outcome(creator1)).to eq(201)
    expect(outcome(bulker1)).to eq(200)
    TenantScope.as_system(reason: "Verify Ordering 1 assignment result") do
      expect(CompanyAssignment.where(user_id: target_a.id).pluck(:company_id)).to eq([ @company.id ])
      expect(User.find(target_a.id).explicit_company_assignments?).to be(true)
    end

    # Ordering 2: bulk_update locks User first -> standalone create waits on User lock and returns 422 cleanly.
    holding2, release2, creating2 = Array.new(3) { Queue.new }
    paused2 = false
    allow(User).to receive(:lock).and_wrap_original do |original, *args|
      relation = original.call(*args)
      allow(relation).to receive(:find).and_wrap_original do |find_original, id|
        locked = find_original.call(id)
        if !paused2 && id.to_i == target_b.id
          paused2 = true
          holding2 << pg_pid
          pop(release2)
        end
        locked
      end
      relation
    end

    bulker2 = request_worker.call(:put, "/api/v1/admin/company_assignments/bulk_update",
      params: { user_id: target_b.id, company_ids: [ @company.id ] })
    holder2 = pop(holding2)
    creator2 = request_worker.call(:post, "/api/v1/admin/company_assignments",
      params: { company_assignment: { user_id: target_b.id, company_id: @company.id } }, pid_queue: creating2)
    wait_until_blocked(pop(creating2), holder2)
    release2 << true

    expect(outcome(bulker2)).to eq(200)
    expect(outcome(creator2)).to eq(422)
    TenantScope.as_system(reason: "Verify Ordering 2 assignment result") do
      expect(CompanyAssignment.where(user_id: target_b.id).pluck(:company_id)).to eq([ @company.id ])
      expect(User.find(target_b.id).explicit_company_assignments?).to be(true)
    end
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end

  it "serializes PayrollSubmissions::Actions#post_message! with attachment against ClientDocument#archive_or_destroy! in both orderings" do
    period, doc_post_first, doc_archive_first = TenantScope.with_company(@live_company.id) do
      submission_period = PayrollSubmissionPeriod.create!(
        company: @live_company,
        start_date: Date.new(2026, 7, 1),
        end_date: Date.new(2026, 7, 15),
        pay_date: Date.new(2026, 7, 20),
        source: "schedule"
      )
      first = create(:client_document,
        company: @live_company,
        uploaded_by: @actor,
        visible_to_client: true,
        scan_status: "clean",
        file_key: "client_documents/test/p1_#{@token}_sub_msg_1.txt")
      second = create(:client_document,
        company: @live_company,
        uploaded_by: @actor,
        visible_to_client: true,
        scan_status: "clean",
        file_key: "client_documents/test/p1_#{@token}_sub_msg_2.txt")
      [ submission_period, first, second ]
    end

    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)

    # Ordering 1: post_message! holds canonical lock chain first -> archive_or_destroy! waits on Company lock and archives the attached file.
    holding1, release1, archiving1 = Array.new(3) { Queue.new }
    paused1 = false
    allow_any_instance_of(PayrollSubmissionPeriod).to receive(:lock!).and_wrap_original do |original, *args|
      locked = original.call(*args)
      if !paused1 && locked.id == period.id
        paused1 = true
        holding1 << pg_pid
        pop(release1)
      end
      locked
    end

    poster1 = worker(company_id: @live_company.id) do
      company_record = Company.find(@live_company.id)
      catalog = PayrollSubmissions::Catalog.new(company: company_record)
      entry = catalog.resolve(period.id)
      PayrollSubmissions::Actions.new(
        company: company_record,
        actor: User.find(@actor.id),
        catalog: catalog
      ).post_message!(entry, body: "Attached payroll notes", idempotency_key: "sub-msg-1-#{@token}", document_ids: [ doc_post_first.id ])
    end

    holder1 = pop(holding1)
    archiver1 = worker(company_id: @live_company.id) do
      archiving1 << pg_pid
      ClientDocument.find(doc_post_first.id).archive_or_destroy!(actor: User.find(@actor.id))
    end
    wait_until_blocked(pop(archiving1), holder1)
    release1 << true

    message1, replayed1 = outcome(poster1)
    expect(message1).to be_persisted
    expect(replayed1).to be(false)
    expect(outcome(archiver1)).to eq(:archived)
    TenantScope.with_company(@live_company.id) do
      expect(doc_post_first.reload.archived_at).to be_present
      expect(PortalMessageAttachment.where(client_portal_message_id: message1.id, client_document_id: doc_post_first.id)).to exist
    end

    # Ordering 2: archive_or_destroy! holds canonical lock chain first and deletes the unreferenced file -> post_message! waits and fails cleanly.
    holding2, release2, posting2 = Array.new(3) { Queue.new }
    paused2 = false
    allow_any_instance_of(ClientDocument).to receive(:hard_retained_evidence?).and_wrap_original do |original|
      result = original.call
      if !paused2 && original.receiver.id == doc_archive_first.id
        paused2 = true
        holding2 << pg_pid
        pop(release2)
      end
      result
    end

    archiver2 = worker(company_id: @live_company.id) do
      ClientDocument.find(doc_archive_first.id).archive_or_destroy!(actor: User.find(@actor.id))
    end
    holder2 = pop(holding2)

    poster2 = worker(company_id: @live_company.id) do
      posting2 << pg_pid
      company_record = Company.find(@live_company.id)
      catalog = PayrollSubmissions::Catalog.new(company: company_record)
      entry = catalog.resolve(period.id)
      PayrollSubmissions::Actions.new(
        company: company_record,
        actor: User.find(@actor.id),
        catalog: catalog
      ).post_message!(entry, body: "Late attachment", idempotency_key: "sub-msg-2-#{@token}", document_ids: [ doc_archive_first.id ])
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
      e
    end
    wait_until_blocked(pop(posting2), holder2)
    release2 << true

    expect(outcome(archiver2)).to eq(:deleted)
    expect(outcome(poster2)).to be_a(ActiveRecord::RecordInvalid)
    TenantScope.with_company(@live_company.id) do
      expect(ClientDocument.where(id: doc_archive_first.id)).to be_empty
    end
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end

  it "serializes ClientPortalThreadActions#update and #mark_read against ClientPortalMessageActions#create without deadlocking" do
    thread, initial_message = TenantScope.with_company(@live_company.id) do
      t = create(:client_portal_thread, company: @live_company, created_by: @actor, status: "open", subject: "Concurrency thread")
      msg = create(:client_portal_message, company: @live_company, client_portal_thread: t, author: @actor, body: "Opening message")
      [ t, msg ]
    end
    display_token = PortalDisplayReceipt.issue(thread: thread, user: @actor, messages: [ initial_message ])

    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    [ Api::V1::Admin::PortalThreadsController, Api::V1::Admin::PortalMessagesController ].each do |controller|
      allow_any_instance_of(controller).to receive(:auth_disabled?).and_return(true)
      allow_any_instance_of(controller).to receive(:current_user) { User.find(@actor.id) }
      allow_any_instance_of(controller).to receive(:current_user_id).and_return(@actor.id)
    end

    headers = { "X-Company-Id" => @live_company.id.to_s }
    request_worker = lambda do |method, path, params: {}, pid_queue: nil|
      thread_worker = Thread.new do
        pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i if pid_queue
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.public_send(method, path, params: params, headers: headers, as: :json)
          session.response.status
        end
      end
      @workers << thread_worker
      thread_worker
    end

    # Race 1: #update holds Organization -> Company -> Thread lock while ClientPortalMessageActions#create waits.
    holding1, release1, replying1 = Array.new(3) { Queue.new }
    paused1 = false
    allow(PortalActivity).to receive(:record!).and_wrap_original do |original, *args, **kwargs|
      if !paused1 && kwargs[:action] == "client_portal_threads#resolved" && kwargs[:record]&.id == thread.id
        paused1 = true
        holding1 << pg_pid
        pop(release1)
      end
      original.call(*args, **kwargs)
    end

    updater = request_worker.call(:patch, "/api/v1/admin/portal_threads/#{thread.id}", params: { status: "resolved" })
    holder1 = pop(holding1)
    replier1 = request_worker.call(:post, "/api/v1/admin/portal_threads/#{thread.id}/messages",
      params: { body: "Reply right after resolve", idempotency_key: "reply-after-resolve-#{@token}" }, pid_queue: replying1)
    wait_until_blocked(pop(replying1), holder1)
    release1 << true

    expect(outcome(updater)).to eq(200)
    expect(outcome(replier1)).to eq(201)
    TenantScope.with_company(@live_company.id) do
      expect(thread.reload.status).to eq("open")
    end

    # Race 2: #mark_read holds Organization -> Company -> Thread lock while ClientPortalMessageActions#create waits.
    holding2, release2, replying2 = Array.new(3) { Queue.new }
    paused2 = false
    allow(PortalActivity).to receive(:record!).and_wrap_original do |original, *args, **kwargs|
      if !paused2 && kwargs[:action] == "client_portal_threads#opened" && kwargs[:record]&.id == thread.id
        paused2 = true
        holding2 << pg_pid
        pop(release2)
      end
      original.call(*args, **kwargs)
    end

    marker = request_worker.call(:post, "/api/v1/admin/portal_threads/#{thread.id}/mark_read",
      params: { foreground: true, displayed_message_ids: [ initial_message.id ], display_token: display_token })
    holder2 = pop(holding2)
    replier2 = request_worker.call(:post, "/api/v1/admin/portal_threads/#{thread.id}/messages",
      params: { body: "Reply during mark_read", idempotency_key: "reply-during-read-#{@token}" }, pid_queue: replying2)
    wait_until_blocked(pop(replying2), holder2)
    release2 << true

    expect(outcome(marker)).to eq(200)
    expect(outcome(replier2)).to eq(201)
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end

  it "serializes CompanyAssignmentsController#create against OrganizationCompanyTransfer#transfer! in both orderings without deadlocking" do
    transfer_co_a, transfer_co_b, staff_a, staff_b = TenantScope.as_system(reason: "Create transfer race fixtures") do
      @organization.update!(primary_company: @live_company)
      co_a = create(:company, organization: @organization, name: "Transfer Race A #{@token}", payroll_environment: "live", demo: false, auto_create_fit_check: false)
      co_b = create(:company, organization: @organization, name: "Transfer Race B #{@token}", payroll_environment: "live", demo: false, auto_create_fit_check: false)
      u_a = create(:user, company: @live_company, organization: @organization, role: "accountant",
        email: "transfer-race-a-#{@token}@example.test", clerk_id: "transfer_race_a_#{@token}")
      u_b = create(:user, company: @live_company, organization: @organization, role: "accountant",
        email: "transfer-race-b-#{@token}@example.test", clerk_id: "transfer_race_b_#{@token}")
      [ co_a, co_b, u_a, u_b ]
    end
    @extra_company_ids.concat([ transfer_co_a.id, transfer_co_b.id ])
    @extra_user_ids.concat([ staff_a.id, staff_b.id ])

    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user_id).and_return(@actor.id)

    headers = { "X-Company-Id" => @live_company.id.to_s }
    create_assignment_worker = lambda do |user_id:, company_id:, pid_queue: nil|
      thread_worker = Thread.new do
        pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i if pid_queue
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post("/api/v1/admin/company_assignments",
            params: { company_assignment: { user_id: user_id, company_id: company_id } },
            headers: headers, as: :json)
          [ session.response.status, session.response.parsed_body ]
        end
      end
      @workers << thread_worker
      thread_worker
    end

    # Ordering 1: CompanyAssignmentsController#create holds Organization -> Company -> User first;
    # OrganizationCompanyTransfer#transfer! blocks on Organization FOR UPDATE and completes cleanly after commit.
    holding1, release1, transferring1 = Array.new(3) { Queue.new }
    paused1 = false
    allow(User).to receive(:lock).and_wrap_original do |original, *args|
      relation = original.call(*args)
      allow(relation).to receive(:find).and_wrap_original do |find_original, id|
        locked = find_original.call(id)
        if !paused1 && id.to_i == staff_a.id
          paused1 = true
          holding1 << pg_pid
          pop(release1)
        end
        locked
      end
      relation
    end

    creator1 = create_assignment_worker.call(user_id: staff_a.id, company_id: transfer_co_a.id)
    holder1 = pop(holding1)

    transfer1 = Thread.new do
      pool.with_connection do |conn|
        transferring1 << conn.select_value("SELECT pg_backend_pid()").to_i
        TenantScope.as_system(reason: "Concurrent transfer after assignment create") do
          OrganizationCompanyTransfer.new(company: Company.find(transfer_co_a.id)).transfer!(
            name: "Transferred Org A #{@token}",
            slug: "transferred-org-a-#{@token}",
            expected_source_organization_id: @organization.id,
            actor: User.find(@actor.id)
          )
        end
      end
    end
    @workers << transfer1

    wait_until_blocked(pop(transferring1), holder1)
    release1 << true

    status1, _body1 = outcome(creator1)
    dest_org_a = outcome(transfer1)
    @extra_org_ids << dest_org_a.id
    expect(status1).to eq(201)
    expect(dest_org_a).to be_persisted
    TenantScope.as_system(reason: "Verify Ordering 1 transfer result") do
      expect(Company.find(transfer_co_a.id).organization_id).to eq(dest_org_a.id)
      expect(CompanyAssignment.where(user_id: staff_a.id, company_id: transfer_co_a.id)).to be_empty
    end

    # Ordering 2: OrganizationCompanyTransfer#transfer! holds Organization -> Company FOR UPDATE first;
    # CompanyAssignmentsController#create blocks on Organization FOR KEY SHARE and returns 409 organization_changed after transfer commits.
    holding2, release2, creating2 = Array.new(3) { Queue.new }
    paused2 = false
    allow_any_instance_of(Company).to receive(:lock!).and_wrap_original do |original, *args|
      locked = original.call(*args)
      if !paused2 && locked.id == transfer_co_b.id
        paused2 = true
        holding2 << pg_pid
        pop(release2)
      end
      locked
    end

    transfer2 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Concurrent transfer before assignment create") do
          OrganizationCompanyTransfer.new(company: Company.find(transfer_co_b.id)).transfer!(
            name: "Transferred Org B #{@token}",
            slug: "transferred-org-b-#{@token}",
            expected_source_organization_id: @organization.id,
            actor: User.find(@actor.id)
          )
        end
      end
    end
    @workers << transfer2

    holder2 = pop(holding2)
    creator2 = create_assignment_worker.call(user_id: staff_b.id, company_id: transfer_co_b.id, pid_queue: creating2)
    wait_until_blocked(pop(creating2), holder2)
    release2 << true

    dest_org_b = outcome(transfer2)
    @extra_org_ids << dest_org_b.id
    status2, body2 = outcome(creator2)
    expect(dest_org_b).to be_persisted
    expect(status2).to eq(409)
    expect(body2["code"]).to eq("organization_changed")
    TenantScope.as_system(reason: "Verify Ordering 2 transfer result") do
      expect(Company.find(transfer_co_b.id).organization_id).to eq(dest_org_b.id)
      expect(CompanyAssignment.where(user_id: staff_b.id, company_id: transfer_co_b.id)).to be_empty
    end
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end

  it "serializes CompanyAssignmentsController#bulk_update removing a grant against OrganizationCompanyTransfer#transfer! in both orderings without deadlocking" do
    transfer_co_a, transfer_co_b, staff_a, staff_b = TenantScope.as_system(reason: "Create bulk_update transfer race fixtures") do
      @organization.update!(primary_company: @live_company)
      co_a = create(:company, organization: @organization, name: "Bulk Transfer Race A #{@token}", payroll_environment: "live", demo: false, auto_create_fit_check: false)
      co_b = create(:company, organization: @organization, name: "Bulk Transfer Race B #{@token}", payroll_environment: "live", demo: false, auto_create_fit_check: false)
      u_a = create(:user, company: @live_company, organization: @organization, role: "accountant",
        email: "bulk-transfer-a-#{@token}@example.test", clerk_id: "bulk_transfer_a_#{@token}")
      u_b = create(:user, company: @live_company, organization: @organization, role: "accountant",
        email: "bulk-transfer-b-#{@token}@example.test", clerk_id: "bulk_transfer_b_#{@token}")
      CompanyAssignment.create!(user: u_a, company: @live_company, granted_by: @actor)
      CompanyAssignment.create!(user: u_a, company: co_a, granted_by: @actor)
      CompanyAssignment.create!(user: u_b, company: @live_company, granted_by: @actor)
      CompanyAssignment.create!(user: u_b, company: co_b, granted_by: @actor)
      [ co_a, co_b, u_a, u_b ]
    end
    @extra_company_ids.concat([ transfer_co_a.id, transfer_co_b.id ])
    @extra_user_ids.concat([ staff_a.id, staff_b.id ])

    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user_id).and_return(@actor.id)

    headers = { "X-Company-Id" => @live_company.id.to_s }
    bulk_update_worker = lambda do |user_id:, company_ids:, pid_queue: nil|
      thread_worker = Thread.new do
        pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i if pid_queue
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.put("/api/v1/admin/company_assignments/bulk_update",
            params: { user_id: user_id, company_ids: company_ids },
            headers: headers, as: :json)
          [ session.response.status, session.response.parsed_body ]
        end
      end
      @workers << thread_worker
      thread_worker
    end

    # Ordering 1: bulk_update holds Organization -> Company (FOR KEY SHARE) -> User (FOR UPDATE) first;
    # OrganizationCompanyTransfer#transfer! blocks on Organization FOR UPDATE and completes cleanly after commit.
    holding1, release1, transferring1 = Array.new(3) { Queue.new }
    paused1 = false
    allow(User).to receive(:lock).and_wrap_original do |original, *args|
      relation = original.call(*args)
      allow(relation).to receive(:find).and_wrap_original do |find_original, id|
        locked = find_original.call(id)
        if !paused1 && id.to_i == staff_a.id
          paused1 = true
          holding1 << pg_pid
          pop(release1)
        end
        locked
      end
      relation
    end

    bulker1 = bulk_update_worker.call(user_id: staff_a.id, company_ids: [ @live_company.id ])
    holder1 = pop(holding1)

    transfer1 = Thread.new do
      pool.with_connection do |conn|
        transferring1 << conn.select_value("SELECT pg_backend_pid()").to_i
        TenantScope.as_system(reason: "Concurrent transfer after bulk_update grant removal") do
          OrganizationCompanyTransfer.new(company: Company.find(transfer_co_a.id)).transfer!(
            name: "Bulk Transferred Org A #{@token}",
            slug: "bulk-transferred-org-a-#{@token}",
            expected_source_organization_id: @organization.id,
            actor: User.find(@actor.id)
          )
        end
      end
    end
    @workers << transfer1

    wait_until_blocked(pop(transferring1), holder1)
    release1 << true

    status1, _body1 = outcome(bulker1)
    dest_org_a = outcome(transfer1)
    @extra_org_ids << dest_org_a.id
    expect(status1).to eq(200)
    expect(dest_org_a).to be_persisted
    TenantScope.as_system(reason: "Verify Ordering 1 bulk_update transfer result") do
      expect(Company.find(transfer_co_a.id).organization_id).to eq(dest_org_a.id)
      expect(CompanyAssignment.where(user_id: staff_a.id).pluck(:company_id)).to eq([ @live_company.id ])
    end

    # Ordering 2: OrganizationCompanyTransfer#transfer! holds Organization -> Company FOR UPDATE first;
    # bulk_update (whose pre-lock company list includes transfer_co_b) blocks on Organization FOR KEY SHARE
    # and returns 409 organization_changed cleanly after transfer commits.
    holding2, release2, bulking2 = Array.new(3) { Queue.new }
    paused2 = false
    allow_any_instance_of(Company).to receive(:lock!).and_wrap_original do |original, *args|
      locked = original.call(*args)
      if !paused2 && locked.id == transfer_co_b.id
        paused2 = true
        holding2 << pg_pid
        pop(release2)
      end
      locked
    end

    transfer2 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Concurrent transfer before bulk_update grant removal") do
          OrganizationCompanyTransfer.new(company: Company.find(transfer_co_b.id)).transfer!(
            name: "Bulk Transferred Org B #{@token}",
            slug: "bulk-transferred-org-b-#{@token}",
            expected_source_organization_id: @organization.id,
            actor: User.find(@actor.id)
          )
        end
      end
    end
    @workers << transfer2

    holder2 = pop(holding2)
    bulker2 = bulk_update_worker.call(user_id: staff_b.id, company_ids: [ @live_company.id ], pid_queue: bulking2)
    wait_until_blocked(pop(bulking2), holder2)
    release2 << true

    dest_org_b = outcome(transfer2)
    @extra_org_ids << dest_org_b.id
    status2, body2 = outcome(bulker2)
    expect(dest_org_b).to be_persisted
    expect(status2).to eq(409)
    expect(body2["code"]).to eq("organization_changed")
    TenantScope.as_system(reason: "Verify Ordering 2 bulk_update transfer result") do
      expect(Company.find(transfer_co_b.id).organization_id).to eq(dest_org_b.id)
      expect(CompanyAssignment.where(user_id: staff_b.id).pluck(:company_id)).to eq([ @live_company.id ])
    end
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end

  it "serializes TestWorkspace::MovePracticeLogin against CompanyAssignmentsController#create in both orderings without deadlocking" do
    old_copy_a, new_copy_a, user_a, old_copy_b, new_copy_b, user_b = TenantScope.as_system(reason: "Create MovePracticeLogin concurrency fixtures") do
      build_practice_pair = lambda do |label|
        old_copy = create(:company,
          organization: @organization,
          name: "Old Practice #{label} #{@token}",
          payroll_environment: "migration_rehearsal",
          test_workspace_purpose: "sandbox",
          migration_source_company: @live_company,
          migration_rehearsal_status: "ready",
          test_workspace_expires_at: 90.days.from_now)
        new_copy = create(:company,
          organization: @organization,
          name: "New Practice #{label} #{@token}",
          payroll_environment: "migration_rehearsal",
          test_workspace_purpose: "sandbox",
          migration_source_company: @live_company,
          migration_rehearsal_status: "ready",
          test_workspace_expires_at: 90.days.from_now)
        practice_user = create(:user,
          company: old_copy,
          practice_company: old_copy,
          organization: @organization,
          role: "client",
          email: "practice-move-#{label}-#{@token}@example.test",
          clerk_id: "practice_move_#{label}_#{@token}")
        CompanyAssignment.create!(user: practice_user, company: old_copy, granted_by: @actor)
        TestWorkspace::Lifecycle.new(company: old_copy, actor: @actor).archive!
        [ old_copy, new_copy, practice_user.reload ]
      end

      build_practice_pair.call("a") + build_practice_pair.call("b")
    end
    @extra_company_ids.concat([ old_copy_a.id, new_copy_a.id, old_copy_b.id, new_copy_b.id ])
    @extra_user_ids.concat([ user_a.id, user_b.id ])

    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user_id).and_return(@actor.id)

    headers = { "X-Company-Id" => @live_company.id.to_s }
    create_assignment_worker = lambda do |user_id:, company_id:, pid_queue: nil|
      thread_worker = Thread.new do
        pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i if pid_queue
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post("/api/v1/admin/company_assignments",
            params: { company_assignment: { user_id: user_id, company_id: company_id } },
            headers: headers, as: :json)
          session.response.status
        end
      end
      @workers << thread_worker
      thread_worker
    end

    # Ordering 1: MovePracticeLogin holds Organization (FOR KEY SHARE) -> target_company (FOR UPDATE) -> User (FOR UPDATE) first;
    # CompanyAssignmentsController#create blocks on target_company (FOR KEY SHARE) and returns 422 (already assigned) cleanly after commit.
    holding1, release1, creating1 = Array.new(3) { Queue.new }
    paused1 = false
    allow_any_instance_of(User).to receive(:lock!).and_wrap_original do |original, *args|
      locked = original.call(*args)
      if !paused1 && locked.id == user_a.id
        paused1 = true
        holding1 << pg_pid
        pop(release1)
      end
      locked
    end

    mover1 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "MovePracticeLogin first against CompanyAssignmentsController#create") do
          TestWorkspace::MovePracticeLogin.new(
            user: User.find(user_a.id),
            target_company: Company.find(new_copy_a.id),
            actor: User.find(@actor.id),
            activate: true
          ).call
        end
      end
    end
    @workers << mover1

    holder1 = pop(holding1)
    creator1 = create_assignment_worker.call(user_id: user_a.id, company_id: new_copy_a.id, pid_queue: creating1)
    wait_until_blocked(pop(creating1), holder1)
    release1 << true

    expect(outcome(mover1).practice_company_id).to eq(new_copy_a.id)
    expect(outcome(creator1)).to eq(422)
    TenantScope.as_system(reason: "Verify Ordering 1 MovePracticeLogin result") do
      reloaded_a = User.find(user_a.id)
      expect(reloaded_a).to have_attributes(company_id: new_copy_a.id, practice_company_id: new_copy_a.id, active: true)
      expect(CompanyAssignment.where(user_id: user_a.id).pluck(:company_id)).to eq([ new_copy_a.id ])
    end

    # Ordering 2: CompanyAssignmentsController#create holds Organization -> Company (FOR KEY SHARE) -> User (FOR UPDATE) first;
    # MovePracticeLogin blocks on target_company (FOR UPDATE) — never inverting User -> Company — then completes the move cleanly.
    holding2, release2, moving2 = Array.new(3) { Queue.new }
    paused2 = false
    allow(User).to receive(:lock).and_wrap_original do |original, *args|
      relation = original.call(*args)
      allow(relation).to receive(:find).and_wrap_original do |find_original, id|
        locked = find_original.call(id)
        if !paused2 && id.to_i == user_b.id
          paused2 = true
          holding2 << pg_pid
          pop(release2)
        end
        locked
      end
      relation
    end

    creator2 = create_assignment_worker.call(user_id: user_b.id, company_id: new_copy_b.id)
    holder2 = pop(holding2)

    mover2 = Thread.new do
      pool.with_connection do |conn|
        moving2 << conn.select_value("SELECT pg_backend_pid()").to_i
        TenantScope.as_system(reason: "MovePracticeLogin second against CompanyAssignmentsController#create") do
          TestWorkspace::MovePracticeLogin.new(
            user: User.find(user_b.id),
            target_company: Company.find(new_copy_b.id),
            actor: User.find(@actor.id),
            activate: true
          ).call
        end
      end
    end
    @workers << mover2

    wait_until_blocked(pop(moving2), holder2)
    release2 << true

    expect(outcome(creator2)).to eq(422)
    expect(outcome(mover2).practice_company_id).to eq(new_copy_b.id)
    TenantScope.as_system(reason: "Verify Ordering 2 MovePracticeLogin result") do
      reloaded_b = User.find(user_b.id)
      expect(reloaded_b).to have_attributes(company_id: new_copy_b.id, practice_company_id: new_copy_b.id, active: true)
      expect(CompanyAssignment.where(user_id: user_b.id).pluck(:company_id)).to eq([ new_copy_b.id ])
    end
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end
end
