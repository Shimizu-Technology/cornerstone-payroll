# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "PayrollFilingRecord external_original_document_id concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  before do
    suffix = SecureRandom.hex(6)
    @organization = create(:organization, slug: "ext-doc-conc-#{suffix}")
    @company = create(:company, organization: @organization)
    @actor = create(:user, company: @company, organization: @organization, email: "ext-doc-#{suffix}@example.com")
    @document = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: true,
      scan_status: "clean"
    )
    # Attach to a portal message so archive_or_destroy! archives (sets archived_at) rather than deleting.
    @portal_thread = create(:client_portal_thread, company: @company, created_by: @actor)
    @portal_message = create(
      :client_portal_message,
      company: @company,
      client_portal_thread: @portal_thread,
      author: @actor,
      client_document: @document
    )
  end

  after do
    ApplicationRecord.transaction do
      ApplicationRecord.connection.execute("SET LOCAL session_replication_role = replica")
      PayrollFilingRecord.where(company_id: @company.id).delete_all if @company
      ClientPortalMessage.where(id: @portal_message.id).delete_all if @portal_message
      ClientPortalThread.where(id: @portal_thread.id).delete_all if @portal_thread
      ClientDocument.where(id: @document.id).delete_all if @document
      User.where(id: @actor.id).delete_all if @actor
      Company.where(id: @company.id).delete_all if @company
      Organization.where(id: @organization.id).delete_all if @organization
    end
  end

  def wait_for_backend_lock(pid)
    Timeout.timeout(5) do
      loop do
        wait_type = ApplicationRecord.connection.select_value(
          ApplicationRecord.sanitize_sql_array([
            "SELECT wait_event_type FROM pg_stat_activity WHERE pid = ?",
            pid
          ])
        )
        break if wait_type == "Lock"

        sleep 0.01
      end
    end
  end

  def insert_external_original_filing_sql(connection, company_id:, document_id:, confirmation_number:)
    connection.execute(
      ApplicationRecord.sanitize_sql_array([
        <<~SQL,
          INSERT INTO payroll_filing_records (
            company_id, filing_type, tax_year, quarter, agency,
            filing_kind, sequence_number, amendment_track, lineage_preserved,
            external_original_reference, external_original_document_id,
            status, submitted_at, confirmation_number,
            source_fingerprint, source_snapshot, created_at, updated_at
          ) VALUES (
            ?, 'w1', 2026, 3, '',
            'amendment', 1, '', true,
            '{"source":"prior_provider"}', ?,
            'submitted', NOW(), ?,
            ?, '{}', NOW(), NOW()
          )
        SQL
        company_id,
        document_id,
        confirmation_number,
        "a" * 64
      ])
    )
  end

  it "serializes without deadlock when archival locks companies first and fails the waiting filing insert" do
    archival_locked_company = Queue.new
    release_archival = Queue.new
    insert_pid_queue = Queue.new
    archival_result = Queue.new
    insert_result = Queue.new

    doc_for_archival = ClientDocument.find(@document.id)
    allow(doc_for_archival).to receive(:with_lock).and_wrap_original do |orig, *args, &block|
      # ModuleSwitch.with_open_locks has already acquired companies FOR UPDATE;
      # pause BEFORE acquiring client_documents FOR UPDATE so any opposite-order
      # lock acquisition in the filing trigger would deadlock here.
      archival_locked_company << true
      release_archival.pop
      orig.call(*args, &block)
    end

    archival_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        archival_result << doc_for_archival.archive_or_destroy!(actor: @actor)
      rescue StandardError => e
        archival_result << e
      end
    end

    Timeout.timeout(5) { archival_locked_company.pop }

    insert_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        insert_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        insert_external_original_filing_sql(
          conn,
          company_id: @company.id,
          document_id: @document.id,
          confirmation_number: "EXT-RACE-1"
        )
        insert_result << :inserted
      rescue StandardError => e
        insert_result << e
      end
    end

    insert_pid = Timeout.timeout(5) { insert_pid_queue.pop }
    wait_for_backend_lock(insert_pid)

    release_archival << true

    Timeout.timeout(10) { archival_thread.join }
    Timeout.timeout(10) { insert_thread.join }

    expect(archival_result.pop).to eq(:archived)
    expect(@document.reload.archived_at).not_to be_nil

    error = insert_result.pop
    expect(error).to be_a(ActiveRecord::StatementInvalid)
    expect(error.message).to match(/External original evidence document must be active and unarchived/)
    expect(error.message).not_to match(/deadlock/i)
    expect(PayrollFilingRecord.where(company_id: @company.id).count).to eq(0)
  ensure
    archival_thread&.kill if archival_thread&.alive?
    insert_thread&.kill if insert_thread&.alive?
  end

  it "serializes without deadlock when filing insert locks companies and client_documents first and fails waiting archival" do
    insert_locked = Queue.new
    release_insert = Queue.new
    archival_pid_queue = Queue.new
    insert_result = Queue.new
    archival_result = Queue.new

    insert_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        ApplicationRecord.transaction do
          insert_external_original_filing_sql(
            conn,
            company_id: @company.id,
            document_id: @document.id,
            confirmation_number: "EXT-RACE-2"
          )
          insert_locked << true
          release_insert.pop
        end
        insert_result << :committed
      rescue StandardError => e
        insert_result << e
      end
    end

    Timeout.timeout(5) { insert_locked.pop }

    archival_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        archival_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        doc = ClientDocument.find(@document.id)
        archival_result << doc.archive_or_destroy!(actor: @actor)
      rescue StandardError => e
        archival_result << e
      end
    end

    archival_pid = Timeout.timeout(5) { archival_pid_queue.pop }
    wait_for_backend_lock(archival_pid)

    release_insert << true

    Timeout.timeout(10) { insert_thread.join }
    Timeout.timeout(10) { archival_thread.join }

    expect(insert_result.pop).to eq(:committed)

    error = archival_result.pop
    expect(error).to be_a(ClientDocument::RetainedEvidenceError)
    expect(error.message).to match(/retained compliance evidence/)
    expect(@document.reload.archived_at).to be_nil
    expect(PayrollFilingRecord.where(company_id: @company.id, external_original_document_id: @document.id).count).to eq(1)
  ensure
    insert_thread&.kill if insert_thread&.alive?
    archival_thread&.kill if archival_thread&.alive?
  end
end
