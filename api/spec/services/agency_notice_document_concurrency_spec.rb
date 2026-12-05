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
            connection.execute("ALTER TABLE agency_notice_events DISABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeEvent.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE agency_notice_events ENABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeDocument.where(company_id: @company.id).delete_all
            AgencyNotice.where(company_id: @company.id).delete_all
            PortalMessageAttachment.where(company_id: @company.id).delete_all
            ClientPortalMessage.where(company_id: @company.id).delete_all
            ClientPortalThread.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE client_documents DISABLE TRIGGER retained_client_documents_delete")
            connection.execute("ALTER TABLE client_documents DISABLE TRIGGER hard_retained_client_documents_update")
            ClientDocument.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE client_documents ENABLE TRIGGER hard_retained_client_documents_update")
            connection.execute("ALTER TABLE client_documents ENABLE TRIGGER retained_client_documents_delete")
            AuditLog.where(organization_id: @organization.id).delete_all
            AuditLog.where(company_id: @company.id).delete_all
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
        blocked = pool.with_connection do |conn|
          conn.select_value(
            "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = #{pid.to_i}"
          )
        end
        break if blocked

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

  it "avoids deadlock when two admins concurrently assign notices to each other across two companies using FOR SHARE actor locks" do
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

    revalidate_for = lambda do |user_id, ready_queue|
      lambda do |locked_company|
        actor = User.where(id: user_id).lock("FOR SHARE").first!
        locked_company.company_assignments.where(user_id: actor.id).lock("FOR SHARE").load
        ready_queue << true
        pop(release)
        actor
      end
    end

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
            },
            &revalidate_for.call(@actor.id, both_locked_a)
          )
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
            },
            &revalidate_for.call(second_admin.id, both_locked_b)
          )
        end
      end
    end
    @workers << worker_b

    # Wait until BOTH workers hold FOR SHARE on their own User row concurrently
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
            connection.execute("ALTER TABLE agency_notice_events DISABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeEvent.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE agency_notice_events ENABLE TRIGGER agency_notice_events_append_only")
            AgencyNoticeDocument.where(company_id: company_ids).delete_all
            AgencyNotice.where(company_id: company_ids).delete_all
            AuditLog.where(company_id: company_two.id).delete_all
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
end
