# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "PayrollFilingRecord external_original_document_id and lineage concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:barrier_gate_class) do
    Class.new do
      def initialize
        @mutex = Mutex.new
        @cv = ConditionVariable.new
        @released = false
        @aborted = false
      end

      def wait(timeout: 10)
        @mutex.synchronize do
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          until @released || @aborted
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise Timeout::Error, "BarrierGate timed out" if remaining <= 0

            @cv.wait(@mutex, remaining)
          end
          raise "BarrierGate aborted" if @aborted && !@released
        end
      end

      def release!
        @mutex.synchronize do
          @released = true
          @cv.broadcast
        end
      end

      def abort!
        @mutex.synchronize do
          @aborted = true
          @cv.broadcast
        end
      end
    end
  end

  def new_barrier_gate
    barrier_gate_class.new
  end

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
      if @company
        AuditLog.where(company_id: @company.id).delete_all
        PortalDocumentReadReceipt.where(
          client_document_id: ClientDocument.where(company_id: @company.id).select(:id)
        ).delete_all
        PayrollFilingEvent.where(company_id: @company.id).delete_all
        PayrollFilingRecord.where(company_id: @company.id).delete_all
        CompanyModuleSwitch.where(company_id: @company.id).delete_all
        QuarterlyComplianceTask.where(
          quarterly_compliance_packet_id: QuarterlyCompliancePacket.where(company_id: @company.id).select(:id)
        ).delete_all
        QuarterlyCompliancePacket.where(company_id: @company.id).delete_all
        PortalMessageAttachment.where(company_id: @company.id).delete_all
      end
      ClientPortalMessage.where(id: @portal_message.id).delete_all if @portal_message
      ClientPortalThread.where(id: @portal_thread.id).delete_all if @portal_thread
      ClientDocument.where(company_id: @company.id).delete_all if @company
      CompanyAssignment.where(user_id: @actor.id).delete_all if @actor
      User.where(id: @actor.id).delete_all if @actor
      Company.where(id: @company.id).delete_all if @company
      if @organization
        FinanceBook.where(organization_id: @organization.id).delete_all
        Organization.where(id: @organization.id).delete_all
      end
    end
  end

  def stop_worker_threads!(threads, gates: [])
    Array(gates).compact.each(&:abort!)
    Array(threads).compact.each do |thread|
      next unless thread.alive?

      thread.join(5)
      if thread.alive?
        thread.kill
        thread.join(5)
      end
      raise "Worker thread failed to exit before DB cleanup" if thread.alive?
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

  def insert_external_original_filing_sql(connection, company_id:, document_id:, confirmation_number:, quarter: 3)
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
            ?, 'w1', 2026, ?, '',
            'amendment', 1, '', true,
            '{"provider_label":"Prior Provider","confirmation_number":"PRIOR-W1","original_filed_on":"2026-07-15"}', ?,
            'submitted', NOW(), ?,
            ?, '{}', NOW(), NOW()
          )
        SQL
        company_id,
        quarter,
        document_id,
        confirmation_number,
        "a" * 64
      ])
    )
  end

  def insert_amendment_for_parent_sql(connection, company_id:, parent_id:, quarter:, confirmation_number:)
    connection.execute(
      ApplicationRecord.sanitize_sql_array([
        <<~SQL,
          INSERT INTO payroll_filing_records (
            company_id, filing_type, tax_year, quarter, agency,
            filing_kind, sequence_number, amendment_track, lineage_preserved,
            supersedes_filing_record_id, effective_baseline_filing_record_id,
            status, submitted_at, confirmation_number,
            source_fingerprint, source_snapshot, created_at, updated_at
          ) VALUES (
            ?, 'w1', 2026, ?, '',
            'amendment', 1, '', true,
            ?, ?,
            'submitted', NOW(), ?,
            ?, '{}', NOW(), NOW()
          )
        SQL
        company_id,
        quarter,
        parent_id,
        parent_id,
        confirmation_number,
        "b" * 64
      ])
    )
  end

  def waiting_lock_types(pid)
    ApplicationRecord.connection.select_values(
      ApplicationRecord.sanitize_sql_array([ "SELECT locktype FROM pg_locks WHERE pid = ? AND NOT granted", pid ])
    )
  end

  def blocking_pids(pid)
    ApplicationRecord.connection.select_values(
      ApplicationRecord.sanitize_sql_array([ "SELECT unnest(pg_blocking_pids(?))", pid ])
    ).map(&:to_i)
  end

  def client_document_lock_count(pid)
    ApplicationRecord.connection.select_value(
      ApplicationRecord.sanitize_sql_array([
        "SELECT count(*) FROM pg_locks WHERE pid = ? AND relation = 'client_documents'::regclass",
        pid
      ])
    ).to_i
  end

  def advisory_lock_count(pid)
    ApplicationRecord.connection.select_value(
      ApplicationRecord.sanitize_sql_array([ "SELECT count(*) FROM pg_locks WHERE pid = ? AND locktype = 'advisory'", pid ])
    ).to_i
  end

  def insert_evidence_event_sql(connection, record_id:, document_id:, reference_number:)
    connection.execute(
      ApplicationRecord.sanitize_sql_array([
        <<~SQL,
          INSERT INTO payroll_filing_events (
            payroll_filing_record_id, company_id, recorded_by_id, evidence_document_id,
            event_type, from_status, to_status, occurred_at,
            reference_number, preparer_name, source_fingerprint, source_snapshot,
            idempotency_key, created_at, updated_at
          ) VALUES (
            ?, ?, ?, ?,
            'submitted', NULL, 'submitted', ?,
            ?, 'Dana Accountant', ?, '{}',
            ?, NOW(), NOW()
          )
        SQL
        record_id,
        @company.id,
        @actor.id,
        document_id,
        1.hour.ago,
        reference_number,
        "a" * 64,
        SecureRandom.uuid
      ])
    )
  end

  it "serializes without deadlock when archival locks companies first and fails the waiting filing insert" do
    archival_locked_company = new_barrier_gate
    release_archival = new_barrier_gate
    insert_pid_queue = Queue.new
    archival_result = Queue.new
    insert_result = Queue.new

    doc_for_archival = ClientDocument.find(@document.id)
    allow(doc_for_archival).to receive(:hard_retained_evidence?).and_wrap_original do |orig, *args, &block|
      # ModuleSwitch.with_open_locks holds companies FOR NO KEY UPDATE and
      # with_lock holds client_documents FOR UPDATE; pause before archiving so
      # the concurrent filing insert acquires companies FOR KEY SHARE cleanly
      # and blocks on client_documents FOR SHARE without deadlocking.
      archival_locked_company.release!
      release_archival.wait
      orig.call(*args, &block)
    end

    archival_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        archival_result << doc_for_archival.archive_or_destroy!(actor: @actor)
      rescue StandardError => e
        archival_result << e
      end
    end

    archival_locked_company.wait(timeout: 5)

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

    release_archival.release!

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
    stop_worker_threads!([ archival_thread, insert_thread ], gates: [ archival_locked_company, release_archival ])
  end

  it "serializes without deadlock when filing insert locks companies and client_documents first and fails waiting archival" do
    insert_locked = new_barrier_gate
    release_insert = new_barrier_gate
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
          insert_locked.release!
          release_insert.wait
        end
        insert_result << :committed
      rescue StandardError => e
        insert_result << e
      end
    end

    insert_locked.wait(timeout: 5)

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

    release_insert.release!

    Timeout.timeout(10) { insert_thread.join }
    Timeout.timeout(10) { archival_thread.join }

    expect(insert_result.pop).to eq(:committed)

    error = archival_result.pop
    expect(error).to be_a(ClientDocument::RetainedEvidenceError)
    expect(error.message).to match(/retained compliance evidence/)
    expect(@document.reload.archived_at).to be_nil
    expect(PayrollFilingRecord.where(company_id: @company.id, external_original_document_id: @document.id).count).to eq(1)
  ensure
    stop_worker_threads!([ insert_thread, archival_thread ], gates: [ insert_locked, release_insert ])
  end

  it "serializes concurrent amendment insert with unpreserved parent identity mutation when amendment locks parent first" do
    parent = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: false,
      status: "accepted",
      submitted_at: 2.hours.ago,
      resolved_at: 1.hour.ago,
      confirmation_number: "ORIG-RACE-1",
      source_fingerprint: "a" * 64
    )

    amendment_locked = new_barrier_gate
    release_amendment = new_barrier_gate
    update_pid_queue = Queue.new
    amendment_result = Queue.new
    update_result = Queue.new

    amendment_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        ApplicationRecord.transaction do
          insert_amendment_for_parent_sql(
            conn,
            company_id: @company.id,
            parent_id: parent.id,
            quarter: 3,
            confirmation_number: "AMEND-RACE-1"
          )
          amendment_locked.release!
          release_amendment.wait
        end
        amendment_result << :committed
      rescue StandardError => e
        amendment_result << e
      end
    end

    amendment_locked.wait(timeout: 5)

    update_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        update_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.execute(
          ApplicationRecord.sanitize_sql_array([
            "UPDATE payroll_filing_records SET quarter = 4 WHERE id = ?",
            parent.id
          ])
        )
        update_result << :updated
      rescue StandardError => e
        update_result << e
      end
    end

    update_pid = Timeout.timeout(5) { update_pid_queue.pop }
    wait_for_backend_lock(update_pid)

    release_amendment.release!

    Timeout.timeout(10) { amendment_thread.join }
    Timeout.timeout(10) { update_thread.join }

    expect(amendment_result.pop).to eq(:committed)

    error = update_result.pop
    expect(error).to be_a(ActiveRecord::StatementInvalid)
    expect(error.cause).to be_a(PG::CheckViolation)
    expect(error.message).to match(/Filing record identity cannot change once referenced by a replacement or amendment/)
    expect(parent.reload.quarter).to eq(3)
  ensure
    stop_worker_threads!([ amendment_thread, update_thread ], gates: [ amendment_locked, release_amendment ])
  end

  it "serializes concurrent amendment insert with unpreserved parent identity mutation when parent update locks parent first" do
    parent = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: false,
      status: "accepted",
      submitted_at: 2.hours.ago,
      resolved_at: 1.hour.ago,
      confirmation_number: "ORIG-RACE-2",
      source_fingerprint: "a" * 64
    )

    update_locked = new_barrier_gate
    release_update = new_barrier_gate
    amendment_pid_queue = Queue.new
    update_result = Queue.new
    amendment_result = Queue.new

    update_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        ApplicationRecord.transaction do
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "UPDATE payroll_filing_records SET quarter = 4 WHERE id = ?",
              parent.id
            ])
          )
          update_locked.release!
          release_update.wait
        end
        update_result << :committed
      rescue StandardError => e
        update_result << e
      end
    end

    update_locked.wait(timeout: 5)

    amendment_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        amendment_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        insert_amendment_for_parent_sql(
          conn,
          company_id: @company.id,
          parent_id: parent.id,
          quarter: 3,
          confirmation_number: "AMEND-RACE-2"
        )
        amendment_result << :inserted
      rescue StandardError => e
        amendment_result << e
      end
    end

    amendment_pid = Timeout.timeout(5) { amendment_pid_queue.pop }
    wait_for_backend_lock(amendment_pid)

    release_update.release!

    Timeout.timeout(10) { update_thread.join }
    Timeout.timeout(10) { amendment_thread.join }

    expect(update_result.pop).to eq(:committed)
    expect(parent.reload.quarter).to eq(4)

    error = amendment_result.pop
    expect(error).to be_a(ActiveRecord::StatementInvalid)
    expect(error.cause).to be_a(PG::CheckViolation)
    expect(error.message).to match(/Amendment must supersede a filing record for the same filing period and type/)
    expect(PayrollFilingRecord.where(company_id: @company.id, filing_kind: "amendment").count).to eq(0)
  ensure
    stop_worker_threads!([ update_thread, amendment_thread ], gates: [ update_locked, release_update ])
  end

  it "serializes concurrent sibling replacement deletions so a superseded predecessor cannot be stranded" do
    attempt_1 = nil
    attempt_2 = nil
    attempt_3 = nil

    ApplicationRecord.transaction do
      attempt_1 = PayrollFilingRecord.create!(
        company: @company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        agency: "",
        filing_kind: "original",
        sequence_number: 1,
        lineage_preserved: true,
        status: "rejected",
        submitted_at: 3.hours.ago,
        resolved_at: 2.hours.ago,
        superseded_at: 2.hours.ago,
        confirmation_number: "ORIG-SIB-1",
        source_fingerprint: "a" * 64
      )
      attempt_2 = PayrollFilingRecord.create!(
        company: @company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        agency: "",
        filing_kind: "original",
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record_id: attempt_1.id,
        status: "rejected",
        submitted_at: 2.hours.ago,
        resolved_at: 1.hour.ago,
        confirmation_number: "ORIG-SIB-2",
        source_fingerprint: "b" * 64
      )
      attempt_3 = PayrollFilingRecord.create!(
        company: @company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        agency: "",
        filing_kind: "original",
        sequence_number: 3,
        lineage_preserved: true,
        supersedes_filing_record_id: attempt_1.id,
        status: "submitted",
        submitted_at: 30.minutes.ago,
        confirmation_number: "ORIG-SIB-3",
        source_fingerprint: "c" * 64
      )
    end

    tx1_deleted = new_barrier_gate
    tx2_deleted = new_barrier_gate
    tx1_locked = new_barrier_gate
    release_tx1 = new_barrier_gate
    tx2_pid_queue = Queue.new
    tx1_result = Queue.new
    tx2_result = Queue.new

    tx1_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        ApplicationRecord.transaction do
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "DELETE FROM payroll_filing_records WHERE id = ?",
              attempt_2.id
            ])
          )
          tx1_deleted.release!
          tx2_deleted.wait
          # Fire the deferred delete constraint trigger while TX 1 is still open so it
          # acquires the predecessor's advisory xact lock before TX 2 enters COMMIT.
          conn.execute("SET CONSTRAINTS payroll_filing_records_supersession_replacement_delete IMMEDIATE")
          tx1_locked.release!
          release_tx1.wait
        end
        tx1_result << :committed
      rescue StandardError => e
        tx1_result << e
      end
    end

    tx2_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        ApplicationRecord.transaction do
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "DELETE FROM payroll_filing_records WHERE id = ?",
              attempt_3.id
            ])
          )
          tx2_deleted.release!
          tx1_deleted.wait
          tx1_locked.wait
          tx2_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        end
        tx2_result << :committed
      rescue StandardError => e
        tx2_result << e
      end
    end

    tx2_pid = Timeout.timeout(5) { tx2_pid_queue.pop }
    wait_for_backend_lock(tx2_pid)

    release_tx1.release!

    Timeout.timeout(10) { tx1_thread.join }
    Timeout.timeout(10) { tx2_thread.join }

    outcomes = [ tx1_result.pop, tx2_result.pop ]
    committed = outcomes.select { |outcome| outcome == :committed }
    errors = outcomes.select { |outcome| outcome.is_a?(StandardError) }

    expect(committed).to eq([ :committed ])
    expect(errors.length).to eq(1)
    expect(errors.first).to be_a(ActiveRecord::StatementInvalid)
    expect(errors.first.cause).to be_a(PG::CheckViolation)
    expect(errors.first.message).to match(/Cannot delete the sole replacement for a superseded filing record/)

    expect(attempt_1.reload.superseded_at).not_to be_nil
    surviving_ids = PayrollFilingRecord.where(
      company_id: @company.id,
      supersedes_filing_record_id: attempt_1.id
    ).pluck(:id)
    expect(surviving_ids).to eq([ attempt_3.id ])
  ensure
    stop_worker_threads!(
      [ tx1_thread, tx2_thread ],
      gates: [ tx1_deleted, tx2_deleted, tx1_locked, release_tx1 ]
    )
  end

  it "prevents REPEATABLE READ concurrent SQL forks against a rejected amendment via idx_payroll_filings_unique_amendment_parent" do
    original = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: "accepted",
      submitted_at: 4.hours.ago,
      resolved_at: 3.hours.ago,
      confirmation_number: "ORIG-RR-A",
      source_fingerprint: "a" * 64
    )
    amend_1 = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: original,
      effective_baseline_filing_record: original,
      status: "accepted",
      submitted_at: 2.hours.ago,
      resolved_at: 1.hour.ago,
      confirmation_number: "AMEND-RR-1-ACC",
      source_fingerprint: "a" * 64
    )

    t2_snapshot_ready = new_barrier_gate
    t1_committed = new_barrier_gate
    t1_result = Queue.new
    t2_result = Queue.new

    t2_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.transaction(isolation: :repeatable_read) do
          # Pin T2's REPEATABLE READ snapshot BEFORE T1 inserts Rejected B (seq 2).
          conn.select_value("SELECT 1")
          t2_snapshot_ready.release!
          t1_committed.wait

          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              <<~SQL,
                INSERT INTO payroll_filing_records (
                  company_id, filing_type, tax_year, quarter, agency,
                  filing_kind, sequence_number, amendment_track, lineage_preserved,
                  supersedes_filing_record_id, effective_baseline_filing_record_id,
                  status, submitted_at, confirmation_number,
                  source_fingerprint, source_snapshot, created_at, updated_at
                ) VALUES (
                  ?, 'w1', 2026, 3, '',
                  'amendment', 3, '', true,
                  ?, ?,
                  'submitted', NOW(), 'AMEND-RR-FORK',
                  ?, '{}', NOW(), NOW()
                )
              SQL
              @company.id,
              amend_1.id,
              amend_1.id,
              "c" * 64
            ])
          )
        end
        t2_result << :committed
      rescue StandardError => e
        t2_result << e
      end
    end

    t2_snapshot_ready.wait(timeout: 5)

    t1_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.transaction do
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              <<~SQL,
                INSERT INTO payroll_filing_records (
                  company_id, filing_type, tax_year, quarter, agency,
                  filing_kind, sequence_number, amendment_track, lineage_preserved,
                  supersedes_filing_record_id, effective_baseline_filing_record_id,
                  status, submitted_at, resolved_at, confirmation_number,
                  source_fingerprint, source_snapshot, created_at, updated_at
                ) VALUES (
                  ?, 'w1', 2026, 3, '',
                  'amendment', 2, '', true,
                  ?, ?,
                  'rejected', NOW(), NOW(), 'AMEND-RR-B-REJ',
                  ?, '{}', NOW(), NOW()
                )
              SQL
              @company.id,
              amend_1.id,
              amend_1.id,
              "b" * 64
            ])
          )
        end
        t1_result << :committed
      rescue StandardError => e
        t1_result << e
      ensure
        t1_committed.release!
      end
    end

    Timeout.timeout(10) { t1_thread.join }
    Timeout.timeout(10) { t2_thread.join }

    expect(t1_result.pop).to eq(:committed)

    t2_outcome = t2_result.pop
    expect(t2_outcome).to be_a(ActiveRecord::RecordNotUnique)
    expect(t2_outcome.message).to match(/idx_payroll_filings_unique_amendment_parent/)

    amendments = PayrollFilingRecord.where(company_id: @company.id, filing_kind: "amendment").order(:sequence_number)
    expect(amendments.pluck(:sequence_number, :status, :confirmation_number)).to eq([
      [ 1, "accepted", "AMEND-RR-1-ACC" ],
      [ 2, "rejected", "AMEND-RR-B-REJ" ]
    ])
  ensure
    stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t2_snapshot_ready, t1_committed ])
  end

  it "serializes direct outcome UPDATE followed by append without deadlock against a concurrent amendment INSERT" do
    original = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: "accepted",
      submitted_at: 4.hours.ago,
      resolved_at: 3.hours.ago,
      confirmation_number: "ORIG-DL-A",
      source_fingerprint: "a" * 64
    )
    amend_b = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: original,
      effective_baseline_filing_record: original,
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "AMEND-DL-B",
      source_fingerprint: "b" * 64
    )

    t1_updated_b = new_barrier_gate
    t2_waiting_on_b = new_barrier_gate
    t2_pid_queue = Queue.new
    t1_result = Queue.new
    t2_result = Queue.new

    t1_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.transaction do
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "UPDATE payroll_filing_records SET status = 'accepted', resolved_at = NOW() WHERE id = ?",
              amend_b.id
            ])
          )
          t1_updated_b.release!
          t2_waiting_on_b.wait

          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              <<~SQL,
                INSERT INTO payroll_filing_records (
                  company_id, filing_type, tax_year, quarter, agency,
                  filing_kind, sequence_number, amendment_track, lineage_preserved,
                  supersedes_filing_record_id, effective_baseline_filing_record_id,
                  status, submitted_at, confirmation_number,
                  source_fingerprint, source_snapshot, created_at, updated_at
                ) VALUES (
                  ?, 'w1', 2026, 3, '',
                  'amendment', 2, '', true,
                  ?, ?,
                  'submitted', NOW(), 'AMEND-DL-C',
                  ?, '{}', NOW(), NOW()
                )
              SQL
              @company.id,
              amend_b.id,
              amend_b.id,
              "c" * 64
            ])
          )
        end
        t1_result << :committed
      rescue StandardError => e
        t1_result << e
      end
    end

    t1_updated_b.wait(timeout: 5)

    t2_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        t2_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.execute(
          ApplicationRecord.sanitize_sql_array([
            <<~SQL,
              INSERT INTO payroll_filing_records (
                company_id, filing_type, tax_year, quarter, agency,
                filing_kind, sequence_number, amendment_track, lineage_preserved,
                supersedes_filing_record_id, effective_baseline_filing_record_id,
                status, submitted_at, confirmation_number,
                source_fingerprint, source_snapshot, created_at, updated_at
              ) VALUES (
                ?, 'w1', 2026, 3, '',
                'amendment', 2, '', true,
                ?, ?,
                'submitted', NOW(), 'AMEND-DL-D',
                ?, '{}', NOW(), NOW()
              )
            SQL
            @company.id,
            amend_b.id,
            amend_b.id,
            "d" * 64
          ])
        )
        t2_result << :committed
      rescue StandardError => e
        t2_result << e
      end
    end

    t2_pid = Timeout.timeout(5) { t2_pid_queue.pop }
    wait_for_backend_lock(t2_pid)
    t2_waiting_on_b.release!

    Timeout.timeout(10) { t1_thread.join }
    Timeout.timeout(10) { t2_thread.join }

    expect(t1_result.pop).to eq(:committed)

    t2_outcome = t2_result.pop
    expect(t2_outcome).to be_a(ActiveRecord::StatementInvalid)
    expect(t2_outcome.message).not_to match(/deadlock/i)
    expect(t2_outcome.message).to match(/Amendment must supersede the latest amendment in the chain|idx_payroll_filings_unique_amendment_parent/)

    amendments = PayrollFilingRecord.where(company_id: @company.id, filing_kind: "amendment").order(:sequence_number)
    expect(amendments.pluck(:sequence_number, :status, :confirmation_number)).to eq([
      [ 1, "accepted", "AMEND-DL-B" ],
      [ 2, "submitted", "AMEND-DL-C" ]
    ])
  ensure
    stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t1_updated_b, t2_waiting_on_b ])
  end

  it "prevents REPEATABLE READ concurrent duplicate parentless external-original roots across distinct and equal sequences" do
    [
      { quarter: 3, t2_sequence: 2, expected_error: ActiveRecord::StatementInvalid, expected_message: /First amendment in a chain must use sequence_number 1/ },
      { quarter: 4, t2_sequence: 1, expected_error: ActiveRecord::RecordNotUnique, expected_message: /idx_payroll_filings_unique_external_root_quarterly|idx_payroll_filings_sequence_quarterly/ }
    ].each do |scenario|
      t2_snapshot_ready = new_barrier_gate
      t1_committed = new_barrier_gate
      t1_result = Queue.new
      t2_result = Queue.new

      t2_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.transaction(isolation: :repeatable_read) do
            # Pin T2's REPEATABLE READ snapshot BEFORE T1 inserts the rejected parentless root.
            conn.select_value("SELECT 1")
            t2_snapshot_ready.release!
            t1_committed.wait

            conn.execute(
              ApplicationRecord.sanitize_sql_array([
                <<~SQL,
                  INSERT INTO payroll_filing_records (
                    company_id, filing_type, tax_year, quarter, agency,
                    filing_kind, sequence_number, amendment_track, lineage_preserved,
                    external_original_reference,
                    status, submitted_at, resolved_at, confirmation_number,
                    source_fingerprint, source_snapshot, created_at, updated_at
                  ) VALUES (
                    ?, 'w1', 2026, ?, '',
                    'amendment', ?, '', true,
                    '{"provider_label":"Prior Provider","confirmation_number":"PRIOR-RR-EXT","original_filed_on":"2026-07-15"}',
                    'rejected', NOW(), NOW(), 'EXT-RR-T2',
                    ?, '{}', NOW(), NOW()
                  )
                SQL
                @company.id,
                scenario[:quarter],
                scenario[:t2_sequence],
                "d" * 64
              ])
            )
          end
          t2_result << :committed
        rescue StandardError => e
          t2_result << e
        end
      end

      t2_snapshot_ready.wait(timeout: 5)

      t1_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.transaction do
            conn.execute(
              ApplicationRecord.sanitize_sql_array([
                <<~SQL,
                  INSERT INTO payroll_filing_records (
                    company_id, filing_type, tax_year, quarter, agency,
                    filing_kind, sequence_number, amendment_track, lineage_preserved,
                    external_original_reference,
                    status, submitted_at, resolved_at, confirmation_number,
                    source_fingerprint, source_snapshot, created_at, updated_at
                  ) VALUES (
                    ?, 'w1', 2026, ?, '',
                    'amendment', 1, '', true,
                    '{"provider_label":"Prior Provider","confirmation_number":"PRIOR-RR-EXT","original_filed_on":"2026-07-15"}',
                    'rejected', NOW(), NOW(), 'EXT-RR-T1',
                    ?, '{}', NOW(), NOW()
                  )
                SQL
                @company.id,
                scenario[:quarter],
                "b" * 64
              ])
            )
          end
          t1_result << :committed
        rescue StandardError => e
          t1_result << e
        ensure
          t1_committed.release!
        end
      end

      Timeout.timeout(10) { t1_thread.join }
      Timeout.timeout(10) { t2_thread.join }

      expect(t1_result.pop).to eq(:committed)

      t2_outcome = t2_result.pop
      expect(t2_outcome).to be_a(scenario[:expected_error])
      expect(t2_outcome.message).to match(scenario[:expected_message])

      roots = PayrollFilingRecord.where(
        company_id: @company.id,
        filing_type: "w1",
        tax_year: 2026,
        quarter: scenario[:quarter],
        filing_kind: "amendment"
      ).order(:sequence_number)
      expect(roots.pluck(:sequence_number, :confirmation_number)).to eq([ [ 1, "EXT-RR-T1" ] ])
    ensure
      stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t2_snapshot_ready, t1_committed ])
    end
  end

  # Writers that both insert an amendment and update its external document take
  # the company advisory lock (via the INSERT) before upgrading the document lock,
  # matching protect_payroll_filing_records_lineage()'s advisory -> document order.
  it "serializes external-document amendment INSERT followed by client_documents UPDATE without deadlock against a concurrent amendment INSERT" do
    t1_inserted = new_barrier_gate
    t2_waiting_on_chain = new_barrier_gate
    t2_pid_queue = Queue.new
    t1_result = Queue.new
    t2_result = Queue.new

    t1_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.transaction do
          insert_external_original_filing_sql(
            conn,
            company_id: @company.id,
            document_id: @document.id,
            confirmation_number: "EXT-DOC-DL-1"
          )
          t1_inserted.release!
          t2_waiting_on_chain.wait

          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "UPDATE client_documents SET evidence_retained = true WHERE id = ?",
              @document.id
            ])
          )
        end
        t1_result << :committed
      rescue StandardError => e
        t1_result << e
      end
    end

    t1_inserted.wait(timeout: 5)

    t2_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        t2_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        insert_external_original_filing_sql(
          conn,
          company_id: @company.id,
          document_id: @document.id,
          confirmation_number: "EXT-DOC-DL-2"
        )
        t2_result << :committed
      rescue StandardError => e
        t2_result << e
      end
    end

    t2_pid = Timeout.timeout(5) { t2_pid_queue.pop }
    wait_for_backend_lock(t2_pid)
    expect(
      ApplicationRecord.connection.select_values(
        ApplicationRecord.sanitize_sql_array([ "SELECT locktype FROM pg_locks WHERE pid = ? AND NOT granted", t2_pid ])
      )
    ).to eq([ "advisory" ])
    t2_waiting_on_chain.release!

    Timeout.timeout(10) { t1_thread.join }
    Timeout.timeout(10) { t2_thread.join }

    expect(t1_result.pop).to eq(:committed)
    expect(@document.reload.evidence_retained).to be(true)

    t2_outcome = t2_result.pop
    expect(t2_outcome).to be_a(ActiveRecord::StatementInvalid)
    expect(t2_outcome.message).not_to match(/deadlock/i)
    expect(t2_outcome.message).to match(/Amendment must supersede the latest amendment in the chain|idx_payroll_filings_unique_external_root_quarterly/)

    amendments = PayrollFilingRecord.where(company_id: @company.id, filing_kind: "amendment").order(:sequence_number)
    expect(amendments.pluck(:sequence_number, :confirmation_number, :external_original_document_id)).to eq([
      [ 1, "EXT-DOC-DL-1", @document.id ]
    ])
  ensure
    stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t1_inserted, t2_waiting_on_chain ])
  end

  it "prevents REPEATABLE READ mixed-origin forks between a parentless external root and an in-app-original first amendment" do
    # The external root is refused outright beside the in-app original, so the
    # in-app chain keeps its own sequence rules and no mixed-origin row lands.
    [
      { quarter: 3, t2_sequence: 1, expected_error: nil, expected_amendments: [ [ 1, "INAPP-MIXED-T2" ] ] },
      { quarter: 4, t2_sequence: 2, expected_error: ActiveRecord::StatementInvalid, expected_message: /First amendment in a chain must use sequence_number 1/, expected_amendments: [] }
    ].each do |scenario|
      original = PayrollFilingRecord.create!(
        company: @company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: scenario[:quarter],
        agency: "",
        filing_kind: "original",
        sequence_number: 1,
        lineage_preserved: true,
        status: "accepted",
        submitted_at: 3.hours.ago,
        resolved_at: 2.hours.ago,
        confirmation_number: "ORIG-MIXED-Q#{scenario[:quarter]}",
        source_fingerprint: "a" * 64
      )

      t2_snapshot_ready = new_barrier_gate
      t1_committed = new_barrier_gate
      t1_result = Queue.new
      t2_result = Queue.new

      t2_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.transaction(isolation: :repeatable_read) do
            # Pin T2's REPEATABLE READ snapshot while only the accepted in-app original exists.
            conn.select_value("SELECT 1")
            t2_snapshot_ready.release!
            t1_committed.wait

            conn.execute(
              ApplicationRecord.sanitize_sql_array([
                <<~SQL,
                  INSERT INTO payroll_filing_records (
                    company_id, filing_type, tax_year, quarter, agency,
                    filing_kind, sequence_number, amendment_track, lineage_preserved,
                    supersedes_filing_record_id, effective_baseline_filing_record_id,
                    status, submitted_at, confirmation_number,
                    source_fingerprint, source_snapshot, created_at, updated_at
                  ) VALUES (
                    ?, 'w1', 2026, ?, '',
                    'amendment', ?, '', true,
                    ?, ?,
                    'submitted', NOW(), 'INAPP-MIXED-T2',
                    ?, '{}', NOW(), NOW()
                  )
                SQL
                @company.id,
                scenario[:quarter],
                scenario[:t2_sequence],
                original.id,
                original.id,
                "d" * 64
              ])
            )
          end
          t2_result << :committed
        rescue StandardError => e
          t2_result << e
        end
      end

      t2_snapshot_ready.wait(timeout: 5)

      t1_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.transaction do
            conn.execute(
              ApplicationRecord.sanitize_sql_array([
                <<~SQL,
                  INSERT INTO payroll_filing_records (
                    company_id, filing_type, tax_year, quarter, agency,
                    filing_kind, sequence_number, amendment_track, lineage_preserved,
                    external_original_reference,
                    status, submitted_at, resolved_at, confirmation_number,
                    source_fingerprint, source_snapshot, created_at, updated_at
                  ) VALUES (
                    ?, 'w1', 2026, ?, '',
                    'amendment', 1, '', true,
                    '{"provider_label":"Prior Provider","confirmation_number":"PRIOR-MIXED-EXT","original_filed_on":"2026-07-15"}',
                    'rejected', NOW(), NOW(), 'EXT-MIXED-T1',
                    ?, '{}', NOW(), NOW()
                  )
                SQL
                @company.id,
                scenario[:quarter],
                "b" * 64
              ])
            )
          end
          t1_result << :committed
        rescue StandardError => e
          t1_result << e
        ensure
          t1_committed.release!
        end
      end

      Timeout.timeout(10) { t1_thread.join }
      Timeout.timeout(10) { t2_thread.join }

      t1_outcome = t1_result.pop
      expect(t1_outcome).to be_a(ActiveRecord::StatementInvalid)
      expect(t1_outcome.message).to match(/External original references are only allowed when no in-app original exists for this filing/)

      t2_outcome = t2_result.pop
      if scenario[:expected_error]
        expect(t2_outcome).to be_a(scenario[:expected_error])
        expect(t2_outcome.message).to match(scenario[:expected_message])
      else
        expect(t2_outcome).to eq(:committed)
      end

      amendments = PayrollFilingRecord.where(
        company_id: @company.id,
        filing_type: "w1",
        tax_year: 2026,
        quarter: scenario[:quarter],
        filing_kind: "amendment"
      ).order(:sequence_number)
      expect(amendments.pluck(:sequence_number, :confirmation_number)).to eq(scenario[:expected_amendments])
    ensure
      stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t2_snapshot_ready, t1_committed ])
    end
  end

  it "serializes a cross-quarter raw SQL external-document INSERT + client_documents UPDATE without deadlock against PayrollFilingEvidenceRecorder" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    receipt_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )

    t1_locked_doc = new_barrier_gate
    t2_waiting_on_doc = new_barrier_gate
    t1_pid_queue = Queue.new
    t2_pid_queue = Queue.new
    t1_result = Queue.new
    t2_result = Queue.new

    # Canonical raw order: the Q3 INSERT takes advisory(company) and
    # @document FOR SHARE in its trigger, then the same transaction upgrades
    # @document. The Q4 recorder waits on advisory(company) holding no
    # client_documents lock, so the upgrade never waits on it.
    t1_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        t1_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          # Trigger takes companies FOR KEY SHARE, which is compatible with
          # ModuleSwitch.with_open_locks's companies FOR NO KEY UPDATE.
          insert_external_original_filing_sql(
            conn,
            company_id: @company.id,
            document_id: @document.id,
            confirmation_number: "EXT-RAW-NO-DL-Q3"
          )
          t1_locked_doc.release!
          t2_waiting_on_doc.wait

          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "UPDATE client_documents SET evidence_retained = true WHERE id = ?",
              @document.id
            ])
          )
        end
        t1_result << :committed
      rescue StandardError => e
        t1_result << e
      end
    end

    t1_locked_doc.wait(timeout: 5)

    t2_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        t2_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        event = PayrollFilingEvidenceRecorder.new(
          company: @company,
          actor: @actor,
          evidence_document: receipt_doc,
          attributes: {
            filing_type: "w1",
            tax_year: 2026,
            quarter: 4,
            filing_kind: "amendment",
            event_type: "submitted",
            occurred_at: Time.current.iso8601,
            reference_number: "EXT-REC-NO-DL-Q4",
            preparer_name: "Dana Accountant",
            notes: "Corrected Q4 withholding",
            idempotency_key: SecureRandom.uuid,
            external_original_document_id: @document.id,
            external_original_reference: {
              "provider_label" => "Prior Provider",
              "confirmation_number" => "PRIOR-W1-Q4",
              "original_filed_on" => "2026-10-15"
            }
          }
        ).call
        t2_result << event
      rescue StandardError => e
        t2_result << e
      end
    end

    t1_pid = Timeout.timeout(5) { t1_pid_queue.pop }
    t2_pid = Timeout.timeout(5) { t2_pid_queue.pop }
    wait_for_backend_lock(t2_pid)
    expect(waiting_lock_types(t2_pid)).to eq([ "advisory" ])
    expect(blocking_pids(t2_pid)).to eq([ t1_pid ])
    expect(client_document_lock_count(t2_pid)).to eq(0)
    t2_waiting_on_doc.release!

    Timeout.timeout(10) { t1_thread.join }
    Timeout.timeout(10) { t2_thread.join }

    expect(t1_result.pop).to eq(:committed)

    t2_outcome = t2_result.pop
    expect(t2_outcome).to be_a(PayrollFilingEvent)
    expect(t2_outcome.payroll_filing_record.confirmation_number).to eq("EXT-REC-NO-DL-Q4")

    amendments = PayrollFilingRecord.where(company_id: @company.id, filing_kind: "amendment").order(:quarter)
    expect(amendments.pluck(:quarter, :confirmation_number, :external_original_document_id)).to eq([
      [ 3, "EXT-RAW-NO-DL-Q3", @document.id ],
      [ 4, "EXT-REC-NO-DL-Q4", @document.id ]
    ])
  ensure
    stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t1_locked_doc, t2_waiting_on_doc ])
  end

  it "serializes shared amendment head and shared document race without deadlock between raw SQL INSERT + document UPDATE and PayrollFilingEvidenceRecorder" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    ext_ref = {
      "provider_label" => "Prior Provider",
      "confirmation_number" => "PRIOR-SHARED-HEAD",
      "original_filed_on" => "2026-07-15"
    }
    amend_1 = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "amendment",
      sequence_number: 1,
      amendment_track: "",
      lineage_preserved: true,
      external_original_reference: ext_ref,
      external_original_document: @document,
      status: "accepted",
      submitted_at: 2.hours.ago,
      resolved_at: 1.hour.ago,
      confirmation_number: "AMEND-SHARED-1",
      source_fingerprint: "a" * 64
    )
    receipt_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )

    t1_locked_chain = new_barrier_gate
    t2_waiting_on_chain = new_barrier_gate
    t1_pid_queue = Queue.new
    t2_pid_queue = Queue.new
    t1_result = Queue.new
    t2_result = Queue.new

    # Canonical order: the raw writer locks the parent row and the company
    # advisory lock (via the lineage trigger) before it updates the shared
    # document, matching the recorder's PayrollFilingRecord -> advisory(company)
    # -> ClientDocument order.
    t1_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        t1_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              <<~SQL,
                INSERT INTO payroll_filing_records (
                  company_id, filing_type, tax_year, quarter, agency,
                  filing_kind, sequence_number, amendment_track, lineage_preserved,
                  supersedes_filing_record_id, effective_baseline_filing_record_id,
                  external_original_reference, external_original_document_id,
                  status, submitted_at, confirmation_number,
                  source_fingerprint, source_snapshot, created_at, updated_at
                ) VALUES (
                  ?, 'w1', 2026, 3, '',
                  'amendment', 2, '', true,
                  ?, ?,
                  ?::jsonb, ?,
                  'submitted', NOW(), 'AMEND-SHARED-RAW-2',
                  ?, '{}', NOW(), NOW()
                )
              SQL
              @company.id,
              amend_1.id,
              amend_1.id,
              ext_ref.to_json,
              @document.id,
              "b" * 64
            ])
          )
          t1_locked_chain.release!
          t2_waiting_on_chain.wait

          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "UPDATE client_documents SET evidence_retained = true WHERE id = ?",
              @document.id
            ])
          )
        end
        t1_result << :committed
      rescue StandardError => e
        t1_result << e
      end
    end

    t1_pid = Timeout.timeout(5) { t1_pid_queue.pop }
    t1_locked_chain.wait(timeout: 5)

    t2_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        t2_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        event = PayrollFilingEvidenceRecorder.new(
          company: @company,
          actor: @actor,
          evidence_document: receipt_doc,
          attributes: {
            filing_type: "w1",
            tax_year: 2026,
            quarter: 3,
            filing_kind: "amendment",
            event_type: "submitted",
            expected_head_id: amend_1.id,
            expected_effective_baseline_id: amend_1.id,
            occurred_at: Time.current.iso8601,
            reference_number: "AMEND-SHARED-REC-2",
            preparer_name: "Dana Accountant",
            notes: "Second Q3 amendment",
            idempotency_key: SecureRandom.uuid
          }
        ).call
        t2_result << event
      rescue StandardError => e
        t2_result << e
      end
    end

    t2_pid = Timeout.timeout(5) { t2_pid_queue.pop }
    wait_for_backend_lock(t2_pid)
    expect(
      ApplicationRecord.connection.select_values(
        ApplicationRecord.sanitize_sql_array([ "SELECT unnest(pg_blocking_pids(?))", t2_pid ])
      ).map(&:to_i)
    ).to eq([ t1_pid ])
    # The waiting recorder holds no client_documents lock, so the raw
    # writer's document UPDATE proceeds without a 40P01 deadlock.
    expect(
      ApplicationRecord.connection.select_value(
        ApplicationRecord.sanitize_sql_array([
          "SELECT count(*) FROM pg_locks WHERE pid = ? AND relation = 'client_documents'::regclass",
          t2_pid
        ])
      ).to_i
    ).to eq(0)
    t2_waiting_on_chain.release!

    Timeout.timeout(10) { t1_thread.join }
    Timeout.timeout(10) { t2_thread.join }

    expect(t1_result.pop).to eq(:committed)

    t2_outcome = t2_result.pop
    expect(t2_outcome).to be_a(PayrollFilingEvidenceRecorder::Conflict)
    expect(t2_outcome.message).not_to match(/deadlock/i)
    expect(@document.reload.evidence_retained).to be(true)
    expect(receipt_doc.reload.evidence_retained).to be(false)

    amendments = PayrollFilingRecord.where(company_id: @company.id, filing_kind: "amendment").order(:sequence_number)
    expect(amendments.pluck(:sequence_number, :confirmation_number, :supersedes_filing_record_id)).to eq([
      [ 1, "AMEND-SHARED-1", nil ],
      [ 2, "AMEND-SHARED-RAW-2", amend_1.id ]
    ])
  ensure
    stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t1_locked_chain, t2_waiting_on_chain ])
  end

  it "serializes a raw SQL payroll_filing_events INSERT sharing the evidence document behind a paused amendment PayrollFilingEvidenceRecorder on the filing row lock without deadlock" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    amend_1 = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "amendment",
      sequence_number: 1,
      amendment_track: "",
      lineage_preserved: true,
      external_original_reference: {
        "provider_label" => "Prior Provider",
        "confirmation_number" => "PRIOR-EVT-RACE",
        "original_filed_on" => "2026-07-15"
      },
      external_original_document: @document,
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "AMEND-EVT-1",
      source_fingerprint: "a" * 64
    )
    shared_evidence_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )

    recorder_locked_records = new_barrier_gate
    release_recorder = new_barrier_gate
    recorder_pid_queue = Queue.new
    raw_pid_queue = Queue.new
    recorder_result = Queue.new
    raw_result = Queue.new

    recorder = PayrollFilingEvidenceRecorder.new(
      company: @company,
      actor: @actor,
      evidence_document: shared_evidence_doc,
      attributes: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        event_type: "accepted",
        filing_record_id: amend_1.id,
        expected_head_id: amend_1.id,
        occurred_at: Time.current.iso8601,
        reference_number: "REC-EVT-ACC-1",
        preparer_name: "Dana Accountant",
        idempotency_key: SecureRandom.uuid
      }
    )
    allow(recorder).to receive(:retain_documents!).and_wrap_original do |orig, **kwargs|
      # Paused holding amend_1 FOR NO KEY UPDATE and advisory(company), but
      # no client_documents lock yet. The raw INSERT INTO payroll_filing_events
      # waits on amend_1 FOR NO KEY UPDATE before it reaches advisory(company)
      # or touches shared_evidence_doc.
      recorder_locked_records.release!
      release_recorder.wait
      orig.call(**kwargs)
    end

    recorder_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        recorder_result << recorder.call
      rescue StandardError => e
        recorder_result << e
      end
    end

    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    recorder_locked_records.wait(timeout: 5)
    expect(
      ApplicationRecord.connection.select_value(
        ApplicationRecord.sanitize_sql_array([
          "SELECT count(*) FROM pg_locks WHERE pid = ? AND relation = 'client_documents'::regclass",
          recorder_pid
        ])
      ).to_i
    ).to eq(0)

    raw_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.execute(
          ApplicationRecord.sanitize_sql_array([
            <<~SQL,
              INSERT INTO payroll_filing_events (
                payroll_filing_record_id, company_id, recorded_by_id, evidence_document_id,
                event_type, from_status, to_status, occurred_at,
                reference_number, preparer_name, source_fingerprint, source_snapshot,
                idempotency_key, created_at, updated_at
              ) VALUES (
                ?, ?, ?, ?,
                'submitted', NULL, 'submitted', ?,
                'RAW-EVT-1', 'Dana Accountant', ?, '{}',
                ?, NOW(), NOW()
              )
            SQL
            amend_1.id,
            @company.id,
            @actor.id,
            shared_evidence_doc.id,
            1.hour.ago,
            "a" * 64,
            SecureRandom.uuid
          ])
        )
        raw_result << :committed
      rescue StandardError => e
        raw_result << e
      end
    end

    raw_pid = Timeout.timeout(5) { raw_pid_queue.pop }
    wait_for_backend_lock(raw_pid)
    expect(waiting_lock_types(raw_pid)).to eq([ "transactionid" ])
    expect(blocking_pids(raw_pid)).to eq([ recorder_pid ])
    expect(advisory_lock_count(raw_pid)).to eq(0)
    expect(client_document_lock_count(raw_pid)).to eq(0)

    # Neither the paused recorder nor the waiting raw INSERT holds any lock on
    # the evidence document yet.
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.execute(
          ApplicationRecord.sanitize_sql_array([
            "SELECT id FROM client_documents WHERE id = ? FOR NO KEY UPDATE NOWAIT",
            shared_evidence_doc.id
          ])
        )
      end
    end.not_to raise_error

    release_recorder.release!

    Timeout.timeout(10) { recorder_thread.join }
    Timeout.timeout(10) { raw_thread.join }

    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvent)
    expect(recorder_outcome.event_type).to eq("accepted")
    expect(raw_result.pop).to eq(:committed)

    expect(amend_1.reload.status).to eq("accepted")
    expect(PayrollFilingEvent.where(payroll_filing_record_id: amend_1.id).count).to eq(2)
    expect(shared_evidence_doc.reload.evidence_retained).to be(true)
  ensure
    stop_worker_threads!([ recorder_thread, raw_thread ], gates: [ recorder_locked_records, release_recorder ])
  end

  it "rejects raw UPDATE mutating external_original_document_id before taking any client_documents lock so PayrollFilingEvidenceRecorder never deadlocks" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    preserved_record = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "amendment",
      sequence_number: 1,
      amendment_track: "",
      lineage_preserved: true,
      external_original_reference: {
        "provider_label" => "Prior Provider",
        "confirmation_number" => "PRIOR-UPD-NO-DL",
        "original_filed_on" => "2026-07-15"
      },
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "AMEND-UPD-NO-DL-1",
      source_fingerprint: "a" * 64
    )
    unpreserved_record = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 4,
      agency: "",
      filing_kind: "original",
      sequence_number: 1,
      amendment_track: "",
      lineage_preserved: false,
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "ORIG-UPD-NO-DL-1",
      source_fingerprint: "b" * 64
    )
    shared_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )

    recorder_locked_doc = new_barrier_gate
    release_recorder = new_barrier_gate
    recorder_pid_queue = Queue.new
    preserved_pid_queue = Queue.new
    recorder_result = Queue.new
    preserved_update_result = Queue.new
    unpreserved_update_result = Queue.new

    recorder = PayrollFilingEvidenceRecorder.new(
      company: @company,
      actor: @actor,
      evidence_document: shared_doc,
      attributes: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        event_type: "accepted",
        filing_record_id: preserved_record.id,
        expected_head_id: preserved_record.id,
        occurred_at: Time.current.iso8601,
        reference_number: "REC-UPD-NO-DL-ACC",
        preparer_name: "Dana Accountant",
        idempotency_key: SecureRandom.uuid
      }
    )
    allow(recorder).to receive(:retain_documents!).and_wrap_original do |orig, **kwargs|
      retained = orig.call(**kwargs)
      recorder_locked_doc.release!
      release_recorder.wait
      retained
    end

    recorder_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        recorder_result << recorder.call
      rescue StandardError => e
        recorder_result << e
      end
    end

    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    recorder_locked_doc.wait(timeout: 5)

    # Connection A holds preserved_record FOR NO KEY UPDATE, advisory(company)
    # and shared_doc FOR NO KEY UPDATE (locked last). Connection B attempts raw
    # UPDATEs mutating external_original_document_id on BOTH the preserved
    # amendment and an unpreserved original on another quarter. Neither waits
    # on shared_doc and neither raises PG::TRDeadlockDetected (40P01): the
    # unpreserved UPDATE fails immediately, and the preserved UPDATE waits only
    # on its own row until Connection A commits.
    preserved_update_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        preserved_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.execute(
          ApplicationRecord.sanitize_sql_array([
            "UPDATE payroll_filing_records SET external_original_document_id = ? WHERE id = ?",
            shared_doc.id,
            preserved_record.id
          ])
        )
        preserved_update_result << :updated
      rescue StandardError => e
        preserved_update_result << e
      end
    end

    unpreserved_update_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute(
          ApplicationRecord.sanitize_sql_array([
            "UPDATE payroll_filing_records SET external_original_document_id = ? WHERE id = ?",
            shared_doc.id,
            unpreserved_record.id
          ])
        )
        unpreserved_update_result << :updated
      rescue StandardError => e
        unpreserved_update_result << e
      end
    end

    # Join BEFORE releasing recorder_thread to prove the unpreserved UPDATE never waited on shared_doc.
    Timeout.timeout(5) { unpreserved_update_thread.join }

    unpreserved_error = unpreserved_update_result.pop
    expect(unpreserved_error).to be_a(ActiveRecord::StatementInvalid)
    expect(unpreserved_error.cause).to be_a(PG::CheckViolation)
    expect(unpreserved_error.cause).not_to be_a(PG::TRDeadlockDetected)
    expect(unpreserved_error.message).to match(/Filing lineage and external original evidence are immutable on update/)

    preserved_pid = Timeout.timeout(5) { preserved_pid_queue.pop }
    wait_for_backend_lock(preserved_pid)
    expect(
      ApplicationRecord.connection.select_values(
        ApplicationRecord.sanitize_sql_array([ "SELECT unnest(pg_blocking_pids(?))", preserved_pid ])
      ).map(&:to_i)
    ).to eq([ recorder_pid ])
    expect(
      ApplicationRecord.connection.select_value(
        ApplicationRecord.sanitize_sql_array([
          "SELECT count(*) FROM pg_locks WHERE pid = ? AND relation = 'client_documents'::regclass",
          preserved_pid
        ])
      ).to_i
    ).to eq(0)

    release_recorder.release!
    Timeout.timeout(10) { recorder_thread.join }
    Timeout.timeout(10) { preserved_update_thread.join }

    preserved_error = preserved_update_result.pop
    expect(preserved_error).to be_a(ActiveRecord::StatementInvalid)
    expect(preserved_error.cause).not_to be_a(PG::TRDeadlockDetected)
    expect(preserved_error.message).to match(/Preserved filing submission evidence is immutable/)

    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvent)
    expect(recorder_outcome.event_type).to eq("accepted")
    expect(preserved_record.reload.status).to eq("accepted")
    expect(preserved_record.external_original_document_id).to be_nil
    expect(unpreserved_record.reload.external_original_document_id).to be_nil
  ensure
    stop_worker_threads!(
      [ recorder_thread, preserved_update_thread, unpreserved_update_thread ],
      gates: [ recorder_locked_doc, release_recorder ]
    )
  end

  it "serializes empty-chain external-original amendment races with different documents on the company advisory lock without wasted builder upload or deadlock" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    other_ext_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: true,
      scan_status: "clean"
    )

    # Case 1: Raw SQL wins the company advisory lock on an empty Q3 chain using
    # @document while PayrollFilingEvidenceRecorder uses a different document
    # (other_ext_doc) and a lazy evidence_document_builder spy. Recorder must
    # serialize on the company advisory lock, re-read the committed row, raise
    # Conflict (409), and NEVER invoke evidence_document_builder.
    raw_inserted = new_barrier_gate
    release_raw = new_barrier_gate
    recorder_pid_queue = Queue.new
    raw_result = Queue.new
    recorder_result = Queue.new
    builder_called = false

    lazy_builder_spy = lambda do |locked_company|
      builder_called = true
      create(
        :client_document,
        company: locked_company,
        uploaded_by: @actor,
        category: "filing_evidence",
        visible_to_client: false,
        scan_status: "clean"
      )
    end

    raw_wins_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.transaction do
          insert_external_original_filing_sql(
            conn,
            company_id: @company.id,
            document_id: @document.id,
            confirmation_number: "EXT-EMPTY-RAW-WINS",
            quarter: 3
          )
          raw_inserted.release!
          release_raw.wait
        end
        raw_result << :committed
      rescue StandardError => e
        raw_result << e
      end
    end

    raw_inserted.wait(timeout: 5)

    recorder_loses_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        event = PayrollFilingEvidenceRecorder.new(
          company: @company,
          actor: @actor,
          evidence_document_builder: lazy_builder_spy,
          attributes: {
            filing_type: "w1",
            tax_year: 2026,
            quarter: 3,
            filing_kind: "amendment",
            event_type: "submitted",
            occurred_at: Time.current.iso8601,
            reference_number: "EXT-EMPTY-REC-LOSES",
            preparer_name: "Dana Accountant",
            notes: "First Q3 amendment",
            idempotency_key: SecureRandom.uuid,
            external_original_document_id: other_ext_doc.id,
            external_original_reference: {
              "provider_label" => "Prior Provider",
              "confirmation_number" => "PRIOR-W1-Q3",
              "original_filed_on" => "2026-07-15"
            }
          }
        ).call
        recorder_result << event
      rescue StandardError => e
        recorder_result << e
      end
    end

    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    wait_for_backend_lock(recorder_pid)
    release_raw.release!

    Timeout.timeout(10) { raw_wins_thread.join }
    Timeout.timeout(10) { recorder_loses_thread.join }

    expect(raw_result.pop).to eq(:committed)

    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvidenceRecorder::Conflict)
    expect(builder_called).to be(false)
    expect(
      PayrollFilingRecord.where(company_id: @company.id, filing_type: "w1", tax_year: 2026, quarter: 3, filing_kind: "amendment")
        .pluck(:confirmation_number)
    ).to eq([ "EXT-EMPTY-RAW-WINS" ])

    # Case 2: PayrollFilingEvidenceRecorder enters first on an empty Q4 chain,
    # acquires the company advisory lock, and pauses inside evidence_document_builder
    # while a concurrent raw SQL INSERT using a different document attempts to
    # insert into the same chain. Raw SQL must block on the advisory lock until
    # Recorder commits, then fail cleanly at the DB guard with zero 40P01 deadlock.
    recorder_in_builder = new_barrier_gate
    release_builder = new_barrier_gate
    raw_loses_pid_queue = Queue.new
    recorder_wins_result = Queue.new
    raw_loses_result = Queue.new

    blocking_builder = lambda do |locked_company|
      recorder_in_builder.release!
      release_builder.wait
      create(
        :client_document,
        company: locked_company,
        uploaded_by: @actor,
        category: "filing_evidence",
        visible_to_client: false,
        scan_status: "clean"
      )
    end

    recorder_wins_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        event = PayrollFilingEvidenceRecorder.new(
          company: @company,
          actor: @actor,
          evidence_document_builder: blocking_builder,
          attributes: {
            filing_type: "w1",
            tax_year: 2026,
            quarter: 4,
            filing_kind: "amendment",
            event_type: "submitted",
            occurred_at: Time.current.iso8601,
            reference_number: "EXT-EMPTY-REC-WINS",
            preparer_name: "Dana Accountant",
            notes: "First Q4 amendment",
            idempotency_key: SecureRandom.uuid,
            external_original_document_id: other_ext_doc.id,
            external_original_reference: {
              "provider_label" => "Prior Provider",
              "confirmation_number" => "PRIOR-W1-Q4",
              "original_filed_on" => "2026-10-15"
            }
          }
        ).call
        recorder_wins_result << event
      rescue StandardError => e
        recorder_wins_result << e
      end
    end

    recorder_in_builder.wait(timeout: 5)

    raw_loses_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_loses_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        insert_external_original_filing_sql(
          conn,
          company_id: @company.id,
          document_id: @document.id,
          confirmation_number: "EXT-EMPTY-RAW-LOSES",
          quarter: 4
        )
        raw_loses_result << :committed
      rescue StandardError => e
        raw_loses_result << e
      end
    end

    raw_loses_pid = Timeout.timeout(5) { raw_loses_pid_queue.pop }
    wait_for_backend_lock(raw_loses_pid)
    release_builder.release!

    Timeout.timeout(10) { recorder_wins_thread.join }
    Timeout.timeout(10) { raw_loses_thread.join }

    recorder_wins_outcome = recorder_wins_result.pop
    expect(recorder_wins_outcome).to be_a(PayrollFilingEvent)
    expect(recorder_wins_outcome.payroll_filing_record.confirmation_number).to eq("EXT-EMPTY-REC-WINS")

    raw_loses_outcome = raw_loses_result.pop
    expect(raw_loses_outcome).to be_a(ActiveRecord::StatementInvalid)
    expect(raw_loses_outcome.cause).to be_a(PG::CheckViolation)
    expect(raw_loses_outcome.cause).not_to be_a(PG::TRDeadlockDetected)
    expect(raw_loses_outcome.message).not_to match(/deadlock/i)
    expect(raw_loses_outcome.message).to match(/Amendment must supersede the latest amendment in the chain/)

    expect(
      PayrollFilingRecord.where(company_id: @company.id, filing_type: "w1", tax_year: 2026, quarter: 4, filing_kind: "amendment")
        .pluck(:confirmation_number)
    ).to eq([ "EXT-EMPTY-REC-WINS" ])
  ensure
    stop_worker_threads!(
      [ raw_wins_thread, recorder_loses_thread, recorder_wins_thread, raw_loses_thread ],
      gates: [ raw_inserted, release_raw, recorder_in_builder, release_builder ]
    )
  end

  it "serializes client portal destroy and opened lock paths without deadlock against raw SQL client_documents UPDATE + payroll_filing_records INSERT" do
    # The client document endpoints only write for a client login of this company.
    @actor.update!(role: :client, client_access_level: "manager")
    CompanyAssignment.create!(user: @actor, company: @company)
    opened_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: true,
      scan_status: "clean"
    )
    fake_request = Struct.new(:remote_ip, :user_agent).new("127.0.0.1", "RSpec")

    [
      { action: :destroy, doc: @document, quarter: 3 },
      { action: :opened, doc: opened_doc, quarter: 4 }
    ].each do |scenario|
      t1_locked_doc = new_barrier_gate
      t2_waiting_on_doc = new_barrier_gate
      t2_pid_queue = Queue.new
      t1_result = Queue.new
      t2_result = Queue.new

      t1_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.transaction do
            conn.execute(
              ApplicationRecord.sanitize_sql_array([
                "UPDATE client_documents SET evidence_retained = true WHERE id = ?",
                scenario[:doc].id
              ])
            )
            t1_locked_doc.release!
            t2_waiting_on_doc.wait

            insert_external_original_filing_sql(
              conn,
              company_id: @company.id,
              document_id: scenario[:doc].id,
              confirmation_number: "PORTAL-#{scenario[:action].to_s.upcase}-Q#{scenario[:quarter]}",
              quarter: scenario[:quarter]
            )
          end
          t1_result << :committed
        rescue StandardError => e
          t1_result << e
        end
      end

      t1_locked_doc.wait(timeout: 5)

      t2_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          t2_pid_queue << conn.select_value("SELECT pg_backend_pid()")
          doc_instance = ClientDocument.find(scenario[:doc].id)
          controller = Api::V1::Client::DocumentsController.new
          controller.instance_variable_set(:@document, doc_instance)
          controller.define_singleton_method(:current_user) { @actor_ref }
          controller.instance_variable_set(:@actor_ref, @actor)
          controller.define_singleton_method(:authorized_company_organization_id) { @org_id_ref }
          controller.instance_variable_set(:@org_id_ref, @organization.id)
          controller.define_singleton_method(:request) { @req_ref }
          controller.instance_variable_set(:@req_ref, fake_request)
          controller.define_singleton_method(:render) { |*_args, **_kwargs| :rendered }
          controller.define_singleton_method(:head) { |*_args, **_kwargs| :head }
          controller.define_singleton_method(:skip_default_audit_log!) { nil }

          controller.public_send(scenario[:action])
          t2_result << :completed
        rescue StandardError => e
          t2_result << e
        end
      end

      t2_pid = Timeout.timeout(5) { t2_pid_queue.pop }
      wait_for_backend_lock(t2_pid)
      t2_waiting_on_doc.release!

      Timeout.timeout(10) { t1_thread.join }
      Timeout.timeout(10) { t2_thread.join }

      expect(t1_result.pop).to eq(:committed)

      t2_outcome = t2_result.pop
      if scenario[:action] == :destroy
        expect(t2_outcome).to be_a(ClientDocument::RetainedEvidenceError)
        expect(t2_outcome.message).not_to match(/deadlock/i)
      else
        expect(t2_outcome).to eq(:completed)
        expect(PortalDocumentReadReceipt.where(client_document_id: opened_doc.id, user_id: @actor.id)).to exist
      end
    ensure
      stop_worker_threads!([ t1_thread, t2_thread ], gates: [ t1_locked_doc, t2_waiting_on_doc ])
    end
  end

  it "serializes a raw filing INSERT plus evidence event INSERT and document UPDATE in one transaction against PayrollFilingEvidenceRecorder on an empty chain without deadlock in both orders" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    doc_b = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )
    expect(doc_b.evidence_retained).to be(false)

    waiting_lock_types = lambda do |pid|
      ApplicationRecord.connection.select_values(
        ApplicationRecord.sanitize_sql_array([ "SELECT locktype FROM pg_locks WHERE pid = ? AND NOT granted", pid ])
      )
    end
    blocking_pids = lambda do |pid|
      ApplicationRecord.connection.select_values(
        ApplicationRecord.sanitize_sql_array([ "SELECT unnest(pg_blocking_pids(?))", pid ])
      ).map(&:to_i)
    end
    try_lock_doc_b = lambda do |mode|
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.execute(
          ApplicationRecord.sanitize_sql_array([ "SELECT id FROM client_documents WHERE id = ? #{mode} NOWAIT", doc_b.id ])
        )
      end
    end
    recorder_attributes = lambda do |quarter:, reference_number:, filed_on:|
      {
        filing_type: "w1",
        tax_year: 2026,
        quarter: quarter,
        filing_kind: "amendment",
        event_type: "submitted",
        occurred_at: Time.current.iso8601,
        reference_number: reference_number,
        preparer_name: "Dana Accountant",
        notes: "First Q#{quarter} amendment",
        idempotency_key: SecureRandom.uuid,
        external_original_document_id: doc_b.id,
        external_original_reference: {
          "provider_label" => "Prior Provider",
          "confirmation_number" => "PRIOR-W1-Q#{quarter}",
          "original_filed_on" => filed_on
        }
      }
    end

    # Case 1 (raw first): one raw transaction inserts an empty-chain Q3
    # amendment with @document (taking the company advisory lock), then inserts
    # its evidence event with doc_b and marks doc_b retained before
    # committing. The recorder waits on the company advisory lock while holding
    # no client_documents lock, so the raw event INSERT's FOR SHARE check and
    # its FOR NO KEY UPDATE on doc_b both proceed without a 40P01 deadlock.
    raw_inserted = new_barrier_gate
    insert_raw_event = new_barrier_gate
    raw_pid_queue = Queue.new
    recorder_pid_queue = Queue.new
    raw_result = Queue.new
    recorder_result = Queue.new
    builder_called = false

    lazy_builder_spy = lambda do |locked_company|
      builder_called = true
      create(
        :client_document,
        company: locked_company,
        uploaded_by: @actor,
        category: "filing_evidence",
        visible_to_client: false,
        scan_status: "clean"
      )
    end

    raw_first_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          insert_external_original_filing_sql(
            conn,
            company_id: @company.id,
            document_id: @document.id,
            confirmation_number: "RAW-PAIR-Q3",
            quarter: 3
          )
          raw_record_id = conn.select_value(
            ApplicationRecord.sanitize_sql_array([
              "SELECT id FROM payroll_filing_records WHERE company_id = ? AND confirmation_number = 'RAW-PAIR-Q3'",
              @company.id
            ])
          )
          raw_inserted.release!
          insert_raw_event.wait

          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              <<~SQL,
                INSERT INTO payroll_filing_events (
                  payroll_filing_record_id, company_id, recorded_by_id, evidence_document_id,
                  event_type, from_status, to_status, occurred_at,
                  reference_number, preparer_name, source_fingerprint, source_snapshot,
                  idempotency_key, created_at, updated_at
                ) VALUES (
                  ?, ?, ?, ?,
                  'submitted', NULL, 'submitted', ?,
                  'RAW-PAIR-EVT-Q3', 'Dana Accountant', ?, '{}',
                  ?, NOW(), NOW()
                )
              SQL
              raw_record_id,
              @company.id,
              @actor.id,
              doc_b.id,
              1.hour.ago,
              "a" * 64,
              SecureRandom.uuid
            ])
          )
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              "UPDATE client_documents SET evidence_retained = true WHERE id = ?",
              doc_b.id
            ])
          )
        end
        raw_result << :committed
      rescue StandardError => e
        raw_result << e
      end
    end

    raw_pid = Timeout.timeout(5) { raw_pid_queue.pop }
    raw_inserted.wait(timeout: 5)

    recorder_loses_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        recorder_result << PayrollFilingEvidenceRecorder.new(
          company: @company,
          actor: @actor,
          evidence_document_builder: lazy_builder_spy,
          attributes: recorder_attributes.call(quarter: 3, reference_number: "REC-PAIR-Q3", filed_on: "2026-07-15")
        ).call
      rescue StandardError => e
        recorder_result << e
      end
    end

    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    wait_for_backend_lock(recorder_pid)
    expect(waiting_lock_types.call(recorder_pid)).to eq([ "advisory" ])
    expect(blocking_pids.call(recorder_pid)).to eq([ raw_pid ])
    # The waiting recorder holds no client_documents lock at all.
    expect(
      ApplicationRecord.connection.select_value(
        ApplicationRecord.sanitize_sql_array([
          "SELECT count(*) FROM pg_locks WHERE pid = ? AND relation = 'client_documents'::regclass",
          recorder_pid
        ])
      ).to_i
    ).to eq(0)
    expect { try_lock_doc_b.call("FOR NO KEY UPDATE") }.not_to raise_error

    insert_raw_event.release!

    Timeout.timeout(10) { raw_first_thread.join }
    Timeout.timeout(10) { recorder_loses_thread.join }

    expect(raw_result.pop).to eq(:committed)

    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvidenceRecorder::Conflict)
    expect(recorder_outcome.message).not_to match(/deadlock/i)
    expect(builder_called).to be(false)
    expect(doc_b.reload.evidence_retained).to be(true)
    q3_records = PayrollFilingRecord.where(company_id: @company.id, filing_type: "w1", tax_year: 2026, quarter: 3)
    expect(q3_records.pluck(:confirmation_number)).to eq([ "RAW-PAIR-Q3" ])
    expect(PayrollFilingEvent.where(payroll_filing_record_id: q3_records.select(:id)).pluck(:reference_number)).to eq([ "RAW-PAIR-EVT-Q3" ])
    expect(ClientDocument.where(company_id: @company.id).count).to eq(2)

    # Case 2 (recorder first): the recorder holds the company advisory lock
    # and doc_b FOR NO KEY UPDATE (locked last, after every chain check), then
    # pauses in evidence_document_builder. A raw INSERT using the same doc_b
    # blocks on the company advisory lock before touching doc_b, so the recorder
    # commits and the raw INSERT fails cleanly at the chain guard.
    recorder_in_builder = new_barrier_gate
    release_builder = new_barrier_gate
    raw_loses_pid_queue = Queue.new
    recorder_wins_result = Queue.new
    raw_loses_result = Queue.new

    blocking_builder = lambda do |locked_company|
      recorder_in_builder.release!
      release_builder.wait
      create(
        :client_document,
        company: locked_company,
        uploaded_by: @actor,
        category: "filing_evidence",
        visible_to_client: false,
        scan_status: "clean"
      )
    end

    recorder_wins_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        recorder_wins_result << PayrollFilingEvidenceRecorder.new(
          company: @company,
          actor: @actor,
          evidence_document_builder: blocking_builder,
          attributes: recorder_attributes.call(quarter: 4, reference_number: "REC-PAIR-Q4", filed_on: "2026-10-15")
        ).call
      rescue StandardError => e
        recorder_wins_result << e
      end
    end

    recorder_in_builder.wait(timeout: 5)

    raw_loses_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_loses_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        insert_external_original_filing_sql(
          conn,
          company_id: @company.id,
          document_id: doc_b.id,
          confirmation_number: "RAW-PAIR-Q4",
          quarter: 4
        )
        raw_loses_result << :committed
      rescue StandardError => e
        raw_loses_result << e
      end
    end

    raw_loses_pid = Timeout.timeout(5) { raw_loses_pid_queue.pop }
    wait_for_backend_lock(raw_loses_pid)
    expect(waiting_lock_types.call(raw_loses_pid)).to eq([ "advisory" ])
    release_builder.release!

    Timeout.timeout(10) { recorder_wins_thread.join }
    Timeout.timeout(10) { raw_loses_thread.join }

    recorder_wins_outcome = recorder_wins_result.pop
    expect(recorder_wins_outcome).to be_a(PayrollFilingEvent)
    expect(recorder_wins_outcome.payroll_filing_record.confirmation_number).to eq("REC-PAIR-Q4")
    expect(recorder_wins_outcome.payroll_filing_record.external_original_document_id).to eq(doc_b.id)
    expect(doc_b.reload.evidence_retained).to be(true)

    raw_loses_outcome = raw_loses_result.pop
    expect(raw_loses_outcome).to be_a(ActiveRecord::StatementInvalid)
    expect(raw_loses_outcome.cause).to be_a(PG::CheckViolation)
    expect(raw_loses_outcome.message).not_to match(/deadlock/i)
    expect(raw_loses_outcome.message).to match(/Amendment must supersede the latest amendment in the chain/)

    expect(
      PayrollFilingRecord.where(company_id: @company.id, filing_type: "w1", tax_year: 2026, quarter: 4).pluck(:confirmation_number)
    ).to eq([ "REC-PAIR-Q4" ])
  ensure
    stop_worker_threads!(
      [ raw_first_thread, recorder_loses_thread, recorder_wins_thread, raw_loses_thread ],
      gates: [ raw_inserted, insert_raw_event, recorder_in_builder, release_builder ]
    )
  end

  it "serializes cross-chain raw filing and evidence event writers with reverse document ID order against PayrollFilingEvidenceRecorder on the company advisory lock without deadlock in both orders" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    doc_b = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )
    doc_a = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )
    expect(doc_a.id).to be > doc_b.id

    raw_record_id_for = lambda do |conn, confirmation_number|
      conn.select_value(
        ApplicationRecord.sanitize_sql_array([
          "SELECT id FROM payroll_filing_records WHERE company_id = ? AND confirmation_number = ?",
          @company.id,
          confirmation_number
        ])
      )
    end
    recorder_for = lambda do |quarter:, reference_number:, filed_on:|
      # Locks [doc_b, doc_a] in ascending ID order once it holds advisory(company).
      PayrollFilingEvidenceRecorder.new(
        company: @company,
        actor: @actor,
        evidence_document: doc_a,
        attributes: {
          filing_type: "w1",
          tax_year: 2026,
          quarter: quarter,
          filing_kind: "amendment",
          event_type: "submitted",
          occurred_at: Time.current.iso8601,
          reference_number: reference_number,
          preparer_name: "Dana Accountant",
          notes: "First Q#{quarter} amendment",
          idempotency_key: SecureRandom.uuid,
          external_original_document_id: doc_b.id,
          external_original_reference: {
            "provider_label" => "Prior Provider",
            "confirmation_number" => "PRIOR-W1-Q#{quarter}",
            "original_filed_on" => filed_on
          }
        }
      )
    end

    # Case 1 (raw first): a raw Q3 transaction inserts a filing that holds
    # advisory(company) and doc_a FOR SHARE, then pauses. The Q4 recorder
    # waits on advisory(company) holding no client_documents lock, so the raw
    # evidence event INSERT on doc_b and the doc_b UPDATE never wait on it.
    raw_inserted = new_barrier_gate
    continue_raw = new_barrier_gate
    raw_pid_queue = Queue.new
    recorder_pid_queue = Queue.new
    raw_result = Queue.new
    recorder_result = Queue.new

    raw_first_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          insert_external_original_filing_sql(
            conn,
            company_id: @company.id,
            document_id: doc_a.id,
            confirmation_number: "RAW-XCHAIN-Q3",
            quarter: 3
          )
          raw_inserted.release!
          continue_raw.wait

          insert_evidence_event_sql(
            conn,
            record_id: raw_record_id_for.call(conn, "RAW-XCHAIN-Q3"),
            document_id: doc_b.id,
            reference_number: "RAW-XCHAIN-EVT-Q3"
          )
          conn.execute(
            ApplicationRecord.sanitize_sql_array([ "UPDATE client_documents SET evidence_retained = true WHERE id = ?", doc_b.id ])
          )
        end
        raw_result << :committed
      rescue StandardError => e
        raw_result << e
      end
    end

    raw_pid = Timeout.timeout(5) { raw_pid_queue.pop }
    raw_inserted.wait(timeout: 5)

    recorder_waits_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        recorder_result << recorder_for.call(quarter: 4, reference_number: "REC-XCHAIN-Q4", filed_on: "2026-10-15").call
      rescue StandardError => e
        recorder_result << e
      end
    end

    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    wait_for_backend_lock(recorder_pid)
    expect(waiting_lock_types(recorder_pid)).to eq([ "advisory" ])
    expect(blocking_pids(recorder_pid)).to eq([ raw_pid ])
    expect(client_document_lock_count(recorder_pid)).to eq(0)

    continue_raw.release!

    Timeout.timeout(10) { raw_first_thread.join }
    Timeout.timeout(10) { recorder_waits_thread.join }

    expect(raw_result.pop).to eq(:committed)
    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvent)
    expect(recorder_outcome.evidence_document_id).to eq(doc_a.id)
    expect(recorder_outcome.payroll_filing_record.confirmation_number).to eq("REC-XCHAIN-Q4")
    expect(recorder_outcome.payroll_filing_record.external_original_document_id).to eq(doc_b.id)
    expect(doc_a.reload.evidence_retained).to be(true)
    expect(doc_b.reload.evidence_retained).to be(true)
    q3_record = PayrollFilingRecord.find_by!(company_id: @company.id, quarter: 3)
    expect(q3_record.external_original_document_id).to eq(doc_a.id)
    expect(PayrollFilingEvent.where(payroll_filing_record_id: q3_record.id).pluck(:evidence_document_id)).to eq([ doc_b.id ])

    # Case 2 (recorder first): the Q2 recorder holds advisory(company) and
    # [doc_b, doc_a] FOR NO KEY UPDATE, then pauses. A raw Q1 transaction
    # using doc_a blocks on advisory(company) before touching any document,
    # then inserts its doc_b evidence event and UPDATE once the recorder commits.
    recorder_locked_docs = new_barrier_gate
    release_recorder = new_barrier_gate
    holding_recorder_pid_queue = Queue.new
    raw_waits_pid_queue = Queue.new
    holding_recorder_result = Queue.new
    raw_waits_result = Queue.new

    holding_recorder = recorder_for.call(quarter: 2, reference_number: "REC-XCHAIN-Q2", filed_on: "2026-07-15")
    allow(holding_recorder).to receive(:retain_documents!).and_wrap_original do |orig, **kwargs|
      retained = orig.call(**kwargs)
      recorder_locked_docs.release!
      release_recorder.wait
      retained
    end

    holding_recorder_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        holding_recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        holding_recorder_result << holding_recorder.call
      rescue StandardError => e
        holding_recorder_result << e
      end
    end

    holding_recorder_pid = Timeout.timeout(5) { holding_recorder_pid_queue.pop }
    recorder_locked_docs.wait(timeout: 5)

    raw_waits_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_waits_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          insert_external_original_filing_sql(
            conn,
            company_id: @company.id,
            document_id: doc_a.id,
            confirmation_number: "RAW-XCHAIN-Q1",
            quarter: 1
          )
          insert_evidence_event_sql(
            conn,
            record_id: raw_record_id_for.call(conn, "RAW-XCHAIN-Q1"),
            document_id: doc_b.id,
            reference_number: "RAW-XCHAIN-EVT-Q1"
          )
          conn.execute(
            ApplicationRecord.sanitize_sql_array([ "UPDATE client_documents SET evidence_retained = true WHERE id = ?", doc_b.id ])
          )
        end
        raw_waits_result << :committed
      rescue StandardError => e
        raw_waits_result << e
      end
    end

    raw_waits_pid = Timeout.timeout(5) { raw_waits_pid_queue.pop }
    wait_for_backend_lock(raw_waits_pid)
    expect(waiting_lock_types(raw_waits_pid)).to eq([ "advisory" ])
    expect(blocking_pids(raw_waits_pid)).to eq([ holding_recorder_pid ])
    expect(client_document_lock_count(raw_waits_pid)).to eq(0)

    release_recorder.release!

    Timeout.timeout(10) { holding_recorder_thread.join }
    Timeout.timeout(10) { raw_waits_thread.join }

    holding_recorder_outcome = holding_recorder_result.pop
    expect(holding_recorder_outcome).to be_a(PayrollFilingEvent)
    expect(holding_recorder_outcome.payroll_filing_record.confirmation_number).to eq("REC-XCHAIN-Q2")
    expect(holding_recorder_outcome.payroll_filing_record.external_original_document_id).to eq(doc_b.id)
    expect(raw_waits_result.pop).to eq(:committed)
    q1_record = PayrollFilingRecord.find_by!(company_id: @company.id, quarter: 1)
    expect(PayrollFilingEvent.where(payroll_filing_record_id: q1_record.id).pluck(:evidence_document_id)).to eq([ doc_b.id ])
    expect(
      PayrollFilingRecord.where(company_id: @company.id).order(:quarter).pluck(:quarter, :confirmation_number)
    ).to eq([ [ 1, "RAW-XCHAIN-Q1" ], [ 2, "REC-XCHAIN-Q2" ], [ 3, "RAW-XCHAIN-Q3" ], [ 4, "REC-XCHAIN-Q4" ] ])
  ensure
    stop_worker_threads!(
      [ raw_first_thread, recorder_waits_thread, holding_recorder_thread, raw_waits_thread ],
      gates: [ raw_inserted, continue_raw, recorder_locked_docs, release_recorder ]
    )
  end

  it "rejects a filing record committed between the recorder's row locks and the company advisory lock with a Conflict instead of updating it unlocked" do
    CompanyModuleSwitch.create!(
      company: @company,
      key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      turned_on_at: 1.day.ago,
      turned_on_by: @actor
    )
    head_id = ApplicationRecord.connection.select_value("SELECT nextval('payroll_filing_records_id_seq')").to_i
    external_reference_json = '{"provider_label":"Prior Provider","confirmation_number":"PRIOR-W1","original_filed_on":"2026-07-15"}'

    head_inserted = new_barrier_gate
    commit_head = new_barrier_gate
    recorder_has_advisory = new_barrier_gate
    release_recorder = new_barrier_gate
    head_pid_queue = Queue.new
    recorder_pid_queue = Queue.new
    successor_pid_queue = Queue.new
    head_result = Queue.new
    recorder_result = Queue.new
    successor_result = Queue.new
    builder_called = false
    retain_called = false

    # The head writer inserts an accepted, parentless external-original Q3
    # amendment and keeps advisory(company) until the recorder has run its
    # PayrollFilingRecord FOR NO KEY UPDATE query, so the recorder locks no
    # rows and only sees the head after it takes advisory(company).
    head_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        head_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          conn.execute(
            ApplicationRecord.sanitize_sql_array([
              <<~SQL,
                INSERT INTO payroll_filing_records (
                  id, company_id, filing_type, tax_year, quarter, agency,
                  filing_kind, sequence_number, amendment_track, lineage_preserved,
                  external_original_reference, external_original_document_id,
                  status, submitted_at, confirmation_number,
                  source_fingerprint, source_snapshot, created_at, updated_at
                ) VALUES (
                  ?, ?, 'w1', 2026, 3, '',
                  'amendment', 1, '', true,
                  ?, ?,
                  'accepted', NOW(), 'RAW-HEAD-Q3',
                  ?, '{}', NOW(), NOW()
                )
              SQL
              head_id,
              @company.id,
              external_reference_json,
              @document.id,
              "a" * 64
            ])
          )
          head_inserted.release!
          commit_head.wait
        end
        head_result << :committed
      rescue StandardError => e
        head_result << e
      end
    end

    head_pid = Timeout.timeout(5) { head_pid_queue.pop }
    head_inserted.wait(timeout: 5)

    recorder = PayrollFilingEvidenceRecorder.new(
      company: @company,
      actor: @actor,
      evidence_document_builder: lambda do |locked_company|
        builder_called = true
        create(
          :client_document,
          company: locked_company,
          uploaded_by: @actor,
          category: "filing_evidence",
          visible_to_client: false,
          scan_status: "clean"
        )
      end,
      attributes: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "amendment",
        event_type: "correction_needed",
        filing_record_id: head_id,
        expected_head_id: head_id,
        occurred_at: Time.current.iso8601,
        reference_number: "REC-HEAD-OUTCOME",
        preparer_name: "Dana Accountant",
        notes: "Agency asked for a correction",
        idempotency_key: SecureRandom.uuid
      }
    )
    allow(recorder).to receive(:acquire_filing_evidence_advisory_lock!).and_wrap_original do |orig, **kwargs|
      orig.call(**kwargs)
      recorder_has_advisory.release!
      release_recorder.wait
    end
    allow(recorder).to receive(:retain_documents!).and_wrap_original do |orig, **kwargs|
      retain_called = true
      orig.call(**kwargs)
    end

    recorder_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        recorder_result << recorder.call
      rescue StandardError => e
        recorder_result << e
      end
    end

    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    wait_for_backend_lock(recorder_pid)
    expect(waiting_lock_types(recorder_pid)).to eq([ "advisory" ])
    expect(blocking_pids(recorder_pid)).to eq([ head_pid ])

    commit_head.release!
    recorder_has_advisory.wait(timeout: 5)
    Timeout.timeout(10) { head_thread.join }
    expect(head_result.pop).to eq(:committed)

    # A raw successor INSERT holds the head FOR SHARE (parent_row) and waits
    # on advisory(company), which the recorder now holds. Updating the head
    # here would deadlock, so the recorder must reject it instead.
    successor_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        successor_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.execute(
          ApplicationRecord.sanitize_sql_array([
            <<~SQL,
              INSERT INTO payroll_filing_records (
                company_id, filing_type, tax_year, quarter, agency,
                filing_kind, sequence_number, amendment_track, lineage_preserved,
                supersedes_filing_record_id, effective_baseline_filing_record_id,
                external_original_reference,
                status, submitted_at, confirmation_number,
                source_fingerprint, source_snapshot, created_at, updated_at
              ) VALUES (
                ?, 'w1', 2026, 3, '',
                'amendment', 2, '', true,
                ?, ?,
                ?,
                'submitted', NOW(), 'RAW-SUCCESSOR-Q3',
                ?, '{}', NOW(), NOW()
              )
            SQL
            @company.id,
            head_id,
            head_id,
            external_reference_json,
            "b" * 64
          ])
        )
        successor_result << :committed
      rescue StandardError => e
        successor_result << e
      end
    end

    successor_pid = Timeout.timeout(5) { successor_pid_queue.pop }
    wait_for_backend_lock(successor_pid)
    expect(waiting_lock_types(successor_pid)).to eq([ "advisory" ])
    expect(blocking_pids(successor_pid)).to eq([ recorder_pid ])
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.execute(
          ApplicationRecord.sanitize_sql_array([ "SELECT id FROM payroll_filing_records WHERE id = ? FOR NO KEY UPDATE NOWAIT", head_id ])
        )
      end
    end.to raise_error(ActiveRecord::LockWaitTimeout)
    expect(client_document_lock_count(recorder_pid)).to eq(0)

    release_recorder.release!

    Timeout.timeout(10) { recorder_thread.join }
    Timeout.timeout(10) { successor_thread.join }

    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvidenceRecorder::Conflict)
    expect(recorder_outcome.message).to eq("Filing chain changed concurrently; please retry.")
    expect(builder_called).to be(false)
    expect(retain_called).to be(false)
    expect(successor_result.pop).to eq(:committed)

    expect(PayrollFilingRecord.find(head_id).status).to eq("accepted")
    expect(PayrollFilingEvent.where(company_id: @company.id).count).to eq(0)
    expect(ClientDocument.where(company_id: @company.id).pluck(:id)).to eq([ @document.id ])
    expect(
      PayrollFilingRecord.where(company_id: @company.id).order(:sequence_number).pluck(:confirmation_number)
    ).to eq([ "RAW-HEAD-Q3", "RAW-SUCCESSOR-Q3" ])
  ensure
    stop_worker_threads!(
      [ head_thread, recorder_thread, successor_thread ],
      gates: [ head_inserted, commit_head, recorder_has_advisory, release_recorder ]
    )
  end

  it "lets two raw evidence event writers on the same filing record update it without a share-lock upgrade deadlock" do
    record = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "original",
      sequence_number: 1,
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "ORIG-EVT-PAIR",
      source_fingerprint: "a" * 64
    )
    evidence_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )
    touch_record_sql = ApplicationRecord.sanitize_sql_array([ "UPDATE payroll_filing_records SET updated_at = NOW() WHERE id = ?", record.id ])

    first_inserted = new_barrier_gate
    continue_first = new_barrier_gate
    first_pid_queue = Queue.new
    second_pid_queue = Queue.new
    first_result = Queue.new
    second_result = Queue.new

    # The event trigger takes the filing record FOR NO KEY UPDATE, so the
    # second writer waits on the row before advisory(company) and holds no
    # shared row lock that would block the first writer's UPDATE.
    first_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        first_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          insert_evidence_event_sql(conn, record_id: record.id, document_id: evidence_doc.id, reference_number: "RAW-EVT-PAIR-1")
          first_inserted.release!
          continue_first.wait
          conn.execute(touch_record_sql)
        end
        first_result << :committed
      rescue StandardError => e
        first_result << e
      end
    end

    first_pid = Timeout.timeout(5) { first_pid_queue.pop }
    first_inserted.wait(timeout: 5)

    second_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        second_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          insert_evidence_event_sql(conn, record_id: record.id, document_id: evidence_doc.id, reference_number: "RAW-EVT-PAIR-2")
          conn.execute(touch_record_sql)
        end
        second_result << :committed
      rescue StandardError => e
        second_result << e
      end
    end

    second_pid = Timeout.timeout(5) { second_pid_queue.pop }
    wait_for_backend_lock(second_pid)
    expect(waiting_lock_types(second_pid)).to eq([ "transactionid" ])
    expect(blocking_pids(second_pid)).to eq([ first_pid ])
    expect(advisory_lock_count(second_pid)).to eq(0)

    continue_first.release!

    Timeout.timeout(10) { first_thread.join }
    Timeout.timeout(10) { second_thread.join }

    expect(first_result.pop).to eq(:committed)
    expect(second_result.pop).to eq(:committed)
    expect(PayrollFilingEvent.where(payroll_filing_record_id: record.id).order(:id).pluck(:reference_number)).to eq([ "RAW-EVT-PAIR-1", "RAW-EVT-PAIR-2" ])
  ensure
    stop_worker_threads!([ first_thread, second_thread ], gates: [ first_inserted, continue_first ])
  end

  it "lets a raw evidence event writer update its filing record and commit while a same-filing PayrollFilingEvidenceRecorder waits on the filing row" do
    record = PayrollFilingRecord.create!(
      company: @company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      agency: "",
      filing_kind: "original",
      sequence_number: 1,
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "ORIG-RAW-FIRST",
      source_fingerprint: "a" * 64
    )
    raw_doc, recorder_doc = Array.new(2) do
      create(
        :client_document,
        company: @company,
        uploaded_by: @actor,
        category: "filing_evidence",
        visible_to_client: false,
        scan_status: "clean"
      )
    end
    accept_record_sql = ApplicationRecord.sanitize_sql_array([
      "UPDATE payroll_filing_records SET status = 'accepted', resolved_at = NOW(), updated_at = NOW() WHERE id = ?",
      record.id
    ])

    raw_inserted = new_barrier_gate
    continue_raw = new_barrier_gate
    raw_pid_queue = Queue.new
    recorder_pid_queue = Queue.new
    raw_result = Queue.new
    recorder_result = Queue.new

    # The raw writer holds the filing record FOR NO KEY UPDATE, advisory(company)
    # and its evidence document FOR SHARE, then updates the filing record.
    raw_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          insert_evidence_event_sql(conn, record_id: record.id, document_id: raw_doc.id, reference_number: "RAW-FIRST-EVT")
          raw_inserted.release!
          continue_raw.wait
          conn.execute(accept_record_sql)
        end
        raw_result << :committed
      rescue StandardError => e
        raw_result << e
      end
    end

    raw_pid = Timeout.timeout(5) { raw_pid_queue.pop }
    raw_inserted.wait(timeout: 5)
    expect(advisory_lock_count(raw_pid)).to eq(1)

    recorder = PayrollFilingEvidenceRecorder.new(
      company: @company,
      actor: @actor,
      evidence_document: recorder_doc,
      attributes: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "original",
        event_type: "correction_needed",
        filing_record_id: record.id,
        occurred_at: Time.current.iso8601,
        reference_number: "REC-AFTER-RAW",
        preparer_name: "Dana Accountant",
        notes: "Agency asked for a correction",
        idempotency_key: SecureRandom.uuid
      }
    )

    recorder_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        recorder_result << recorder.call
      rescue StandardError => e
        recorder_result << e
      end
    end

    # The recorder's FOR NO KEY UPDATE on the filing record conflicts with the
    # raw writer's row lock, so it waits there and never reaches advisory(company).
    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    wait_for_backend_lock(recorder_pid)
    expect(waiting_lock_types(recorder_pid)).to eq([ "transactionid" ])
    expect(blocking_pids(recorder_pid)).to eq([ raw_pid ])
    expect(advisory_lock_count(recorder_pid)).to eq(0)
    expect(client_document_lock_count(recorder_pid)).to eq(0)

    continue_raw.release!

    Timeout.timeout(10) { raw_thread.join }
    Timeout.timeout(10) { recorder_thread.join }

    raw_outcome = raw_result.pop
    expect(raw_outcome).to eq(:committed)
    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvent)
    expect(recorder_outcome.event_type).to eq("correction_needed")

    expect(record.reload.status).to eq("needs_correction")
    expect(PayrollFilingEvent.where(payroll_filing_record_id: record.id).order(:id).pluck(:reference_number)).to eq([ "RAW-FIRST-EVT", "REC-AFTER-RAW" ])
  ensure
    stop_worker_threads!([ raw_thread, recorder_thread ], gates: [ raw_inserted, continue_raw ])
  end

  it "makes a same-identity PayrollFilingEvidenceRecorder wait on advisory(company) behind a raw original INSERT plus evidence event and then raise Conflict without deadlock" do
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: @company, year: 2026, quarter: 3, user: @actor)
    packet.quarterly_compliance_tasks.update_all(status: "ready_to_file")
    raw_doc = create(
      :client_document,
      company: @company,
      uploaded_by: @actor,
      category: "filing_evidence",
      visible_to_client: false,
      scan_status: "clean"
    )

    raw_inserted = new_barrier_gate
    continue_raw = new_barrier_gate
    raw_pid_queue = Queue.new
    recorder_pid_queue = Queue.new
    raw_result = Queue.new
    recorder_result = Queue.new
    builder_called = false
    retain_called = false

    # A plain original with no external_original_document_id still takes
    # advisory(company), so the recorder cannot pass it and race the raw
    # original into the unique filing identity index.
    raw_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        raw_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        conn.transaction do
          raw_record_id = conn.select_value(
            ApplicationRecord.sanitize_sql_array([
              <<~SQL,
                INSERT INTO payroll_filing_records (
                  company_id, filing_type, tax_year, quarter, agency,
                  filing_kind, sequence_number, amendment_track, lineage_preserved,
                  status, submitted_at, confirmation_number,
                  source_fingerprint, source_snapshot, created_at, updated_at
                ) VALUES (
                  ?, 'w1', 2026, 3, '',
                  'original', 1, '', false,
                  'submitted', NOW(), 'RAW-ORIG-Q3',
                  ?, '{}', NOW(), NOW()
                )
                RETURNING id
              SQL
              @company.id,
              "a" * 64
            ])
          ).to_i
          raw_inserted.release!
          continue_raw.wait
          insert_evidence_event_sql(conn, record_id: raw_record_id, document_id: raw_doc.id, reference_number: "RAW-ORIG-EVT")
        end
        raw_result << :committed
      rescue StandardError => e
        raw_result << e
      end
    end

    raw_pid = Timeout.timeout(5) { raw_pid_queue.pop }
    raw_inserted.wait(timeout: 5)
    expect(advisory_lock_count(raw_pid)).to eq(1)

    recorder = PayrollFilingEvidenceRecorder.new(
      company: @company,
      actor: @actor,
      evidence_document_builder: lambda do |locked_company|
        builder_called = true
        create(
          :client_document,
          company: locked_company,
          uploaded_by: @actor,
          category: "filing_evidence",
          visible_to_client: false,
          scan_status: "clean"
        )
      end,
      attributes: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 3,
        filing_kind: "original",
        event_type: "submitted",
        occurred_at: Time.current.iso8601,
        reference_number: "REC-ORIG-Q3",
        preparer_name: "Dana Accountant",
        signer_name: "Authorized Owner",
        idempotency_key: SecureRandom.uuid
      }
    )
    allow(recorder).to receive(:retain_documents!).and_wrap_original do |orig, **kwargs|
      retain_called = true
      orig.call(**kwargs)
    end

    recorder_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        recorder_pid_queue << conn.select_value("SELECT pg_backend_pid()")
        recorder_result << recorder.call
      rescue StandardError => e
        recorder_result << e
      end
    end

    recorder_pid = Timeout.timeout(5) { recorder_pid_queue.pop }
    wait_for_backend_lock(recorder_pid)
    expect(waiting_lock_types(recorder_pid)).to eq([ "advisory" ])
    expect(blocking_pids(recorder_pid)).to eq([ raw_pid ])
    expect(client_document_lock_count(recorder_pid)).to eq(0)

    continue_raw.release!

    Timeout.timeout(10) { raw_thread.join }
    Timeout.timeout(10) { recorder_thread.join }

    expect(raw_result.pop).to eq(:committed)
    recorder_outcome = recorder_result.pop
    expect(recorder_outcome).to be_a(PayrollFilingEvidenceRecorder::Conflict)
    expect(recorder_outcome.message).to eq("Filing chain changed concurrently; please retry.")
    expect(builder_called).to be(false)
    expect(retain_called).to be(false)

    expect(PayrollFilingRecord.where(company_id: @company.id).pluck(:confirmation_number)).to eq([ "RAW-ORIG-Q3" ])
    expect(PayrollFilingEvent.where(company_id: @company.id).pluck(:reference_number)).to eq([ "RAW-ORIG-EVT" ])
    expect(ClientDocument.where(company_id: @company.id).order(:id).pluck(:id)).to eq([ @document.id, raw_doc.id ])
  ensure
    stop_worker_threads!([ raw_thread, recorder_thread ], gates: [ raw_inserted, continue_raw ])
  end
end
