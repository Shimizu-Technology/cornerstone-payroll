# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Agency notice document attach vs archive concurrency", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @token = SecureRandom.hex(4)
    TenantScope.as_system(reason: "Create agency notice concurrency fixtures") do
      @organization = create(:organization, slug: "an-conc-#{@token}", client_limit: 5)
      @company = create(:company, organization: @organization, name: "Agency Concurrency Co #{@token}")
      @actor = create(:user, organization: @organization, company: @company, role: :org_admin, email: "an-conc-#{@token}@example.test")
      @thread = create(:client_portal_thread, company: @company, created_by: @actor)
    end
    TenantScope.with_company(@company.id) do
      ModuleSwitch.turn_on!(@company, AgencyNotice::SWITCH_KEY, actor: @actor, expected_id: nil)
      @notice = AgencyNotices::NoticeService.new(actor: @actor).create!(
        company: @company,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Concurrency notice",
          notice_date: PayrollBusinessClock.today - 3,
          received_on: PayrollBusinessClock.today - 1
        }
      )
      # Doc1 & Doc2 are referenced by a portal message so archive_or_destroy! archives (instead of deletes) them.
      @doc1 = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean", file_key: "client_documents/test/an_conc_#{@token}_1.txt")
      @doc2 = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean", file_key: "client_documents/test/an_conc_#{@token}_2.txt")
      create(:client_portal_message, company: @company, client_portal_thread: @thread, author: @actor, client_document: @doc1)
      create(:client_portal_message, company: @company, client_portal_thread: @thread, author: @actor, client_document: @doc2)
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
      TenantScope.as_system(reason: "Clean agency notice concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            AgencyNoticeDocument.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE agency_notice_events DISABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeEvent.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE agency_notice_events ENABLE TRIGGER agency_notice_events_append_only")
            AgencyNotice.where(company_id: @company.id).delete_all
            PortalMessageAttachment.where(company_id: @company.id).delete_all
            ClientPortalMessage.where(company_id: @company.id).delete_all
            ClientPortalThread.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE client_documents DISABLE TRIGGER retained_client_documents_delete")
            connection.execute("ALTER TABLE client_documents DISABLE TRIGGER hard_retained_client_documents_update")
            ClientDocument.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE client_documents ENABLE TRIGGER hard_retained_client_documents_update")
            connection.execute("ALTER TABLE client_documents ENABLE TRIGGER retained_client_documents_delete")
            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: @organization.id).delete_all }
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: @company.id).delete_all }
            connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
            CompanyModuleSwitch.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
            User.where(id: @actor.id).delete_all
            Organization.where(id: @organization.id).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: @organization.id).delete_all
            Company.where(id: @company.id).delete_all
            Organization.where(id: @organization.id).delete_all
          end
        end
      end
    end
  end

  def worker
    thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(@company.id) { yield }
      end
    end
    @workers << thread
    thread
  end

  def pg_pid
    ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def wait_for_blocked_pid(pid)
    Timeout.timeout(10) do
      loop do
        row = pool.with_connection do |conn|
          conn.select_one(
            "SELECT wait_event_type, query FROM pg_stat_activity WHERE pid = #{pid.to_i}"
          )
        end
        return row["query"].to_s if row && row["wait_event_type"] == "Lock"

        sleep 0.02
      end
    end
  end

  def outcome(thread)
    Timeout.timeout(10) { thread.value }
  end

  it "serializes concurrent link_existing_document! and archive_or_destroy! cleanly in both race orderings" do
    # Race ordering 1: attach holds canonical locks first -> archive raises RetainedEvidenceError.
    holding1, release1, archiving1 = Array.new(3) { Queue.new }
    attacher1 = worker do
      ModuleSwitch.with_open_locks(@company, [ AgencyNotice::SWITCH_KEY ]) do
        holding1 << pg_pid
        pop(release1)
        AgencyNotices::NoticeService.new(actor: User.find(@actor.id))
          .link_existing_document!(notice: AgencyNotice.find(@notice.id), client_document_id: @doc1.id, role: "notice_copy")
      end
    end
    pop(holding1)

    archiver1 = worker do
      archiving1 << pg_pid
      ClientDocument.find(@doc1.id).archive_or_destroy!(actor: User.find(@actor.id))
    rescue ClientDocument::RetainedEvidenceError => e
      e
    end
    wait_for_blocked_pid(pop(archiving1))
    release1 << true

    expect(outcome(attacher1)).to be_a(AgencyNoticeDocument)
    expect(outcome(archiver1)).to be_a(ClientDocument::RetainedEvidenceError)
    TenantScope.with_company(@company.id) do
      expect(@doc1.reload).to have_attributes(evidence_retained: true, archived_at: nil)
      expect(AgencyNoticeDocument.exists?(company_id: @company.id, agency_notice_id: @notice.id, client_document_id: @doc1.id)).to be(true)
    end

    # Race ordering 2: archive holds canonical locks first and archives -> attach raises ClientDocumentScanner::Blocked.
    holding2, release2, attaching2 = Array.new(3) { Queue.new }
    archiver2 = worker do
      ModuleSwitch.with_open_locks(@company, []) do
        holding2 << pg_pid
        pop(release2)
        ClientDocument.find(@doc2.id).archive_or_destroy!(actor: User.find(@actor.id))
      end
    end
    pop(holding2)

    attacher2 = worker do
      attaching2 << pg_pid
      AgencyNotices::NoticeService.new(actor: User.find(@actor.id))
        .link_existing_document!(notice: AgencyNotice.find(@notice.id), client_document_id: @doc2.id, role: "notice_copy")
    rescue ClientDocumentScanner::Blocked => e
      e
    end
    wait_for_blocked_pid(pop(attaching2))
    release2 << true

    expect(outcome(archiver2)).to eq(:archived)
    expect(outcome(attacher2)).to be_a(ClientDocumentScanner::Blocked)
    TenantScope.with_company(@company.id) do
      expect(@doc2.reload.archived?).to be(true)
      expect(@doc2.evidence_retained?).to be(false)
      expect(AgencyNoticeDocument.exists?(company_id: @company.id, agency_notice_id: @notice.id, client_document_id: @doc2.id)).to be(false)
    end
  end

  it "avoids deadlock when two admins concurrently assign notices to each other across two companies via production NoticeService locks" do
    company_two = nil
    second_admin = nil
    TenantScope.as_system(reason: "Create reciprocal cross-company assignment concurrency fixtures") do
      company_two = create(:company, organization: @organization, name: "Agency Reciprocal Co #{@token}")
      second_admin = create(:user, organization: @organization, company: company_two, role: :org_admin, email: "an-conc-b-#{@token}@example.test")
    end
    TenantScope.with_company(company_two.id) do
      ModuleSwitch.turn_on!(company_two, AgencyNotice::SWITCH_KEY, actor: second_admin, expected_id: nil)
    end

    both_locked_a, both_locked_b, release = Array.new(3) { Queue.new }

    worker_a = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(@company.id) do
          AgencyNotices::NoticeService.new(actor: User.find(@actor.id)).create!(
            company: Company.find(@company.id),
            attributes: {
              agency: "irs",
              notice_code: "CP161-A",
              title: "Reciprocal assign A to B",
              notice_date: PayrollBusinessClock.today - 2,
              received_on: PayrollBusinessClock.today - 1,
              assigned_to_id: second_admin.id
            }
          ) do |locked_company, locked_actor|
            expect(AgencyNotices::NoticeService.write_access_allowed?(actor: locked_actor, company: locked_company)).to be(true)
            both_locked_a << true
            pop(release)
          end
        end
      end
    end
    @workers << worker_a

    worker_b = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company_two.id) do
          AgencyNotices::NoticeService.new(actor: User.find(second_admin.id)).create!(
            company: Company.find(company_two.id),
            attributes: {
              agency: "guam_drt",
              notice_code: "DRT-W1-B",
              title: "Reciprocal assign B to A",
              notice_date: PayrollBusinessClock.today - 2,
              received_on: PayrollBusinessClock.today - 1,
              assigned_to_id: @actor.id
            }
          ) do |locked_company, locked_actor|
            expect(AgencyNotices::NoticeService.write_access_allowed?(actor: locked_actor, company: locked_company)).to be(true)
            both_locked_b << true
            pop(release)
          end
        end
      end
    end
    @workers << worker_b

    # Wait until BOTH workers simultaneously hold production FOR SHARE locks on both User rows + their own Company FOR UPDATE
    pop(both_locked_a)
    pop(both_locked_b)
    release << true
    release << true

    notice_a = outcome(worker_a)
    notice_b = outcome(worker_b)
    expect(notice_a).to be_a(AgencyNotice)
    expect(notice_a.assigned_to_id).to eq(second_admin.id)
    expect(notice_b).to be_a(AgencyNotice)
    expect(notice_b.assigned_to_id).to eq(@actor.id)
  ensure
    if company_two
      TenantScope.as_system(reason: "Clean reciprocal concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            company_ids = [ @company.id, company_two.id ]
            AgencyNoticeDocument.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE agency_notice_events DISABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeEvent.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE agency_notice_events ENABLE TRIGGER agency_notice_events_append_only")
            AgencyNotice.where(company_id: company_ids).delete_all
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_two.id).delete_all }
            connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
            CompanyModuleSwitch.where(company_id: company_two.id).delete_all
            connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
            User.where(id: second_admin.id).delete_all if second_admin
            Company.where(id: company_two.id).delete_all
          end
        end
      end
    end
  end

  it "avoids deadlock against production CompanyAssignmentsController#bulk_update in both orderings" do
    staff = nil
    TenantScope.as_system(reason: "Create staff user for CompanyAssignmentsController concurrency race") do
      staff = create(:user, organization: @organization, company: @company, role: :accountant, email: "an-assign-#{@token}@example.test")
      create(:company_assignment, user: staff, company: @company)
    end

    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::CompanyAssignmentsController).to receive(:current_user_id).and_return(@actor.id)

    headers = { "X-Company-Id" => @company.id.to_s }
    assignment_request_worker = lambda do |pid_queue = nil|
      thread = Thread.new do
        pool.with_connection do |conn|
          pid_queue << conn.select_value("SELECT pg_backend_pid()").to_i if pid_queue
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.put(
            "/api/v1/admin/company_assignments/bulk_update",
            params: { user_id: staff.id, company_ids: [ @company.id ] },
            headers: headers
          )
          session.response.status
        end
      end
      @workers << thread
      thread
    end

    # Ordering 1: CompanyAssignmentsController#bulk_update holds canonical Org -> Company -> User locks first
    # -> NoticeService blocks cleanly on Company FOR UPDATE without deadlock
    assignment_locked, release_assignment, notice_pid = Array.new(3) { Queue.new }
    paused_assignment = false
    allow(UserCompanyAccessLocks).to receive(:with_locks).and_wrap_original do |orig, **kwargs, &blk|
      orig.call(**kwargs) do |locked_user, locked_companies|
        if !paused_assignment && locked_user.id == staff.id
          paused_assignment = true
          assignment_locked << true
          pop(release_assignment)
        end
        blk.call(locked_user, locked_companies)
      end
    end

    assigner_1 = assignment_request_worker.call
    pop(assignment_locked)

    notice_writer_1 = worker do
      notice_pid << pg_pid
      AgencyNotices::NoticeService.new(actor: User.find(@actor.id)).create!(
        company: Company.find(@company.id),
        attributes: {
          agency: "irs",
          notice_code: "CP161-CA1",
          title: "CompanyAssignmentsController ordering 1",
          notice_date: PayrollBusinessClock.today - 2,
          received_on: PayrollBusinessClock.today - 1,
          assigned_to_id: staff.id
        }
      ) do |locked_company, locked_actor|
        raise "access denied" unless AgencyNotices::NoticeService.write_access_allowed?(actor: locked_actor, company: locked_company)
      end
    end
    wait_for_blocked_pid(pop(notice_pid))
    release_assignment << true

    expect(outcome(assigner_1)).to eq(200)
    expect(outcome(notice_writer_1)).to be_a(AgencyNotice)

    # Ordering 2: NoticeService holds Org -> Company FOR UPDATE -> Switch -> User FOR SHARE first
    # -> CompanyAssignmentsController#bulk_update blocks cleanly on Company FOR KEY SHARE without deadlock
    notice_locked, release_notice, assigner_pid = Array.new(3) { Queue.new }

    notice_writer_2 = worker do
      AgencyNotices::NoticeService.new(actor: User.find(@actor.id)).create!(
        company: Company.find(@company.id),
        attributes: {
          agency: "irs",
          notice_code: "CP161-CA2",
          title: "CompanyAssignmentsController ordering 2",
          notice_date: PayrollBusinessClock.today - 2,
          received_on: PayrollBusinessClock.today - 1,
          assigned_to_id: staff.id
        }
      ) do |locked_company, locked_actor|
        raise "access denied" unless AgencyNotices::NoticeService.write_access_allowed?(actor: locked_actor, company: locked_company)
        notice_locked << true
        pop(release_notice)
      end
    end
    pop(notice_locked)

    assigner_2 = assignment_request_worker.call(assigner_pid)
    wait_for_blocked_pid(pop(assigner_pid))
    release_notice << true

    expect(outcome(notice_writer_2)).to be_a(AgencyNotice)
    expect(outcome(assigner_2)).to eq(200)
  ensure
    release_assignment << true if defined?(release_assignment) && release_assignment
    release_notice << true if defined?(release_notice) && release_notice
    if staff
      TenantScope.as_system(reason: "Clean CompanyAssignmentsController concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            connection.execute("ALTER TABLE agency_notice_events DISABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeEvent.where(company_id: @company.id, agency_notice_id: AgencyNotice.where(company_id: @company.id, assigned_to_id: staff.id).select(:id)).delete_all
            connection.execute("ALTER TABLE agency_notice_events ENABLE TRIGGER agency_notice_events_append_only")
            AgencyNotice.where(company_id: @company.id, assigned_to_id: staff.id).delete_all
            CompanyAssignment.where(user_id: staff.id).delete_all
            User.where(id: staff.id).delete_all
          end
        end
      end
    end
  end

  it "serializes concurrent production UsersController#update assignee deactivation without deadlock so a deactivated assignee is never persisted" do
    assignee = nil
    TenantScope.as_system(reason: "Create assignee for UsersController deactivation race") do
      assignee = create(:user, organization: @organization, company: @company, role: :accountant, email: "an-deact-#{@token}@example.test")
      create(:company_assignment, user: assignee, company: @company)
    end

    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id).and_return(@actor.id)

    deactivator_locked, release_deactivator, writer_pid = Array.new(3) { Queue.new }
    paused_user_update = false
    allow(UserCompanyAccessLocks).to receive(:with_locks).and_wrap_original do |orig, **kwargs, &blk|
      orig.call(**kwargs) do |locked_user, locked_companies|
        if !paused_user_update && locked_user.id == assignee.id
          paused_user_update = true
          deactivator_locked << true
          pop(release_deactivator)
        end
        blk.call(locked_user, locked_companies)
      end
    end

    deactivator = Thread.new do
      pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{assignee.id}",
          params: { user: { active: false, company_ids: [ @company.id ] } },
          headers: { "X-Company-Id" => @company.id.to_s }
        )
        session.response.status
      end
    end
    @workers << deactivator
    pop(deactivator_locked)

    notice_writer = worker do
      writer_pid << pg_pid
      AgencyNotices::NoticeService.new(actor: User.find(@actor.id)).create!(
        company: Company.find(@company.id),
        attributes: {
          agency: "irs",
          notice_code: "CP161-DEACT",
          title: "Assignee deactivation race",
          notice_date: PayrollBusinessClock.today - 2,
          received_on: PayrollBusinessClock.today - 1,
          assigned_to_id: assignee.id
        }
      ) do |locked_company, locked_actor|
        raise "access denied" unless AgencyNotices::NoticeService.write_access_allowed?(actor: locked_actor, company: locked_company)
      end
    rescue ActiveRecord::RecordInvalid => e
      e
    end

    # NoticeService MUST block on Company FOR UPDATE until UsersController#update commits deactivation
    wait_for_blocked_pid(pop(writer_pid))
    release_deactivator << true

    expect(outcome(deactivator)).to eq(200)
    result = outcome(notice_writer)
    expect(result).to be_a(ActiveRecord::RecordInvalid)
    expect(result.record.errors[:assigned_to_id]).to be_present

    TenantScope.with_company(@company.id) do
      expect(User.find(assignee.id).active?).to be(false)
      expect(AgencyNotice.where(company_id: @company.id, assigned_to_id: assignee.id)).to be_empty
    end

    # Reverse ordering: re-activate assignee, NoticeService holds Org -> Company FOR UPDATE -> Switch -> User FOR SHARE first
    # -> production UsersController#update blocks cleanly on Company FOR KEY SHARE without deadlock and commits deactivation
    TenantScope.as_system(reason: "Re-activate assignee for reverse UsersController ordering") do
      User.where(id: assignee.id).update_all(active: true, deactivated_at: nil, deactivation_reason: nil)
    end

    notice_locked, release_notice, deactivator_pid = Array.new(3) { Queue.new }
    notice_writer_2 = worker do
      AgencyNotices::NoticeService.new(actor: User.find(@actor.id)).create!(
        company: Company.find(@company.id),
        attributes: {
          agency: "irs",
          notice_code: "CP161-DEACT-REV",
          title: "Assignee deactivation reverse ordering",
          notice_date: PayrollBusinessClock.today - 2,
          received_on: PayrollBusinessClock.today - 1,
          assigned_to_id: assignee.id
        }
      ) do |locked_company, locked_actor|
        raise "access denied" unless AgencyNotices::NoticeService.write_access_allowed?(actor: locked_actor, company: locked_company)
        notice_locked << true
        pop(release_notice)
      end
    end
    pop(notice_locked)

    deactivator_2 = Thread.new do
      pool.with_connection do |conn|
        deactivator_pid << conn.select_value("SELECT pg_backend_pid()").to_i
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{assignee.id}",
          params: { user: { active: false, company_ids: [ @company.id ] } },
          headers: { "X-Company-Id" => @company.id.to_s }
        )
        session.response.status
      end
    end
    @workers << deactivator_2
    wait_for_blocked_pid(pop(deactivator_pid))
    release_notice << true

    expect(outcome(notice_writer_2)).to be_a(AgencyNotice)
    expect(outcome(deactivator_2)).to eq(200)
    TenantScope.with_company(@company.id) do
      expect(User.find(assignee.id).active?).to be(false)
    end
  ensure
    release_deactivator << true if defined?(release_deactivator) && release_deactivator
    release_notice << true if defined?(release_notice) && release_notice
    if assignee
      TenantScope.as_system(reason: "Clean assignee deactivation fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            notice_ids = AgencyNotice.where(company_id: @company.id, assigned_to_id: assignee.id).select(:id)
            AgencyNoticeDocument.where(company_id: @company.id, agency_notice_id: notice_ids).delete_all
            connection.execute("ALTER TABLE agency_notice_events DISABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeEvent.where(company_id: @company.id, agency_notice_id: notice_ids).delete_all
            connection.execute("ALTER TABLE agency_notice_events ENABLE TRIGGER agency_notice_events_append_only")
            AgencyNotice.where(company_id: @company.id, assigned_to_id: assignee.id).delete_all
            CompanyAssignment.where(user_id: assignee.id).delete_all
            User.where(id: assignee.id).delete_all
          end
        end
      end
    end
  end

  it "re-verifies live company access after QueueQuery#call snapshot closes so mid-snapshot company revocation never leaks notices, counts, or metadata" do
    staff = nil
    former_assignee = nil
    other_company = nil
    other_notice = nil
    original_assigned_to_id = @notice.assigned_to_id

    TenantScope.as_system(reason: "Create multi-company fixtures for QueueQuery post-snapshot revocation test") do
      other_company = create(:company, organization: @organization, name: "Agency Concurrency Other Co #{@token}")
      staff = create(:user, organization: @organization, company: @company, role: :accountant, explicit_company_assignments: true, email: "an-snap-#{@token}@example.test")
      former_assignee = create(:user, organization: @organization, company: @company, role: :accountant, active: false, name: "Former Revoked Co Assignee", email: "an-former-#{@token}@example.test")
      create(:company_assignment, user: staff, company: @company)
      create(:company_assignment, user: staff, company: other_company)
      AgencyNotice.where(id: @notice.id).update_all(assigned_to_id: former_assignee.id)
    end

    TenantScope.with_company(other_company.id) do
      fresh_actor = User.find(@actor.id)
      ModuleSwitch.turn_on!(other_company, AgencyNotice::SWITCH_KEY, actor: fresh_actor, expected_id: nil)
      other_notice = AgencyNotices::NoticeService.new(actor: fresh_actor).create!(
        company: other_company,
        attributes: {
          agency: "guam_drt",
          notice_code: "DRT-101",
          title: "Still accessible notice",
          notice_date: PayrollBusinessClock.today - 2,
          received_on: PayrollBusinessClock.today - 1
        }
      )
    end

    # Case 1: Mid-snapshot revocation of @company while other_company remains accessible ->
    # retries once and returns ONLY other_company's rows, counts, and metadata.
    companies_loaded_1, revocation_committed_1 = Array.new(2) { Queue.new }
    paused_case_1 = false
    allow(ModuleSwitch).to receive(:enabled_company_ids).and_wrap_original do |orig, companies, key|
      result = orig.call(companies, key)
      if !paused_case_1 && key == AgencyNotice::SWITCH_KEY
        paused_case_1 = true
        companies_loaded_1 << true
        pop(revocation_committed_1)
      end
      result
    end

    reader_1 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "QueueQuery mid-snapshot partial revocation reader") do
          AgencyNotices::QueueQuery.new(user: User.find(staff.id)).call
        end
      end
    end
    @workers << reader_1
    pop(companies_loaded_1)

    revoker_1 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit mid-snapshot revocation of @company on second connection") do
          CompanyAssignment.where(user_id: staff.id, company_id: @company.id).update_all(expires_at: 1.minute.ago)
        end
        true
      end
    end
    @workers << revoker_1
    expect(outcome(revoker_1)).to be(true)
    revocation_committed_1 << true

    partial_payload = outcome(reader_1)
    expect(partial_payload[:data].map { |n| n[:id] }).to eq([ other_notice.id ])
    expect(partial_payload.dig(:summary, :open_count)).to eq(1)
    expect(partial_payload.dig(:meta, :eligible_companies).map { |c| c[:id] }).to eq([ other_company.id ])
    expect(partial_payload.dig(:meta, :filter_companies).map { |c| c[:id] }).to eq([ other_company.id ])
    expect(partial_payload.dig(:meta, :filter_assignees).map { |u| u[:id] }).not_to include(former_assignee.id)

    # Case 2: Mid-snapshot revocation of the last remaining company (other_company) ->
    # returns empty payload with zero rows, zero counts, and empty metadata.
    companies_loaded_2, revocation_committed_2 = Array.new(2) { Queue.new }
    paused_case_2 = false
    allow(ModuleSwitch).to receive(:enabled_company_ids).and_wrap_original do |orig, companies, key|
      result = orig.call(companies, key)
      if !paused_case_2 && key == AgencyNotice::SWITCH_KEY
        paused_case_2 = true
        companies_loaded_2 << true
        pop(revocation_committed_2)
      end
      result
    end

    reader_2 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "QueueQuery mid-snapshot full revocation reader") do
          AgencyNotices::QueueQuery.new(user: User.find(staff.id)).call
        end
      end
    end
    @workers << reader_2
    pop(companies_loaded_2)

    revoker_2 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit mid-snapshot revocation of other_company on second connection") do
          CompanyAssignment.where(user_id: staff.id, company_id: other_company.id).update_all(expires_at: 1.minute.ago)
        end
        true
      end
    end
    @workers << revoker_2
    expect(outcome(revoker_2)).to be(true)
    revocation_committed_2 << true

    empty_after_revoke = outcome(reader_2)
    expect(empty_after_revoke[:data]).to eq([])
    expect(empty_after_revoke[:summary]).to eq(overdue_count: 0, due_soon_count: 0, open_count: 0, demo_open_count: 0)
    expect(empty_after_revoke.dig(:meta, :total_count)).to eq(0)
    expect(empty_after_revoke.dig(:meta, :eligible_companies)).to eq([])
    expect(empty_after_revoke.dig(:meta, :filter_companies)).to eq([])
    expect(empty_after_revoke.dig(:meta, :filter_assignees)).to eq([])

    # Case 3: Mid-snapshot revocation during BOTH attempt 1 and retry attempt 2 ->
    # fails closed with empty payload (capped at 2 attempts).
    TenantScope.as_system(reason: "Restore both company assignments for double-revocation fail-closed test") do
      CompanyAssignment.where(user_id: staff.id, company_id: [ @company.id, other_company.id ]).update_all(expires_at: nil)
    end

    attempt_1_loaded, attempt_1_revoked, attempt_2_loaded, attempt_2_revoked = Array.new(4) { Queue.new }
    attempt_calls = 0
    allow(ModuleSwitch).to receive(:enabled_company_ids).and_wrap_original do |orig, companies, key|
      result = orig.call(companies, key)
      if key == AgencyNotice::SWITCH_KEY
        attempt_calls += 1
        if attempt_calls == 1
          attempt_1_loaded << true
          pop(attempt_1_revoked)
        elsif attempt_calls == 2
          attempt_2_loaded << true
          pop(attempt_2_revoked)
        end
      end
      result
    end

    reader_3 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "QueueQuery double mid-snapshot revocation reader") do
          AgencyNotices::QueueQuery.new(user: User.find(staff.id)).call
        end
      end
    end
    @workers << reader_3

    pop(attempt_1_loaded)
    revoker_3a = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit first mid-snapshot revocation") do
          CompanyAssignment.where(user_id: staff.id, company_id: @company.id).update_all(expires_at: 1.minute.ago)
        end
        true
      end
    end
    @workers << revoker_3a
    expect(outcome(revoker_3a)).to be(true)
    attempt_1_revoked << true

    pop(attempt_2_loaded)
    revoker_3b = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit second mid-snapshot revocation") do
          CompanyAssignment.where(user_id: staff.id, company_id: other_company.id).update_all(expires_at: 1.minute.ago)
        end
        true
      end
    end
    @workers << revoker_3b
    expect(outcome(revoker_3b)).to be(true)
    attempt_2_revoked << true

    fail_closed_payload = outcome(reader_3)
    expect(attempt_calls).to eq(2)
    expect(fail_closed_payload[:data]).to eq([])
    expect(fail_closed_payload[:summary]).to eq(overdue_count: 0, due_soon_count: 0, open_count: 0, demo_open_count: 0)
    expect(fail_closed_payload.dig(:meta, :eligible_companies)).to eq([])
    expect(fail_closed_payload.dig(:meta, :filter_companies)).to eq([])
    expect(fail_closed_payload.dig(:meta, :filter_assignees)).to eq([])
  ensure
    revocation_committed_1 << true if defined?(revocation_committed_1) && revocation_committed_1
    revocation_committed_2 << true if defined?(revocation_committed_2) && revocation_committed_2
    attempt_1_revoked << true if defined?(attempt_1_revoked) && attempt_1_revoked
    attempt_2_revoked << true if defined?(attempt_2_revoked) && attempt_2_revoked
    TenantScope.as_system(reason: "Clean QueueQuery post-snapshot revocation fixtures") do
      pool.with_connection do |connection|
        connection.transaction do
          AgencyNotice.where(id: @notice.id).update_all(assigned_to_id: original_assigned_to_id) if @notice
          if other_company
            AgencyNoticeDocument.where(company_id: other_company.id).delete_all
            connection.execute("ALTER TABLE agency_notice_events DISABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeEvent.where(company_id: other_company.id).delete_all
            connection.execute("ALTER TABLE agency_notice_events ENABLE TRIGGER agency_notice_events_append_only")
            AgencyNotice.where(company_id: other_company.id).delete_all
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: other_company.id).delete_all }
            connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
            CompanyModuleSwitch.where(company_id: other_company.id).delete_all
            connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          end
          CompanyAssignment.where(user_id: [ staff&.id, former_assignee&.id ].compact).delete_all
          User.where(id: [ staff&.id, former_assignee&.id ].compact).delete_all
          Company.where(id: other_company.id).delete_all if other_company
        end
      end
    end
  end

  it "raises UnauthorizedError from QueueQuery#call and returns 403 from GET /api/v1/admin/agency_notices on mid-snapshot admin deactivation or role downgrade" do
    deactivated_admin = nil
    downgraded_admin = nil
    TenantScope.as_system(reason: "Create admins for QueueQuery mid-snapshot actor revocation test") do
      deactivated_admin = create(:user, organization: @organization, company: @company, role: :org_admin, last_active_at: Time.current, email: "an-qdeact-#{@token}@example.test")
      downgraded_admin = create(:user, organization: @organization, company: @company, role: :org_admin, last_active_at: Time.current, email: "an-qdown-#{@token}@example.test")
    end

    allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:current_user) do |controller|
      actor_id = controller.request.headers["X-Test-Actor-Id"].to_i
      User.find(actor_id)
    end
    allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:current_user_id) do |controller|
      controller.request.headers["X-Test-Actor-Id"].to_i
    end

    # Case 1: Direct QueueQuery#call raises UnauthorizedError when org_admin is deactivated mid-snapshot
    loaded_1, committed_1 = Array.new(2) { Queue.new }
    paused_1 = false
    allow(ModuleSwitch).to receive(:enabled_company_ids).and_wrap_original do |orig, companies, key|
      result = orig.call(companies, key)
      if !paused_1 && key == AgencyNotice::SWITCH_KEY
        paused_1 = true
        loaded_1 << true
        pop(committed_1)
      end
      result
    end

    reader_1 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "QueueQuery mid-snapshot deactivation reader") do
          AgencyNotices::QueueQuery.new(user: User.find(deactivated_admin.id)).call
        rescue AgencyNotices::QueueQuery::UnauthorizedError => e
          e
        end
      end
    end
    @workers << reader_1
    pop(loaded_1)

    revoker_1 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit admin deactivation mid-snapshot") do
          User.where(id: deactivated_admin.id).update_all(active: false)
        end
        true
      end
    end
    @workers << revoker_1
    expect(outcome(revoker_1)).to be(true)
    committed_1 << true

    expect(outcome(reader_1)).to be_a(AgencyNotices::QueueQuery::UnauthorizedError)

    # Case 2: GET /api/v1/admin/agency_notices returns 403 with zero notice rows/counts/company metadata on mid-snapshot deactivation
    TenantScope.as_system(reason: "Reactivate admin for HTTP mid-snapshot deactivation test") do
      User.where(id: deactivated_admin.id).update_all(active: true, last_active_at: Time.current)
    end

    loaded_2, committed_2 = Array.new(2) { Queue.new }
    paused_2 = false
    allow(ModuleSwitch).to receive(:enabled_company_ids).and_wrap_original do |orig, companies, key|
      result = orig.call(companies, key)
      if !paused_2 && key == AgencyNotice::SWITCH_KEY
        paused_2 = true
        loaded_2 << true
        pop(committed_2)
      end
      result
    end

    http_reader_1 = Thread.new do
      pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.get(
          "/api/v1/admin/agency_notices",
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => deactivated_admin.id.to_s }
        )
        [ session.response.status, session.response.parsed_body ]
      end
    end
    @workers << http_reader_1
    pop(loaded_2)

    revoker_2 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit admin deactivation during GET /agency_notices") do
          User.where(id: deactivated_admin.id).update_all(active: false)
        end
        true
      end
    end
    @workers << revoker_2
    expect(outcome(revoker_2)).to be(true)
    committed_2 << true

    status_1, body_1 = outcome(http_reader_1)
    expect(status_1).to eq(403)
    expect(body_1).to eq("error" => "Access denied")

    # Case 3: GET /api/v1/admin/agency_notices returns 403 on mid-snapshot role downgrade to client
    loaded_3, committed_3 = Array.new(2) { Queue.new }
    paused_3 = false
    allow(ModuleSwitch).to receive(:enabled_company_ids).and_wrap_original do |orig, companies, key|
      result = orig.call(companies, key)
      if !paused_3 && key == AgencyNotice::SWITCH_KEY
        paused_3 = true
        loaded_3 << true
        pop(committed_3)
      end
      result
    end

    http_reader_2 = Thread.new do
      pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.get(
          "/api/v1/admin/agency_notices",
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => downgraded_admin.id.to_s }
        )
        [ session.response.status, session.response.parsed_body ]
      end
    end
    @workers << http_reader_2
    pop(loaded_3)

    revoker_3 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit admin role downgrade during GET /agency_notices") do
          User.where(id: downgraded_admin.id).update_all(role: User.roles.fetch("client"))
        end
        true
      end
    end
    @workers << revoker_3
    expect(outcome(revoker_3)).to be(true)
    committed_3 << true

    status_2, body_2 = outcome(http_reader_2)
    expect(status_2).to eq(403)
    expect(body_2).to eq("error" => "Access denied")
  ensure
    committed_1 << true if defined?(committed_1) && committed_1
    committed_2 << true if defined?(committed_2) && committed_2
    committed_3 << true if defined?(committed_3) && committed_3
    if deactivated_admin || downgraded_admin
      TenantScope.as_system(reason: "Clean QueueQuery actor revocation fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            User.where(id: [ deactivated_admin&.id, downgraded_admin&.id ].compact).delete_all
          end
        end
      end
    end
  end

  it "serializes GET /api/v1/admin/agency_notices/:id status, lock_version, and timeline from one snapshot when another staff member resolves the notice" do
    allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:current_user) { User.find(@actor.id) }
    allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:current_user_id).and_return(@actor.id)

    resolve_notice = lambda do |reason|
      Thread.new do
        pool.with_connection do
          TenantScope.with_company(@company.id) do
            fresh = AgencyNotice.find(@notice.id)
            AgencyNotices::NoticeService.new(actor: User.find(@actor.id)).update!(
              notice: fresh,
              attributes: {
                status: fresh.status == "resolved" ? "open" : "resolved",
                disposition: fresh.status == "resolved" ? nil : "resolved_no_balance",
                resolution_summary: reason,
                lock_version: fresh.lock_version
              }
            ).lock_version
          end
        end
      end
    end

    show_notice = lambda do
      Thread.new do
        Thread.current[:agency_notice_show_reader] = true
        pool.with_connection do
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.get(
            "/api/v1/admin/agency_notices/#{@notice.id}",
            headers: { "X-Company-Id" => @company.id.to_s }
          )
          [ session.response.status, session.response.parsed_body ]
        end
      end
    end

    timeline_status = lambda do |data|
      data.fetch("events").reverse.find { |event| event["to_status"].present? }&.fetch("to_status") || "open"
    end

    initial_lock_version = TenantScope.with_company(@company.id) { AgencyNotice.find(@notice.id).lock_version }

    # Case 1: the resolution commits after the request starts but before the
    # read snapshot opens. The response must show the resolved row and event.
    opening_1, resolved_1 = Array.new(2) { Queue.new }
    allow(AgencyNotices::QueueQuery).to receive(:with_consistent_read_snapshot).and_wrap_original do |orig, &blk|
      if Thread.current[:agency_notice_show_reader] && !Thread.current[:agency_notice_paused]
        Thread.current[:agency_notice_paused] = true
        opening_1 << true
        pop(resolved_1)
      end
      orig.call(&blk)
    end

    reader_1 = show_notice.call
    @workers << reader_1
    pop(opening_1)
    resolver_1 = resolve_notice.call("Resolved before the read snapshot opened")
    @workers << resolver_1
    resolved_lock_version = outcome(resolver_1)
    expect(resolved_lock_version).to be > initial_lock_version
    resolved_1 << true

    status_1, body_1 = outcome(reader_1)
    expect(status_1).to eq(200)
    data_1 = body_1.fetch("data")
    expect(data_1).to include("status" => "resolved", "lock_version" => resolved_lock_version)
    expect(data_1.fetch("events").map { |event| event["event_type"] }).to include("resolved")
    expect(timeline_status.call(data_1)).to eq(data_1["status"])

    # Case 2: reopening commits after the snapshot loaded the notice row but
    # before the timeline is serialized. The response must stay on the
    # snapshot: resolved row, resolved lock_version, and no reopened event.
    loaded_2, reopened_2 = Array.new(2) { Queue.new }
    allow(AgencyNotices::QueueQuery).to receive(:with_consistent_read_snapshot).and_call_original
    allow(AgencyNotices::Serializer).to receive(:detail).and_wrap_original do |orig, notice, **kwargs|
      if Thread.current[:agency_notice_show_reader] && !Thread.current[:agency_notice_paused]
        Thread.current[:agency_notice_paused] = true
        loaded_2 << true
        pop(reopened_2)
      end
      orig.call(notice, **kwargs)
    end

    reader_2 = show_notice.call
    @workers << reader_2
    pop(loaded_2)
    reopener_2 = resolve_notice.call("Reopened while the read snapshot was open")
    @workers << reopener_2
    reopened_lock_version = outcome(reopener_2)
    expect(reopened_lock_version).to be > resolved_lock_version
    reopened_2 << true

    status_2, body_2 = outcome(reader_2)
    expect(status_2).to eq(200)
    data_2 = body_2.fetch("data")
    expect(data_2).to include("status" => "resolved", "lock_version" => resolved_lock_version)
    expect(data_2.fetch("events").map { |event| event["event_type"] }).not_to include("reopened")
    expect(timeline_status.call(data_2)).to eq(data_2["status"])
  ensure
    resolved_1 << true if defined?(resolved_1) && resolved_1
    reopened_2 << true if defined?(reopened_2) && reopened_2
  end

  it "avoids deadlock when two admins concurrently update each other via UsersController#update with AuditLog writes" do
    admin_b = nil
    TenantScope.as_system(reason: "Create second admin for reciprocal update concurrency test") do
      User.where(id: @actor.id).update_all(last_active_at: Time.current)
      admin_b = create(:user, organization: @organization, company: @company, role: :org_admin, name: "Admin B Initial", email: "an-recip-#{@token}@example.test", last_active_at: Time.current)
    end

    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user) do |controller|
      actor_id = controller.request.headers["X-Test-Actor-Id"].to_i
      User.find(actor_id)
    end
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id) do |controller|
      controller.request.headers["X-Test-Actor-Id"].to_i
    end

    # Pause BOTH requests right after UserCompanyAccessLocks acquires its FOR NO KEY UPDATE lock
    # on the target user so both transactions simultaneously hold their target user lock before
    # executing AuditLog.record! (which acquires FOR KEY SHARE on the acting admin's user row).
    both_locked = Queue.new
    release_both = Queue.new
    allow(UserCompanyAccessLocks).to receive(:with_locks).and_wrap_original do |orig, **kwargs, &blk|
      orig.call(**kwargs) do |locked_user, locked_companies|
        if [ @actor.id, admin_b.id ].include?(locked_user.id)
          both_locked << locked_user.id
          pop(release_both)
        end
        blk.call(locked_user, locked_companies)
      end
    end

    updater_a = Thread.new do
      pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{admin_b.id}",
          params: { user: { name: "Admin B Updated By A" } },
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => @actor.id.to_s }
        )
        session.response.status
      end
    end
    updater_b = Thread.new do
      pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{@actor.id}",
          params: { user: { name: "Admin A Updated By B" } },
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => admin_b.id.to_s }
        )
        session.response.status
      end
    end
    @workers.push(updater_a, updater_b)

    locked_ids = [ pop(both_locked), pop(both_locked) ]
    expect(locked_ids).to contain_exactly(@actor.id, admin_b.id)
    2.times { release_both << true }

    expect(outcome(updater_a)).to eq(200)
    expect(outcome(updater_b)).to eq(200)

    TenantScope.as_system(reason: "Verify reciprocal admin updates and audit logs") do
      expect(User.find(admin_b.id).name).to eq("Admin B Updated By A")
      expect(User.find(@actor.id).name).to eq("Admin A Updated By B")
      expect(AuditLog.where(action: "users#updated", user_id: @actor.id, record_id: admin_b.id)).to exist
      expect(AuditLog.where(action: "users#updated", user_id: admin_b.id, record_id: @actor.id)).to exist
    end
  ensure
    2.times { release_both << true } if defined?(release_both) && release_both
    if admin_b
      TenantScope.as_system(reason: "Clean reciprocal admin update fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            with_audit_log_owner_escape_hatch { AuditLog.where(action: "users#updated", user_id: [ @actor.id, admin_b.id ]).delete_all }
            User.where(id: admin_b.id).delete_all
          end
        end
      end
    end
  end

  it "returns [false, []] from EligibleAssigneesQuery.fetch when requester access is revoked on a second connection after the REPEATABLE READ snapshot opens" do
    staff = nil
    second_admin = nil
    TenantScope.as_system(reason: "Create staff and admin for post-snapshot EligibleAssigneesQuery revocation test") do
      staff = create(:user, organization: @organization, company: @company, role: :accountant, email: "an-elig-staff-#{@token}@example.test")
      create(:company_assignment, user: staff, company: @company)
      second_admin = create(:user, organization: @organization, company: @company, role: :org_admin, email: "an-elig-admin-#{@token}@example.test")
    end

    # Case 1: Accountant assignment revoked on Connection B while Connection A is inside REPEATABLE READ snapshot
    snapshot_opened_1, revocation_committed_1 = Array.new(2) { Queue.new }
    paused_case_1 = false
    allow(CompanyStaffAccess).to receive(:active_staff_for_company?).and_wrap_original do |orig, **kwargs|
      if !paused_case_1
        paused_case_1 = true
        snapshot_opened_1 << true
        pop(revocation_committed_1)
      end
      orig.call(**kwargs)
    end

    reader_1 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "EligibleAssigneesQuery mid-snapshot assignment revocation reader") do
          AgencyNotices::EligibleAssigneesQuery.fetch(
            company: Company.find(@company.id),
            actor: User.find(staff.id),
            organization_id: @organization.id
          )
        end
      end
    end
    @workers << reader_1
    pop(snapshot_opened_1)

    revoker_1 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit assignment revocation on second connection") do
          CompanyAssignment.where(user_id: staff.id, company_id: @company.id).update_all(expires_at: 1.minute.ago)
        end
        true
      end
    end
    @workers << revoker_1
    expect(outcome(revoker_1)).to be(true)
    revocation_committed_1 << true

    expect(outcome(reader_1)).to eq([ false, [] ])

    # Case 2: Org admin deactivated on Connection B while Connection A is inside REPEATABLE READ snapshot
    snapshot_opened_2, revocation_committed_2 = Array.new(2) { Queue.new }
    paused_case_2 = false
    allow(CompanyStaffAccess).to receive(:active_staff_for_company?).and_wrap_original do |orig, **kwargs|
      if !paused_case_2
        paused_case_2 = true
        snapshot_opened_2 << true
        pop(revocation_committed_2)
      end
      orig.call(**kwargs)
    end

    reader_2 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "EligibleAssigneesQuery mid-snapshot admin deactivation reader") do
          AgencyNotices::EligibleAssigneesQuery.fetch(
            company: Company.find(@company.id),
            actor: User.find(second_admin.id),
            organization_id: @organization.id
          )
        end
      end
    end
    @workers << reader_2
    pop(snapshot_opened_2)

    revoker_2 = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "Commit admin deactivation on second connection") do
          User.where(id: second_admin.id).update_all(active: false)
        end
        true
      end
    end
    @workers << revoker_2
    expect(outcome(revoker_2)).to be(true)
    revocation_committed_2 << true

    expect(outcome(reader_2)).to eq([ false, [] ])
  ensure
    revocation_committed_1 << true if defined?(revocation_committed_1) && revocation_committed_1
    revocation_committed_2 << true if defined?(revocation_committed_2) && revocation_committed_2
    if staff || second_admin
      TenantScope.as_system(reason: "Clean post-snapshot EligibleAssigneesQuery revocation fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            CompanyAssignment.where(user_id: [ staff&.id, second_admin&.id ].compact).delete_all
            User.where(id: [ staff&.id, second_admin&.id ].compact).delete_all
          end
        end
      end
    end
  end

  it "avoids deadlock when two admins concurrently update each other's uniquely indexed email via UsersController#update with AuditLog writes" do
    admin_b = nil
    original_actor_email = @actor.email
    original_actor_role = @actor.role
    # Only a super admin may re-address an Organization Admin or Super Admin
    # (StaffRolePolicy.privileged_role_write_allowed?), so both editors are
    # super admins here; the lock order under test is the same.
    TenantScope.as_system(reason: "Create second admin for reciprocal email update concurrency test") do
      User.where(id: @actor.id).update_all(last_active_at: Time.current, role: User.roles.fetch("super_admin"))
      admin_b = create(:user, organization: @organization, company: @company, role: :super_admin, name: "Admin B Email", email: "an-recip-email-#{@token}@example.test", last_active_at: Time.current)
    end

    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user) do |controller|
      actor_id = controller.request.headers["X-Test-Actor-Id"].to_i
      User.find(actor_id)
    end
    allow_any_instance_of(Api::V1::Admin::UsersController).to receive(:current_user_id) do |controller|
      controller.request.headers["X-Test-Actor-Id"].to_i
    end

    # Ordering 1: Admin A locks [@actor (FOR KEY SHARE), admin_b (FOR UPDATE)] first;
    # Admin B requesting [@actor (FOR UPDATE), admin_b (FOR KEY SHARE)] blocks cleanly on @actor without deadlock.
    first_locked_1, release_1, blocked_pid_1, entered_locks_1 = Array.new(4) { Queue.new }
    paused_1 = false
    allow(UserCompanyAccessLocks).to receive(:with_locks).and_wrap_original do |orig, **kwargs, &blk|
      entered_locks_1 << true if kwargs[:user].id == @actor.id
      orig.call(**kwargs) do |locked_user, locked_companies|
        if !paused_1 && locked_user.id == admin_b.id
          paused_1 = true
          first_locked_1 << true
          pop(release_1)
        end
        blk.call(locked_user, locked_companies)
      end
    end

    updater_a1 = Thread.new do
      pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{admin_b.id}",
          params: { user: { email: "an-recip-b1-#{@token}@example.test" } },
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => @actor.id.to_s }
        )
        session.response.status
      end
    end
    @workers << updater_a1
    pop(first_locked_1)

    updater_b1 = Thread.new do
      pool.with_connection do |conn|
        blocked_pid_1 << conn.select_value("SELECT pg_backend_pid()").to_i
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{@actor.id}",
          params: { user: { email: "an-recip-a1-#{@token}@example.test" } },
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => admin_b.id.to_s }
        )
        session.response.status
      end
    end
    @workers << updater_b1
    pop(entered_locks_1)
    blocked_query_1 = wait_for_blocked_pid(pop(blocked_pid_1))
    expect(blocked_query_1).to match(/\ASELECT\b.*\bFROM\s+"users"\s+.*\bFOR UPDATE\b/im)
    expect(blocked_query_1).not_to match(/last_active_at/i)
    release_1 << true

    expect(outcome(updater_a1)).to eq(200)
    expect(outcome(updater_b1)).to eq(200)

    # Ordering 2: Admin B locks [@actor (FOR UPDATE), admin_b (FOR KEY SHARE)] first;
    # Admin A requesting [@actor (FOR KEY SHARE), admin_b (FOR UPDATE)] blocks cleanly on @actor without deadlock.
    first_locked_2, release_2, blocked_pid_2, entered_locks_2 = Array.new(4) { Queue.new }
    paused_2 = false
    allow(UserCompanyAccessLocks).to receive(:with_locks).and_wrap_original do |orig, **kwargs, &blk|
      entered_locks_2 << true if kwargs[:user].id == admin_b.id
      orig.call(**kwargs) do |locked_user, locked_companies|
        if !paused_2 && locked_user.id == @actor.id
          paused_2 = true
          first_locked_2 << true
          pop(release_2)
        end
        blk.call(locked_user, locked_companies)
      end
    end

    updater_b2 = Thread.new do
      pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{@actor.id}",
          params: { user: { email: "an-recip-a2-#{@token}@example.test" } },
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => admin_b.id.to_s }
        )
        session.response.status
      end
    end
    @workers << updater_b2
    pop(first_locked_2)

    updater_a2 = Thread.new do
      pool.with_connection do |conn|
        blocked_pid_2 << conn.select_value("SELECT pg_backend_pid()").to_i
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/admin/users/#{admin_b.id}",
          params: { user: { email: "an-recip-b2-#{@token}@example.test" } },
          headers: { "X-Company-Id" => @company.id.to_s, "X-Test-Actor-Id" => @actor.id.to_s }
        )
        session.response.status
      end
    end
    @workers << updater_a2
    pop(entered_locks_2)
    blocked_query_2 = wait_for_blocked_pid(pop(blocked_pid_2))
    expect(blocked_query_2).to match(/\ASELECT\b.*\bFROM\s+"users"\s+.*\bFOR KEY SHARE\b/im)
    expect(blocked_query_2).not_to match(/last_active_at/i)
    release_2 << true

    expect(outcome(updater_b2)).to eq(200)
    expect(outcome(updater_a2)).to eq(200)

    TenantScope.as_system(reason: "Verify reciprocal admin email updates and audit logs") do
      expect(User.find(admin_b.id).email).to eq("an-recip-b2-#{@token}@example.test")
      expect(User.find(@actor.id).email).to eq("an-recip-a2-#{@token}@example.test")
      expect(AuditLog.where(action: "users#updated", user_id: @actor.id, record_id: admin_b.id).count).to eq(2)
      expect(AuditLog.where(action: "users#updated", user_id: admin_b.id, record_id: @actor.id).count).to eq(2)
    end
  ensure
    release_1 << true if defined?(release_1) && release_1
    release_2 << true if defined?(release_2) && release_2
    TenantScope.as_system(reason: "Clean reciprocal admin email update fixtures") do
      pool.with_connection do |connection|
        connection.transaction do
          User.where(id: @actor.id).update_all(email: original_actor_email, role: User.roles.fetch(original_actor_role))
          if admin_b
            with_audit_log_owner_escape_hatch { AuditLog.where(action: "users#updated", user_id: [ @actor.id, admin_b.id ]).delete_all }
            User.where(id: admin_b.id).delete_all
          end
        end
      end
    end
  end
end
