# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Two people at once, on real connections. Each pair starts together; exactly
# one wins and the other is told why.
RSpec.describe "Books changes at the same time", :postgres_concurrency do
  include BooksPayrollHelpers

  self.use_transactional_tests = false

  let(:company) { @company }
  let(:actor) { @actor }

  before do
    @rows = row_counts
    @baseline = %w[companies organizations].index_with { |table| ActiveRecord::Base.connection.select_value("SELECT coalesce(max(id), 0) FROM #{table}").to_i }
    @company = create(:company, demo: true, auto_create_fit_check: false)
    @actor = create(:user, company: @company, name: "First Person")
    @second = create(:user, company: @company, name: "Second Person")
    open_books_switch!
    @accounts = match_simple_accounts!
  end

  def row_counts
    connection = ActiveRecord::Base.connection
    counts = connection.tables.map { |table| "SELECT #{connection.quote(table)} AS name, count(*) AS total FROM #{connection.quote_table_name(table)}" }
    connection.select_rows(counts.join(" UNION ALL ")).to_h
  end

  # The employee factory adds its own department, company and firm, so this
  # removes everything newer than the baseline, and checks nothing is left.
  after do
    connection = ActiveRecord::Base.connection
    connection.transaction do
      connection.execute("SET LOCAL session_replication_role = replica")
      companies = connection.select_values("SELECT id FROM companies WHERE id > #{@baseline.fetch("companies")}").join(",")
      { "company_id" => "IN (#{companies})", "organization_id" => "> #{@baseline.fetch("organizations")}" }.each do |column, newer|
        connection.select_values(<<~SQL).each do |table|
          SELECT table_name FROM information_schema.columns JOIN information_schema.tables USING (table_schema, table_name)
          WHERE table_schema = current_schema() AND column_name = '#{column}' AND table_type = 'BASE TABLE'
        SQL
          connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE #{column} #{newer}")
        end
      end
      connection.execute("DELETE FROM companies WHERE id > #{@baseline.fetch("companies")}")
      connection.execute("DELETE FROM organizations WHERE id > #{@baseline.fetch("organizations")}")
    end
    expect(row_counts.select { |table, total| total > @rows.fetch(table) }).to be_empty
  end

  # Runs both, released together, and returns what each got back or raised.
  def together(*jobs)
    ready = Queue.new
    go = Queue.new
    threads = jobs.map do |job|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantScope.with_company(@company.id) do
            ready << true
            go.pop
            job.call
          rescue StandardError => error
            error
          end
        end
      end
    end
    jobs.size.times { Timeout.timeout(10) { ready.pop } }
    jobs.size.times { go << true }
    threads.map { |thread| Timeout.timeout(20) { thread.value } }
  end

  it "lets one of two people sign, and one of two withdraw" do
    period = simple_books_run
    entry = books_entries(period).sole
    results = together(*[ @actor, @second ].map { |user| -> { sign_books_entry!(period, entry: entry, user: user) } })
    copy = results.grep(BooksSignedEntry).sole
    expect(results.grep(Books::Write::Conflict).sole.message).to eq("#{copy.signed_by_name} already signed this entry.")
    expect(BooksSignedEntry.where(company: @company).count).to eq(1)

    token = Books::Exports.summary_for(@company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)
    results = together(*[ @actor, @second ].map { |user| -> { Books::SignOff.withdraw!(user: user, company: @company, id: copy.id, reason: "Practice", seen_token: token) } })
    expect(results.grep(BooksSignedEntry).size).to eq(1)
    expect(results.grep(Books::Write::Conflict).sole.message).to include("already withdrawn")
  end

  it "keeps one of two first answers, and one of two changes to the same answer" do
    save = lambda do |user, key, expected|
      -> { Books::AccountChoices.save!(user: user, company: @company, key: key, treatment: "use_account", account_id: @accounts[:cash].id, expected_id: expected) }
    end
    current = BooksAccountChoice.current.find_by!(company: @company, choice_key: "category:net_pay")
    { "category:wages_bonus" => nil, "category:net_pay" => current.id }.each do |key, expected|
      results = together(save.call(@actor, key, expected), save.call(@second, key, expected))
      expect(results.grep(BooksAccountChoice).size).to eq(1)
      expect(results.grep(Books::Write::Conflict).sole.message).to eq(Books::AccountChoices::STALE)
      expect(BooksAccountChoice.current.where(company: @company, choice_key: key).count).to eq(1)
    end
  end

  it "signs what was shown or nothing when someone changes an answer at the same moment" do
    period = simple_books_run
    entry = books_entries(period).sole
    other = books_account("New checking", "asset")
    signed, changed = together(-> { sign_books_entry!(period, entry: entry) }, -> { choose_books_account("category:net_pay", other) })
    expect(changed).to be_a(BooksAccountChoice)
    if signed.is_a?(BooksSignedEntry)
      expect(signed.fingerprint).to eq(entry.fingerprint)
    else
      expect(signed).to have_attributes(class: Books::Write::Conflict, message: Books::SignOff::CHANGED)
    end
  end

  it "keeps one complete batch when two people save the same choice" do
    choices = [ [ @actor, "wages_overtime" ], [ @second, "wages_salary" ] ].map do |user, key|
      lambda do
        Books::BulkAccountChoices.save!(user: user, company: @company, choices: [
          { key: "category:#{key}", treatment: "use_account", new_account: { name: user.name, account_type: "expense" } },
          { key: "category:wages_bonus", treatment: "use_account", account_id: @accounts[:wages].id }
        ])
      end
    end
    results = together(*choices)
    saved = results.grep(Array).sole
    expect(results.grep(Books::BulkAccountChoices::RowError).sole).to have_attributes(row: 1, status: :conflict)
    expect(BooksAccountChoice.where(company: @company).count).to eq(5)
    expect(BooksAccount.where(company: @company).count).to eq(4)
    expect(BooksAccount.find(saved.first.account_id).name).to eq(saved.first.chosen_by.name)
  end

  # Runs the job in a thread and waits until it is stuck behind a lock.
  def start_blocked(&job)
    thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { TenantScope.with_company(@company.id) { job.call } }
    rescue StandardError => error
      error
    end
    waiting = "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
    Timeout.timeout(10) { sleep 0.05 until ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(waiting) }.to_i.positive? }
    thread
  end

  it "says payroll changed when a correction commits while the sign-off waits" do
    period = simple_books_run
    entry = books_entries(period).sole
    signing = nil
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(hashtextextended('books:#{@company.id}', 0))")
      signing = start_blocked do
        Books::SignOff.sign!(user: @actor, company: @company, pay_period_id: period.id, kind: entry.kind, source_id: entry.source_id, fingerprint: entry.fingerprint)
      end
      period.payroll_items.sole.payroll_item_earnings.sole.update_columns(category: "overtime")
    end
    result = Timeout.timeout(20) { signing.value }
    expect(result).to have_attributes(status: "payroll_changed", signed: BooksSignedEntry.sole)
    expect(Books::PaydayEntries.entry_json(result)[:message]).to eq("Payroll changed after this was signed")
  end

  # Stopping demo access locks the firm, then the client. A books change that
  # held the client while waiting for the firm would deadlock with it.
  it "takes the firm before the client, as an admin override does" do
    adding = nil
    ActiveRecord::Base.transaction do
      OrganizationLock.acquire!(@company.organization_id, mode: "FOR UPDATE")
      adding = start_blocked { Books::Accounts.create!(user: @actor, company: @company, attrs: { name: "Savings", account_type: "asset" }) }
      ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '5s'")
      expect { Company.lock.find(@company.id) }.not_to raise_error
    end
    expect(Timeout.timeout(20) { adding.value }).to be_a(BooksAccount)
  end

  # A sign-off never locks the pay period. It does share the client's row for
  # the short save, as any insert about the client does.
  it "does not wait for a pay period that payroll has locked" do
    period = simple_books_run
    entry = books_entries(period).sole
    locked = Queue.new
    release = Queue.new
    payroll = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActiveRecord::Base.transaction do
          PayPeriod.lock.find(period.id)
          locked << true
          release.pop
        end
      end
    end
    Timeout.timeout(10) { locked.pop }
    expect(Timeout.timeout(10) { sign_books_entry!(period, entry: entry) }).to be_a(BooksSignedEntry)
  ensure
    release << true
    payroll&.join(10)
  end

  it "lets only one of two people downloading at once take the same entry as new, and only one retry a refusal" do
    period = simple_books_run
    copy = sign_books_entry!(period)
    initial_token = Books::Exports.summary_for(@company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)

    results = together(*[ @actor, @second ].map do |user|
      -> { Books::Exports.export!(user: user, company: @company, edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: initial_token } ]) }
    end)
    winner = results.grep(Books::Exports::Download).sole
    loser = results.grep(Books::Exports::AlreadyExported).sole
    expect(loser.message).to include(winner.batch.downloaded_by_name, "PR-0001")
    expect(BooksExportBatch.where(company: @company).count).to eq(1)
    expect(BooksExportBatchEntry.where(company: @company, re_export: false).count).to eq(1)

    Books::Exports.update_import_status!(
      user: @actor, company: @company, batch_id: winner.batch.id,
      entries: [ { signed_entry_id: copy.id, status: "refused", note: "Account mismatch" } ]
    )
    refused_token = Books::Exports.summary_for(@company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)
    retry_results = together(*[ @actor, @second ].map do |user|
      -> { Books::Exports.export!(user: user, company: @company, edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: refused_token } ], retry_batch_id: winner.batch.id) }
    end)
    expect(retry_results.grep(Books::Exports::Download).size).to eq(1)
    expect(retry_results.grep(Books::Exports::AlreadyExported).size).to eq(1)
    expect(BooksExportBatch.where(company: @company).count).to eq(2)
  end

  it "returns no file and names the payday when payroll changes while export waits for the lock" do
    period = simple_books_run(0) # pay_date 2026-01-08
    copy = sign_books_entry!(period)
    initial_token = Books::Exports.summary_for(@company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)
    exporting = nil
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(hashtextextended('books:#{@company.id}', 0))")
      exporting = start_blocked do
        Books::Exports.export!(user: @actor, company: @company, edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: initial_token } ])
      end
      period.payroll_items.sole.payroll_item_earnings.sole.update_columns(category: "overtime")
    end
    result = Timeout.timeout(20) { exporting.value }
    expect(result).to be_a(Books::Exports::PayrollChanged)
    expect(result.message).to include("Jan 8, 2026 payday")
    expect(BooksExportBatchEntry.where(company: @company).sole.import_status).to eq("not_sent")
    expect(Books::Exports.summary_for(@company, [ copy.id ]).fetch(copy.id)).to include(export_status: "not_exported", export_count: 0)
  end
end
