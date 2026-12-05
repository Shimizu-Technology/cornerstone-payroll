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

            PortalMessageAttachment.where(company_id: company_ids).delete_all
            ClientPortalMessage.where(company_id: company_ids).delete_all
            ClientPortalThread.where(company_id: company_ids).delete_all
            EmployeeDocumentRequirement.where(company_id: company_ids).delete_all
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
            AuditLog.where(organization_id: org_ids).delete_all
            AuditLog.where(company_id: company_ids).delete_all
            User.where(id: @actor.id).delete_all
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

  it "retries outermost ModuleSwitch.with_open_locks once on concurrent organization change and raises OrganizationChanged if it mismatches twice" do
    other_org = TenantScope.as_system(reason: "Create second org for transfer test") do
      create(:organization, slug: "p1-transfer-org-#{@token}", client_limit: 5)
    end
    @extra_org_ids << other_org.id

    stale_company = TenantScope.with_company(@company.id) { Company.find(@company.id) }
    stale_company.organization_id = other_org.id

    # Outermost transaction: rolls back wrong organization lock and retries once with reloaded organization_id.
    locked_result = TenantScope.with_company(@company.id) do
      ModuleSwitch.with_open_locks(stale_company, [ phase1_key ]) do |locked|
        [ locked.fetch(:company).organization_id, locked.fetch(:activations).fetch(phase1_key).id ]
      end
    end
    expect(locked_result).to eq([ @organization.id, @phase1_switch.id ])

    # Persistent mismatch across retry raises ModuleSwitch::OrganizationChanged.
    fake_second = Company.new(id: @company.id, organization_id: other_org.id)
    lock_attempts = 0
    allow(Company).to receive(:lock).and_wrap_original do |original|
      relation = original.call
      allow(relation).to receive(:find).with(@company.id) do
        lock_attempts += 1
        Company.new(id: @company.id, organization_id: other_org.id + lock_attempts)
      end
      relation
    end
    expect do
      TenantScope.with_company(@company.id) do
        ModuleSwitch.with_open_locks(fake_second, [ phase1_key ]) { :never }
      end
    end.to raise_error(ModuleSwitch::OrganizationChanged, /organization changed/)
    expect(lock_attempts).to eq(2)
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

    # Ordering 2: archive_or_destroy! wins -> document archived, evidence_retained=false, recorder fails without creating an event.
    holding2, release2, recording2 = Array.new(3) { Queue.new }
    archiver2 = worker(company_id: @live_company.id) do
      ModuleSwitch.with_open_locks(Company.find(@live_company.id), []) do
        locked_doc = ClientDocument.lock.find(doc_archive_first.id)
        holding2 << pg_pid
        pop(release2)
        locked_doc.archive_or_destroy!(actor: User.find(@actor.id))
      end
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
      original_item.mark_delivered!(
        user: @actor, delivered_on: database_guam_today, delivery_method: "hand_delivery",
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

    holding, release, closing = Array.new(3) { Queue.new }
    paused_once = false
    allow_any_instance_of(TimeTrackingSource).to receive(:lock!).and_wrap_original do |original, *args|
      result = original.call(*args)
      if !paused_once && result.id == source.id
        paused_once = true
        holding << pg_pid
        pop(release)
      end
      result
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
    closer = worker(company_id: @live_company.id) do
      closing << pg_pid
      ModuleSwitch.turn_off!(Company.find(@live_company.id), phase1_key, actor: User.find(@actor.id), expected_id: live_switch.id, reason: "Concurrent turn off during exact line correction")
    end

    wait_until_blocked(pop(closing), holder_pid)
    release << true

    disposition = outcome(confirmer)
    expect(disposition).to be_persisted
    expect(disposition.corrective_payroll_item.gross_pay).to eq(-25)
    expect(outcome(closer)).not_to be_open

    TenantScope.with_company(@live_company.id) do
      expect(ModuleSwitch.on?(@live_company, phase1_key)).to be(false)
    end
  ensure
    release << true if defined?(release) && release
  end
end
