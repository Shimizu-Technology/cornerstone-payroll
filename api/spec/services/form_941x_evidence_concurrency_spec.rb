# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Form 941-X evidence attach vs archive concurrency", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @token = SecureRandom.hex(4)
    TenantScope.as_system(reason: "Create Form 941-X concurrency fixtures") do
      @organization = create(:organization, slug: "f941x-conc-#{@token}", client_limit: 5)
      @company = create(:company, organization: @organization, name: "Form 941-X Concurrency Co #{@token}")
      @actor = create(:user, organization: @organization, company: @company, role: :org_admin, email: "f941x-conc-#{@token}@example.test")
      @thread = create(:client_portal_thread, company: @company, created_by: @actor)
    end
    TenantScope.with_company(@company.id) do
      ModuleSwitch.turn_on!(@company, Form941xCorrection::SWITCH_KEY, actor: @actor, expected_id: nil)
      @correction = Form941x::CorrectionService.new(actor: @actor).create!(
        company: @company,
        attributes: {
          tax_year: 2025,
          quarter: 2,
          process_type: "underreported",
          line_values: { "line_8_ss_wages" => { "corrected" => "1100", "previously_reported" => "1000" } }
        }
      )
      # A portal message reference makes archive_or_destroy! archive instead of delete.
      @doc1 = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean", file_key: "client_documents/test/f941x_conc_#{@token}_1.txt")
      @doc2 = create(:client_document, company: @company, uploaded_by: @actor, scan_status: "clean", file_key: "client_documents/test/f941x_conc_#{@token}_2.txt")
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
      TenantScope.as_system(reason: "Clean Form 941-X concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            Form941xCorrection.where(company_id: @company.id).delete_all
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
          conn.select_one("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid.to_i}")
        end
        return if row && row["wait_event_type"] == "Lock"

        sleep 0.02
      end
    end
  end

  def outcome(thread)
    Timeout.timeout(10) { thread.value }
  end

  def attach(document_id)
    correction = Form941xCorrection.find(@correction.id)
    Form941x::CorrectionService.new(actor: User.find(@actor.id)).attach_evidence!(
      correction: correction,
      field: "external_original",
      lock_version: correction.lock_version,
      client_document_id: document_id,
      external_original_reference: { original_filed_on: "2025-07-31", original_form_variant: "941" }
    )
  end

  it "serializes evidence attach and archive_or_destroy! cleanly in both race orderings" do
    # Ordering 1: the attach holds the canonical locks first, so the archive
    # sees retained evidence and refuses.
    holding1, release1, archiving1 = Array.new(3) { Queue.new }
    attacher1 = worker do
      ModuleSwitch.with_open_locks(@company, [ Form941xCorrection::SWITCH_KEY ]) do
        holding1 << pg_pid
        pop(release1)
        attach(@doc1.id)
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

    expect(outcome(attacher1)).to be_a(Form941xCorrection)
    expect(outcome(archiver1)).to be_a(ClientDocument::RetainedEvidenceError)
    TenantScope.with_company(@company.id) do
      expect(@doc1.reload).to have_attributes(evidence_retained: true, archived_at: nil)
      expect(Form941xCorrection.find(@correction.id).external_original_document_id).to eq(@doc1.id)
    end

    # Ordering 2: the archive holds the company lock first and archives, so
    # the attach rechecks the document and refuses.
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
      attach(@doc2.id)
    rescue Form941x::CorrectionService::ValidationError => e
      e
    end
    wait_for_blocked_pid(pop(attaching2))
    release2 << true

    expect(outcome(archiver2)).to eq(:archived)
    expect(outcome(attacher2)).to be_a(Form941x::CorrectionService::ValidationError)
    TenantScope.with_company(@company.id) do
      expect(@doc2.reload).to have_attributes(evidence_retained: false)
      expect(@doc2.archived?).to be(true)
      expect(Form941xCorrection.find(@correction.id).external_original_document_id).to eq(@doc1.id)
    end
  end
end
