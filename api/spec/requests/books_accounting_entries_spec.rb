# frozen_string_literal: true

require "rails_helper"

# Books step 1, part B1: every endpoint, for the right people and for
# everyone who must get nothing. Synthetic data only.
RSpec.describe "Books accounting entries", type: :request do
  include EmployeeLinkHelpers
  include BooksPayrollHelpers

  let(:company) { create(:company, demo: true, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "accountant", clerk_id: "user_books_staff", name: "Sample Signer") }
  let(:period) { simple_books_run }
  let(:base) { "/api/v1/admin/books" }

  # Logins that work, so a refusal below is about the page and not the sign-in.
  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "client@books-demo.example,employee@books-demo.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  def headers(user = actor, target = company)
    bearer(user.clerk_id).merge("X-Company-Id" => target.id.to_s)
  end

  def call(method, path, user: actor, target: company, **params)
    method == :get ? get("#{base}/#{path}", params: params, headers: headers(user, target)) :
      public_send(method, "#{base}/#{path}", params: params, headers: headers(user, target), as: :json)
    response.parsed_body
  end

  # Every endpoint, with values that would work for the client's own staff.
  def endpoints
    account = books_account("Payroll checking", "asset")
    match_simple = { kind: "payday", source_id: period.id, fingerprint: "0" * 64 }
    copy = signed_copy!
    [
      [ :get, "accounts", {} ], [ :post, "accounts", { name: "New", account_type: "asset" } ],
      [ :patch, "accounts/#{account.id}", { name: "Renamed", lock_version: 0 } ],
      [ :get, "choices", {} ], [ :get, "choices/history", { key: "category:net_pay" } ],
      [ :post, "choices", { key: "category:net_pay", treatment: "use_account", account_id: account.id } ],
      [ :post, "choices/bulk", { choices: [ { key: "category:net_pay", treatment: "use_account", account_id: account.id } ] } ],
      [ :get, "entries", {} ], [ :get, "entries/unsigned", {} ],
      [ :get, "entries/#{period.id}", {} ], [ :post, "entries/#{period.id}/sign", match_simple ],
      [ :post, "signed_entries/#{copy.id}/withdraw", { reason: "Wrong account" } ]
    ]
  end

  def signed_copy!
    BooksSignedEntry.create!(company: company, pay_period_id: period.id, kind: "payday", source_id: period.id, revision: 1,
      entry_date: period.pay_date, lines: [ { side: "debit" }, { side: "credit" } ], debit_cents: 100, credit_cents: 100,
      fingerprint: "a" * 64, payroll_fingerprint: "b" * 64, signed_by: actor, signed_by_name: actor.name)
  end

  def books_rows
    [ BooksAccount, BooksAccountChoice, BooksSignedEntry, BooksSignedEntryEvent ].map { |model| model.order(:id).map(&:attributes) }
  end

  it "goes from empty to a signed entry and back, with one audit entry for each change" do
    open_books_switch!
    period
    ids = { "Wages" => "expense", "Guam withholding" => "liability", "Payroll checking" => "asset" }.to_h do |name, type|
      body = call(:post, "accounts", name: name, account_type: type)
      expect(response).to have_http_status(:created)
      [ name, body.dig("account", "id") ]
    end
    expect(call(:get, "accounts")["accounts"].pluck("name")).to eq([ "Guam withholding", "Payroll checking", "Wages" ])
    call(:patch, "accounts/#{ids["Wages"]}", name: "Payroll:Wages", number: "6000", lock_version: 0)
    expect(response.parsed_body["account"]).to include("name" => "Payroll:Wages", "number" => "6000", "active" => true, "lock_version" => 1)

    missing = call(:get, "entries/#{period.id}")["entries"].sole["missing"]
    missing.pluck("key").zip(ids.values).each do |key, id|
      call(:post, "choices", key: key, treatment: "use_account", account_id: id, expected_id: nil)
      expect(response).to have_http_status(:created)
    end
    body = call(:get, "choices")
    expect(body["categories"]).to include("key" => "category:net_pay", "label" => "Take-home pay")
    expect(body["choices"].map { |row| [ row["key"], row["account"]["name"], row["chosen_by"] ] }).to include([ "category:net_pay", "Payroll checking", "Sample Signer" ])

    body = call(:get, "entries/#{period.id}")
    entry = body["entries"].sole
    expect(body).to include("refused_reason" => nil, "tips" => { "reported_cents" => 0, "already_paid_cents" => 0, "in_paychecks_cents" => 0 }, "withdrawn" => [])
    expect(body["register"]).to include("key" => "gross_pay", "label" => "Gross pay", "payroll_cents" => 10_000, "entry_cents" => 10_000, "ties" => true)
    expect(entry).to include("status" => "ready", "debit_cents" => 10_000, "credit_cents" => 10_000, "signed" => nil)

    call(:post, "entries/#{period.id}/sign", **entry.slice("kind", "source_id", "fingerprint").symbolize_keys)
    expect(response).to have_http_status(:created)
    signed = response.parsed_body["signed"]
    expect(response.parsed_body).to include("status" => "signed", "message" => nil)
    expect(signed).to include("signed_by" => "Sample Signer", "fingerprint" => entry["fingerprint"], "lines" => entry["lines"], "event" => nil)
    call(:post, "entries/#{period.id}/sign", **entry.slice("kind", "source_id", "fingerprint").symbolize_keys)
    expect([ response.status, response.parsed_body["error"] ]).to eq([ 409, "Sample Signer already signed this entry." ])

    call(:post, "signed_entries/#{signed["id"]}/withdraw", reason: "")
    expect([ response.status, response.parsed_body["error"] ]).to eq([ 422, "Enter a reason of up to 500 characters." ])
    call(:post, "signed_entries/#{signed["id"]}/withdraw", reason: "Wrong account", seen_token: signed["seen_token"])
    expect(response.parsed_body.dig("signed", "event")).to include("type" => "withdrawn", "reason" => "Wrong account", "by" => "Sample Signer")
    body = call(:get, "entries/#{period.id}")
    expect([ body["entries"].sole["status"], body["withdrawn"].sole["id"] ]).to eq([ "ready", signed["id"] ])

    first = call(:get, "choices/history", key: "category:net_pay")["choices"].sole
    call(:post, "choices", key: "category:net_pay", treatment: "use_account", account_id: ids["Wages"], expected_id: first["id"])
    expect(call(:get, "choices/history", key: "category:net_pay")["choices"].map { |row| row["account"]["name"] }).to eq([ "Payroll:Wages", "Payroll checking" ])

    expect(AuditLog.where(company: company).where("action LIKE 'books%'").group(:action).count).to eq(
      "books_account#create" => 3, "books_account#update" => 1, "books_account_choice#create" => 4, "books_signed_entry#sign" => 1, "books_signed_entry#withdraw" => 1
    )
  end

  it "says payroll changed while a loan record no longer matches a signed entry, and signed again once it does" do
    open_books_switch!
    run = books_run
    item = books_paycheck(run, loan_payment: 30, total_deductions: 30, net_pay: 70)
    loan = EmployeeLoan.create!(company: company, employee: item.employee, name: "Practice advance", tracking_mode: "recurring_no_balance",
      payment_amount: 30, first_deduction_date: run.pay_date)
    books_deduction(item, "loan", 30, loan: loan)
    pay = -> { LoanTransaction.create!(employee_loan: loan, transaction_type: "payment", amount: 30, transaction_date: run.pay_date, pay_period: run, payroll_item: item) }
    payment = pay.call
    post_books_run!(run)
    match_simple_accounts!
    choose_books_account("loan:#{loan.id}", books_account("Advances", "asset"), treatment: "company_advance")
    entry = call(:get, "entries/#{run.id}")["entries"].sole
    expect(entry["status"]).to eq("ready")

    # The loan record changes after the save and before payroll is read again.
    allow(Books::Write).to receive(:call).and_wrap_original { |original, **args, &block| original.call(**args, &block).tap { payment.destroy! } }
    changed = { "status" => "payroll_changed", "message" => "Payroll changed after this was signed",
                "missing" => [ { "key" => nil, "message" => "Loan: the amount in this entry doesn't match the loan record.", "treatments" => [] } ] }
    expect(call(:post, "entries/#{run.id}/sign", **entry.slice("kind", "source_id", "fingerprint").symbolize_keys)).to include(changed)
    expect(response).to have_http_status(:created)
    expect(call(:get, "entries/#{run.id}")["entries"].sole).to include(changed.merge("lines" => entry["lines"]))

    pay.call
    expect(call(:get, "entries/#{run.id}")["entries"].sole).to include("status" => "signed", "message" => nil, "missing" => [])
  end

  it "answers 422 to a key too large to save" do
    open_books_switch!
    account = books_account("Dues", "liability")
    random = Random.new(1)
    key = "custom_deductions:1:" + Array.new(980) { random.rand(0x4E00..0x9FFF) }.pack("U*")
    expect(key.length).to eq(1_000)
    expect { call(:post, "choices", key: key, treatment: "use_account", account_id: account.id) }.not_to change(BooksAccountChoice, :count)
    expect([ response.status, response.parsed_body["error"] ]).to eq([ 422, "That isn't part of a payroll entry." ])
  end

  it "answers 403 module_off everywhere while the switch is off, as it is for every client" do
    endpoints.each do |method, path, params|
      expect { call(method, path, **params) }.not_to change { books_rows }
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ]), path
    end
    real = create(:company, organization: company.organization)
    expect { ModuleSwitch.turn_on!(real, ModuleSwitch::ACCOUNTING_ENTRIES_KEY, actor: create(:user, company: real, role: "super_admin"), expected_id: nil) }
      .to raise_error(ModuleSwitch::Invalid, /demo companies only/)
  end

  it "gives nothing to another client's staff, another firm, its super admin, a client login or an employee" do
    open_books_switch!
    sibling = create(:company, organization: company.organization)
    strangers = {
      other_client: create(:user, company: sibling, role: "accountant", clerk_id: "user_books_sibling"),
      other_firm: create(:user, role: "admin", clerk_id: "user_books_outsider"),
      other_firm_super: create(:user, role: "super_admin", clerk_id: "user_books_super"),
      client_login: books_login("client", client_access_level: "manager", email: "client@books-demo.example", clerk_id: "user_books_client"),
      employee: books_login("employee", email: "employee@books-demo.example", clerk_id: "user_books_employee")
    }
    endpoints.product(strangers.to_a).each do |(method, path, params), (who, user)|
      expect { call(method, path, user: user, **params) }.not_to change { books_rows }
      expect(response.status).to eq(403), "#{who} got #{response.status} from #{method} #{path}"
      expect(response.body).not_to include("Payroll checking")
    end
  end

  it "never reaches another client's records through a client the person does have" do
    open_books_switch!
    requests = endpoints
    account_id = BooksAccount.sole.id
    own = create(:company, organization: company.organization, demo: true)
    user = create(:user, company: own, role: "accountant", clerk_id: "user_books_own")
    open_books_switch!(own, by: user)

    expect(requests.to_h { |method, path, params| call(method, path, user: user, target: own, **params) && [ "#{method} #{path}", response.status ] }).to eq(
      "get accounts" => 200, "post accounts" => 201, "patch accounts/#{account_id}" => 404, "get choices" => 200, "get choices/history" => 200,
      "post choices" => 422, "post choices/bulk" => 422, "get entries" => 200, "get entries/unsigned" => 200,
      "get entries/#{period.id}" => 404, "post entries/#{period.id}/sign" => 404,
      "post signed_entries/#{BooksSignedEntry.sole.id}/withdraw" => 404
    )
    expect(call(:get, "accounts", user: user, target: own)["accounts"].pluck("name")).to eq([ "New" ])
    expect(call(:get, "choices", user: user, target: own)["choices"]).to eq([])
    expect(call(:get, "entries", user: user, target: own)["paydays"]).to eq([])
    expect(call(:get, "entries/unsigned", user: user, target: own)["entries"]).to eq([])
    expect(BooksSignedEntryEvent.count).to eq(0)
  end

  it "requires a signed-in person" do
    %w[entries entries/unsigned].each do |path|
      get "#{base}/#{path}"
      expect(response).to have_http_status(:unauthorized)
    end
    post "#{base}/choices/bulk", params: { choices: [] }, as: :json
    expect(response).to have_http_status(:unauthorized)
  end

  it "lists committed paydays newest first and checks the status separately" do
    open_books_switch!
    recent = Array.new(11) { |index| simple_books_run(index * 14) }.reverse
    create(:pay_period, company: company, start_date: recent.first.end_date + 1, end_date: recent.first.end_date + 14, pay_date: recent.first.pay_date + 14)

    first = call(:get, "entries")
    expect(first).to include("page" => 1, "has_next_page" => true)
    expect(first["paydays"].pluck("id")).to eq(recent.first(10).map(&:id))
    expect(first["paydays"].first).to include("take_home_cents" => 8_000, "pay_date" => recent.first.pay_date.iso8601)
    expect(call(:get, "entries", page: 2)).to include("page" => 2, "has_next_page" => false, "paydays" => [ hash_including("id" => recent.last.id) ])

    expect(call(:get, "entries/#{recent.first.id}", summary: true)["entries"]).to contain_exactly(hash_including("status" => "needs_accounts"))
    match_simple_accounts!
    signed = sign_books_entry!(recent.first)
    void_books_run!(recent.first)
    status = call(:get, "entries/#{recent.first.id}", summary: true)
    expect(status["entries"]).to match([
      hash_including("kind" => "payday", "status" => "signed", "signed_by" => actor.name, "signed_at" => signed.created_at.iso8601),
      hash_including("kind" => "payroll_void", "status" => "ready")
    ])
  end

  it "keeps the list and one status read bounded for 60 people" do
    open_books_switch!
    one = simple_books_run
    sixty = books_run(14)
    60.times { books_paycheck(sixty, withholding_tax: 20, total_deductions: 20, net_pay: 80) }
    post_books_run!(sixty)
    match_simple_accounts!
    call(:get, "entries")
    call(:get, "entries/#{one.id}", summary: true)

    list_sql = books_sql_during { expect(call(:get, "entries")["paydays"].first["take_home_cents"]).to eq(480_000) }
    expect(list_sql.grep(/FROM "(?:payroll_items|pay_periods)"/).size).to eq(2)
    small = books_sql_during { call(:get, "entries/#{one.id}", summary: true) }
    large = books_sql_during { expect(call(:get, "entries/#{sixty.id}", summary: true)["entries"].sole["status"]).to eq("ready") }
    expect(large.size).to be <= small.size + 3
  end

  it "rolls back every choice, account and activity when a row fails" do
    open_books_switch!
    payroll = period
    missing = call(:get, "entries/#{payroll.id}")["account_setup"].sole["items"]
    wage = missing.find { |row| row["label"] == "Regular wages" }
    expect(wage).to include("amounts" => { "debit" => 10_000 }, "new_account_type" => "expense")
    first = { key: wage.fetch("key"), treatment: "use_account", new_account: { name: "Wages expense", account_type: "expense" } }
    other = create(:company, organization: company.organization, demo: true)
    other_account = BooksAccount.create!(company: other, name: "Other account", account_type: "asset", created_by: actor)
    bad = { key: "category:net_pay", treatment: "use_account", account_id: other_account.id }
    expect { call(:post, "choices/bulk", choices: [ first, bad ]) }.not_to change {
      [ books_rows, AuditLog.where(company: company, action: %w[books_account#create books_account_choice#create]).count ]
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("row" => 1, "error" => "Choose one of this client's active accounts.")

    second = first.merge(key: "category:wages_overtime")
    result = call(:post, "choices/bulk", choices: [ first, second ])
    expect(response).to have_http_status(:created)
    expect(result["choices"].size).to eq(2)
    expect(result["choices"].pluck("account").pluck("id").uniq).to eq([ BooksAccount.where(company: company).sole.id ])
    expect(AuditLog.where(company: company, action: "books_account_choice#create").count).to eq(2)
  end

  describe "replacing retired accounts from a payday" do
    before { open_books_switch! }

    def retire(account)
      call(:patch, "accounts/#{account.id}", active: false, lock_version: account.lock_version)
      expect(response).to have_http_status(:ok)
    end

    def save_replacement(payroll, row, **accounts)
      call(:post, "choices/bulk", choices: [ row.slice("key", "expected_id").merge(accounts) ])
      expect(response).to have_http_status(:created)
      expect(call(:get, "entries/#{payroll.id}")["summaries"].sole["status"]).to eq("ready")
    end

    it "replaces the account shared by separately named wage lines in one row" do
      payroll = books_run
      [ "Kitchen - Regular", "Front Desk - Regular" ].each do |label|
        item = books_paycheck(payroll, withholding_tax: 20, total_deductions: 20, net_pay: 80)
        item.payroll_item_earnings.sole.update!(label: label)
      end
      post_books_run!(payroll)
      retire(match_simple_accounts![:wages])

      detail = call(:get, "entries/#{payroll.id}")
      row = detail["account_setup"].sole["items"].sole
      expect(row).to include("label" => "Regular wages", "amounts" => { "debit" => 20_000 })
      expect(row["messages"]).to match_array([ "Payroll:Wages is retired. Choose another account for Kitchen - Regular.",
        "Payroll:Wages is retired. Choose another account for Front Desk - Regular." ])
      expect(detail["entries"].sole["lines"].select { |line| line["category"] == "wages_regular" }.pluck("description"))
        .to match_array([ "Regular wages · Kitchen - Regular", "Regular wages · Front Desk - Regular" ])
      save_replacement(payroll, row, treatment: "use_account", account_id: books_account("Current wages").id)
    end

    [ true, false ].each do |retire_payable|
      it "replaces a contribution when #{retire_payable ? 'both accounts are' : 'only the expense account is'} retired" do
        payroll = books_run
        item = books_paycheck(payroll, withholding_tax: 20, total_deductions: 20, net_pay: 80)
        books_deduction(item, "benefit", 12, category: "employer_contribution", label: "Health plan")
        post_books_run!(payroll)
        match_simple_accounts!
        question = call(:get, "entries/#{payroll.id}")["account_setup"].sole["items"].sole
        payable = books_account("Benefits owed", "liability")
        expense = books_account("Benefits expense")
        choose_books_account(question.fetch("key"), payable, treatment: "employer_contribution", expense: expense)
        retire(expense)
        retire(payable) if retire_payable

        row = call(:get, "entries/#{payroll.id}")["account_setup"].sole["items"].sole
        expect(row).to include("amounts" => { "debit" => 1200, "credit" => 1200 })
        expected_messages = [ "Benefits expense is retired. Choose another account for Health plan." ]
        expected_messages << "Benefits owed is retired. Choose another account for Health plan." if retire_payable
        expect(row["messages"]).to match_array(expected_messages)
        payable = books_account("Current benefits owed", "liability") if retire_payable
        save_replacement(payroll, row, treatment: "employer_contribution", account_id: payable.id,
          expense_account_id: books_account("Current benefits expense").id)
      end
    end
  end

  describe "reusing a new account in a bulk save" do
    before { open_books_switch! }

    def tax_row(category, number)
      { key: "category:#{category}", treatment: "use_account",
        new_account: { name: "Payroll taxes payable", account_type: "liability", number: number } }
    end

    it "ignores account number case, uses a number supplied by one row, and ignores an unrelated expense account" do
      rows = [ tax_row("guam_income_tax_withheld", "L-200"), tax_row("medicare_employee", "l-200"),
               tax_row("social_security_employee", "") ]
      rows.first[:new_expense_account] = { name: "Unused expense", account_type: "expense" }

      result = call(:post, "choices/bulk", choices: rows)
      expect(response).to have_http_status(:created)
      expect(result["choices"].pluck("account").pluck("id").uniq).to eq([ BooksAccount.where(company: company).sole.id ])
      expect(result["choices"].pluck("account").pluck("number")).to eq([ "L-200" ] * 3)
    end

    it "reports the second distinct number on its row and saves nothing" do
      rows = [ tax_row("guam_income_tax_withheld", ""), tax_row("medicare_employee", "L-200"),
               tax_row("social_security_employee", "L-300") ]

      expect { call(:post, "choices/bulk", choices: rows) }.not_to change { books_rows }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("row" => 2, "error" => "Use the same number each time you enter this account.")
    end

    it "points to the row that supplied a number an existing account uses" do
      books_account("Other payable", "liability", number: "L-200")
      rows = [ tax_row("guam_income_tax_withheld", ""), tax_row("medicare_employee", "l-200") ]

      expect { call(:post, "choices/bulk", choices: rows) }.not_to change { books_rows }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("row" => 1, "error" => Books::Accounts::TAKEN)
    end

    it "points to the second row that supplied a shared number for a different new account" do
      different = tax_row("medicare_employee", "L-200")
      different[:new_account][:name] = "Other payable"
      rows = [ tax_row("guam_income_tax_withheld", ""), different, tax_row("social_security_employee", "l-200") ]

      expect { call(:post, "choices/bulk", choices: rows) }.not_to change { books_rows }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("row" => 2, "error" => Books::Accounts::TAKEN)
    end

    it "points to the row that supplied an invalid number" do
      rows = [ tax_row("guam_income_tax_withheld", ""), tax_row("medicare_employee", "1" * 51) ]

      expect { call(:post, "choices/bulk", choices: rows) }.not_to change { books_rows }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("row" => 1, "error" => /Number is too long/)
    end
  end

  it "distinguishes stale account or choice writes from a taken account name or number" do
    open_books_switch!
    account = books_account("Payroll expense", number: "6000")
    taken = books_account("Other expense", number: "6010")
    path = "accounts/#{account.id}"

    expect(call(:patch, path, name: "Payroll wages", lock_version: 7)).to eq("error" => Books::Accounts::STALE, "code" => "stale")
    expect(response).to have_http_status(:conflict)
    expect(call(:patch, path, name: taken.name, lock_version: 0)).to eq("error" => Books::Accounts::TAKEN)
    expect(response).to have_http_status(:conflict)
    expect(call(:patch, path, number: taken.number, lock_version: 0)).to eq("error" => Books::Accounts::TAKEN)
    expect(response).to have_http_status(:conflict)
    call(:patch, path, name: "Payroll wages", lock_version: 0)
    expect(response).to have_http_status(:ok)

    key = "category:wages_regular"
    choose_books_account(key, account)
    call(:post, "choices/bulk", choices: [ { key: key, treatment: "use_account", account_id: taken.id } ])
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to eq("row" => 0, "error" => Books::AccountChoices::STALE, "code" => "stale")
  end

  it "says why a payroll can't make an entry, and 404 for one that isn't there" do
    open_books_switch!
    draft = create(:pay_period, company: company)
    expect(call(:get, "entries/#{draft.id}")).to include("refused_reason" => "Only finalized payroll can make an accounting entry.", "entries" => [], "register" => nil)
    expect(response).to have_http_status(:ok)
    call(:get, "entries/0")
    expect(response).to have_http_status(:not_found)
  end
end
