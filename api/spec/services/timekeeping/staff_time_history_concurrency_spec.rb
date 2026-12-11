# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Two history writes on separate connections, one holding its locks (and an
# uncommitted write) while the other arrives. The company's history advisory
# lock must make the second wait, then see what the first committed: the very
# first import has no row to lock, and under READ COMMITTED a waiter's "latest
# import" would otherwise be stale.
RSpec.describe "Staff time history against itself", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:token) { SecureRandom.hex(4) }

  before do
    @workers = []
    @existing_company_ids = Company.pluck(:id)
    @existing_organization_ids = Organization.pluck(:id)
    TenantScope.as_system(reason: "Create staff time history concurrency fixtures") do
      @organization = create(:organization, slug: "sth-conc-org-#{token}")
      @company = demo_company_for(@organization, "sth-conc-#{token}")
      @admin = create(:user, role: :org_admin, organization: @organization, company: @company, email: "sth-conc-#{token}@example.test",
        clerk_id: "sth_conc_#{token}")
    end
    refresh_practice_choices!(@company)
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    if @company
      TenantScope.as_system(reason: "Remove staff time history concurrency fixtures") do
        pool.with_connection do |connection|
          company_ids = Company.where.not(id: @existing_company_ids).pluck(:id).presence || [ 0 ]
          organization_ids = Organization.where.not(id: @existing_organization_ids).pluck(:id).presence || [ 0 ]
          connection.transaction do
            # Evidence tables are append-only and keyed to each other; the fixtures' own rows go in one sweep.
            connection.execute("SET LOCAL session_replication_role = replica")
            tables = connection.select_values(<<~SQL)
              SELECT c.table_name FROM information_schema.columns c
              JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name AND t.table_type = 'BASE TABLE'
              WHERE c.table_schema = current_schema() AND c.column_name = 'company_id' AND c.table_name <> 'companies'
            SQL
            tables.each { |table| connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id IN (#{company_ids.join(',')})") }
            connection.execute("DELETE FROM audit_logs WHERE organization_id IN (#{organization_ids.join(',')}) OR company_id IN (#{company_ids.join(',')})")
            connection.execute("DELETE FROM client_profitability_settings WHERE organization_id IN (#{organization_ids.join(',')})")
            connection.execute("DELETE FROM users WHERE organization_id IN (#{organization_ids.join(',')}) OR company_id IN (#{company_ids.join(',')})")
            connection.execute("DELETE FROM companies WHERE id IN (#{company_ids.join(',')})")
            connection.execute("DELETE FROM organizations WHERE id IN (#{organization_ids.join(',')})")
          end
        end
      end
    end
  end

  def worker(hold: false, &block)
    thread = Thread.new do
      Thread.current.report_on_exception = false
      Thread.current[:hold_history_write] = hold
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
        sleep 0.01 until connection.select_value("SELECT #{Integer(holder)} = ANY(pg_blocking_pids(#{Integer(waiter)}))")
      end
    end
  end

  # The history write of the worker started with hold: true stops once it has
  # made its change and recorded its audit row, still inside its transaction.
  def hold_one_write
    holding = Queue.new
    release = Queue.new
    original = Timekeeping::StaffTimeHistory.method(:audit!)
    allow(Timekeeping::StaffTimeHistory).to receive(:audit!) do |**kwargs|
      result = original.call(**kwargs)
      if Thread.current[:hold_history_write]
        Thread.current[:hold_history_write] = false
        holding << pg_pid
        pop(release)
      end
      result
    end
    [ holding, release ]
  end

  def importer
    Timekeeping::StaffTimeHistory::Importer.new(company: @company, actor: @admin)
  end

  def manifest_for(export_id, chunks = [ history_chunk(export_id, 0, entries: [ history_entry(rand(1..1_000_000)) ]) ])
    history_export(chunks, export_id: export_id)
  end

  def imports
    TenantScope.with_company(@company.id) { TimekeepingHistoryImport.order(:id).to_a }
  end

  it "makes a second first-ever import wait for the first, then turn it away naming the unfinished one" do
    holding, release = hold_one_write
    first_manifest, = manifest_for("conc-a")
    second_manifest, = manifest_for("conc-b")

    first = worker(hold: true) { importer.start!(manifest: first_manifest) }
    first_pid = pop(holding)

    second_pid = Queue.new
    second = worker do
      second_pid << pg_pid
      importer.start!(manifest: second_manifest)
    end
    wait_until_blocked(pop(second_pid), first_pid)

    release << true
    started = outcome(first)
    expect { outcome(second) }
      .to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error|
        expect(error).to have_attributes(code: "import_in_progress", details: { import_id: started.id, export_id: "conc-a" })
      }
    expect(imports.map { |import| [ import.export_id, import.status ] }).to eq([ [ "conc-a", "in_progress" ] ])
  end

  it "answers the same export started twice at once with the one import" do
    holding, release = hold_one_write
    manifest, = manifest_for("conc-same")

    first = worker(hold: true) { importer.start!(manifest: manifest) }
    first_pid = pop(holding)
    second_pid = Queue.new
    second = worker do
      second_pid << pg_pid
      importer.start!(manifest: manifest)
    end
    wait_until_blocked(pop(second_pid), first_pid)

    release << true
    expect(outcome(second).id).to eq(outcome(first).id)
    expect(imports.size).to eq(1)
  end

  it "writes a chunk sent twice at once one time and acknowledges the other" do
    chunks = [ history_chunk("conc-chunk", 0, entries: [ history_entry(11), history_entry(12) ]) ]
    manifest, = history_export(chunks, export_id: "conc-chunk")
    import = TenantScope.with_company(@company.id) { importer.start!(manifest: manifest) }
    holding, release = hold_one_write

    first = worker(hold: true) { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) }
    first_pid = pop(holding)
    second_pid = Queue.new
    second = worker do
      second_pid << pg_pid
      importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0])
    end
    wait_until_blocked(pop(second_pid), first_pid)

    release << true
    expect(outcome(first)).to have_attributes(applied: true, completed: true)
    expect(outcome(second)).to have_attributes(applied: false, completed: true)
    revisions = TenantScope.with_company(@company.id) { TimekeepingHistoryEntryRevision.where(company_id: @company.id).pluck(:source_entry_id) }
    expect(revisions).to contain_exactly(11, 12)
    expect(imports.sole).to have_attributes(status: "completed", failed_attempts: 0)
  end

  it "lets one of two simultaneous decisions on an item stand and tells the other someone settled it" do
    chunks = [ history_chunk("conc-item", 0, entries: [ history_entry(21, "client_id" => 77) ]) ]
    TenantScope.with_company(@company.id) do
      import = importer.start!(manifest: history_export(chunks, export_id: "conc-item").first)
      importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0])
    end
    item = TenantScope.with_company(@company.id) { TimekeepingHistoryReconciliationItem.find_by!(kind: "unmapped_client") }
    holding, release = hold_one_write
    disposition = -> { Timekeeping::StaffTimeHistory::Disposition.new(company: @company, actor: @admin) }

    first = worker(hold: true) { disposition.call.record!(item_id: item.id, disposition: "exclude", reason: "Closed client") }
    first_pid = pop(holding)
    second_pid = Queue.new
    second = worker do
      second_pid << pg_pid
      disposition.call.record!(item_id: item.id, disposition: "accept_as_is", reason: "Also decided")
    end
    wait_until_blocked(pop(second_pid), first_pid)

    release << true
    expect(outcome(first)).to have_attributes(status: "resolved", disposition: "exclude")
    expect { outcome(second) }.to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error| expect(error.code).to eq("item_not_open") }
    expect(TenantScope.with_company(@company.id) { item.reload }).to have_attributes(disposition: "exclude", disposition_reason: "Closed client")
  end
end
