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
    @baseline = %w[companies organizations].index_with { |table| ActiveRecord::Base.connection.select_value("SELECT coalesce(max(id), 0) FROM #{table}").to_i }
    @company = create(:company, demo: true, auto_create_fit_check: false)
    @actor = create(:user, company: @company, name: "First Person")
    @second = create(:user, company: @company, name: "Second Person")
    open_books_switch!
    @accounts = match_simple_accounts!
  end

  # The employee factory adds its own department, company and firm, so this
  # removes everything newer than the baseline.
  after do
    connection = ActiveRecord::Base.connection
    connection.transaction do
      connection.execute("SET LOCAL session_replication_role = replica")
      companies = connection.select_values("SELECT id FROM companies WHERE id > #{@baseline.fetch("companies")}").join(",")
      connection.select_values(<<~SQL).each do |table|
        SELECT table_name FROM information_schema.columns JOIN information_schema.tables USING (table_schema, table_name)
        WHERE table_schema = current_schema() AND column_name = 'company_id' AND table_type = 'BASE TABLE'
      SQL
        connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id IN (#{companies})")
      end
      connection.execute("DELETE FROM companies WHERE id > #{@baseline.fetch("companies")}")
      connection.execute("DELETE FROM organizations WHERE id > #{@baseline.fetch("organizations")}")
    end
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

    results = together(*[ @actor, @second ].map { |user| -> { Books::SignOff.withdraw!(user: user, company: @company, id: copy.id, reason: "Practice") } })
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

  # A sign-off must not wait for, or block, payroll work on the same client.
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
end
