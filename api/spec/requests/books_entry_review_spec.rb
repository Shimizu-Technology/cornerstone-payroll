# frozen_string_literal: true

require "rails_helper"

# What the accounting entries page shows: totals by account with the people
# behind them, the questions' names, and what to work on next. Synthetic data only.
RSpec.describe "Books entry review", type: :request do
  include EmployeeLinkHelpers
  include BooksPayrollHelpers

  let(:company) { create(:company, demo: true, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "accountant", clerk_id: "user_books_staff", name: "Sample Signer") }
  let(:suri) { create(:employee, company: company, first_name: "Suri", middle_name: nil, last_name: "Example") }
  let(:milo) { create(:employee, company: company, first_name: "Milo", middle_name: nil, last_name: "Practice") }

  before { open_books_switch! }

  def fetch(path, user: actor, **params)
    get "/api/v1/admin/books/#{path}", params: params, headers: bearer(user.clerk_id).merge("X-Company-Id" => company.id.to_s)
    response.parsed_body
  end

  def detail(period)
    fetch("entries/#{period.id}").tap { expect(response).to have_http_status(:ok) }
  end

  def questions(period)
    body = detail(period)
    expect(body["refused_reason"]).to be_nil
    body["account_setup"].first["items"]
  end

  # Answers every open question with an account of a type it takes.
  def answer_everything!(period)
    questions(period).each_with_index do |item, index|
      treatment, types = item["treatments"].first
      account = books_account("Account #{index} for #{period.id}", types&.first || "liability")
      expense = books_account("Expense #{index} for #{period.id}") if treatment == "employer_contribution"
      choose_books_account(item["key"], account, treatment: treatment, expense: expense)
    end
  end

  def corrected_paycheck(period, original, **attributes)
    books_paycheck(period, employee: original.employee, correction_for_payroll_item: original, correction_reason: "Practice correction",
      calculation_context_snapshot: { "corrective_paycheck" => { "component_ledger_version" => 1 } }, **attributes)
  end

  def correction_run(original, date = 14)
    books_run(date, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: original)
  end

  # $40 of wages and $10 of tax taken back, so $30 to get back.
  def takes_pay_back(original)
    correction_run(original.pay_period).tap do |period|
      corrected_paycheck(period, original, earnings: { "regular" => -40 }, gross_pay: -40, net_pay: -30, total_deductions: -10, withholding_tax: -10)
      post_books_run!(period)
    end
  end

  def void_paycheck!(item)
    item.employee.ytd_totals_for(item.pay_period.pay_date.year).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: item.pay_period.pay_date.year).add_payroll_item!(item)
    ReversePaycheckService.call(payroll_item: item, actor: actor, reason: "Practice reversal")
  end

  def two_person_run(date = 0)
    books_run(date).tap do |period|
      books_paycheck(period, employee: suri, withholding_tax: 20, social_security_tax: 10, employer_social_security_tax: 10,
        total_deductions: 30, net_pay: 70, check_number: "#{date}01")
      books_paycheck(period, employee: milo, withholding_tax: 20, total_deductions: 20, net_pay: 80, check_number: "#{date}02")
      post_books_run!(period)
    end
  end

  def paycheck_of(period, employee)
    period.payroll_items.find_by!(employee: employee)
  end

  # Each side of the account rows is the sum of the saved lines on that side.
  def expect_totals_to_match(shown)
    lines, accounts = shown.values_at("lines", "accounts")
    expect(lines).not_to be_empty
    sum = ->(rows, side) { rows.sum { |line| line["side"] == side ? line["amount_cents"] : 0 } }
    parts = ->(rows) { rows.map { |line| line.values_at("description", "side", "amount_cents") } }
    expect(accounts.sum { |row| row["debit_cents"] }).to eq(sum.call(lines, "debit")).and eq(shown["debit_cents"])
    expect(accounts.sum { |row| row["credit_cents"] }).to eq(sum.call(lines, "credit")).and eq(shown["credit_cents"])
    accounts.each do |row|
      rows = lines.select { |line| line.dig("account", "id") == row.dig("account", "id") }
      expect(parts.call(row["lines"])).to eq(parts.call(rows))
      expect(row.values_at("debit_cents", "credit_cents")).to eq([ sum.call(rows, "debit"), sum.call(rows, "credit") ])
    end
  end

  describe "totals by account" do
    runs = {
      "a normal payday" => -> { two_person_run },
      "a correction that takes pay back" => -> { takes_pay_back(paycheck_of(two_person_run, milo)) },
      "a bonus" => lambda do
        books_run(7, run_purpose: "bonus").tap do |period|
          books_paycheck(period, employee: suri, earnings: { "bonus" => 500 }, gross_pay: 500, bonus: 500, withholding_tax: 110, total_deductions: 110, net_pay: 390)
          post_books_run!(period)
        end
      end,
      "one voided paycheck" => -> { two_person_run.tap { |period| void_paycheck!(paycheck_of(period, suri)) } },
      "a whole voided payday" => -> { two_person_run.tap { |period| void_books_run!(period) } }
    }
    runs.each do |name, make|
      it "match the lines to the cent, before and after signing, for #{name}" do
        period = instance_exec(&make)
        detail(period)["entries"].each { |entry| expect_totals_to_match(entry) }
        answer_everything!(period)
        count = books_entries(period).size
        count.times { |index| sign_books_entry!(period, entry: books_entries(period)[index]) }

        body = detail(period)
        expect(body["summaries"].pluck("status")).to eq([ "signed" ] * count)
        body["entries"].each do |entry|
          expect_totals_to_match(entry)
          expect_totals_to_match(entry["signed"])
        end
      end
    end

    it "show both sides of an account that has both, and the person, purpose and amount behind each line" do
      period = two_person_run
      everything = books_account("Payroll clearing", "liability")
      questions(period).each { |item| choose_books_account(item["key"], everything) }
      choose_books_account("category:wages_regular", books_account("Wages expense", number: "6000"))

      wages, clearing = detail(period)["entries"].sole["accounts"]
      expect(wages).to include("account" => include("name" => "Wages expense", "number" => "6000"), "debit_cents" => 20_000, "credit_cents" => 0)
      expect(wages["lines"]).to contain_exactly(
        { "description" => "Regular wages", "side" => "debit", "amount_cents" => 10_000, "person" => "Suri Example" },
        { "description" => "Regular wages", "side" => "debit", "amount_cents" => 10_000, "person" => "Milo Practice" }
      )
      expect(clearing).to include("debit_cents" => 1_000, "credit_cents" => 21_000)
    end

    it "look names up when the page is read, and never save them" do
      period = two_person_run
      answer_everything!(period)
      copy = sign_books_entry!(period)
      saved = copy.attributes
      milo.update!(last_name: "Renamed")
      people = detail(period)["entries"].sole["signed"]["accounts"].flat_map { |row| row["lines"].pluck("person") }.uniq
      expect(people).to contain_exactly("Suri Example", "Milo Renamed")

      void_paycheck!(paycheck_of(period, suri))
      reversal = books_entries(period).last
      post "/api/v1/admin/books/entries/#{period.id}/sign", as: :json, headers: bearer(actor.clerk_id).merge("X-Company-Id" => company.id.to_s),
        params: { kind: reversal.kind, source_id: reversal.source_id, fingerprint: reversal.fingerprint }
      expect(response).to have_http_status(:created)
      rows = BooksSignedEntry.all.to_a + AuditLog.where("action LIKE 'books%'").to_a
      expect(rows.map { |row| row.attributes.to_json }.join + response.body).not_to match(/Suri|Milo|Renamed/)
      expect(copy.reload.attributes).to eq(saved)
      expect(detail(period)["summaries"].pluck("status")).to eq(%w[signed signed])
    end
  end

  it "gives a withdrawn copy its own totals by account and the person on its void" do
    period = two_person_run
    answer_everything!(period)
    copies = [ sign_books_entry!(period) ]
    void_paycheck!(paycheck_of(period, suri))
    copies << sign_books_entry!(period, entry: books_entries(period).last)
    copies.reverse_each do |copy|
      token = Books::Exports.summary_for(company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)
      Books::SignOff.withdraw!(user: actor, company: company, id: copy.id, reason: "Practice", seen_token: token)
    end

    withdrawn = detail(period)["withdrawn"].index_by { |copy| copy["kind"] }
    expect(withdrawn.transform_values { |copy| copy["person"] }).to eq("payday" => nil, "paycheck_reversal" => "Suri Example")
    withdrawn.each_value { |copy| expect_totals_to_match(copy) }
  end

  it "loads only the parts of a person's record that make up the name" do
    period = two_person_run
    contractor = create(:employee, :contractor, company: company, first_name: "Ari", middle_name: nil, last_name: "Sample", business_name: "Sample Repairs")
    lines = [ { "source_ids" => { "employee_id" => contractor.id } }, { "source_ids" => { "employee_id" => suri.id } } ]
    expect(Books::EntryReview.names(company, [ lines ])).to eq(contractor.id => "Ari Sample (Sample Repairs)", suri.id => "Suri Example")

    read = books_sql_during { detail(period) }.grep(/FROM "employees"/).sole
    expect(read[/SELECT (.+) FROM "employees"/, 1].scan(/"employees"\."(\w+)"/).flatten)
      .to match_array(%w[id first_name middle_name last_name business_name employment_type])
  end

  describe "who and what an entry is" do
    it "names the person on a void of one paycheck, in the list's status and the entry" do
      period = two_person_run
      void_paycheck!(paycheck_of(period, suri))
      answer_everything!(period)
      sign_books_entry!(period)
      sign_books_entry!(period, entry: books_entries(period).last)

      body = detail(period)
      expect(fetch("entries/#{period.id}", summary: true)["entries"].map { |row| row.values_at("kind", "person") })
        .to eq([ [ "payday", nil ], [ "paycheck_reversal", "Suri Example" ] ])
      expect(body["summaries"].pluck("person")).to eq([ nil, "Suri Example" ])
      expect(body["entries"].last["signed"]["person"]).to eq("Suri Example")
      void_books_run!(period)
      expect(fetch("entries/#{period.id}", summary: true)["entries"].last).to include("kind" => "payroll_void", "person" => nil)
    end

    it "says correction or bonus only when the run records it" do
      original = two_person_run
      correction = takes_pay_back(paycheck_of(original, milo))
      bonus = books_run(21, run_purpose: "bonus")
      tips = books_run(28, run_purpose: "off_cycle_tips", includes_base_salary: false)
      again = books_run(35, correction_status: "correction", source_pay_period: original)
      expect(fetch("entries")["paydays"].to_h { |row| row.values_at("id", "run_type") })
        .to eq(original.id => nil, correction.id => "correction", bonus.id => "bonus", tips.id => nil, again.id => "correction")
    end
  end

  describe "questions" do
    def field(name, kind, category, treatment, **attributes)
      PayrollFieldDefinition.create!(company: company, name: name, kind: kind, category: category, tax_treatment: treatment, **attributes)
    end

    def use_field(item, definition, amount)
      item.payroll_item_field_entries.create!(payroll_field_definition: definition, label: definition.name, kind: definition.kind,
        category: definition.category, tax_treatment: definition.tax_treatment, amount: amount)
    end

    def withhold(item, definition, amount)
      deduction = books_deduction(item, definition.category, amount, label: definition.name)
      use_field(item, definition, amount).tap { |entry| PayrollComponentMirrors.record!(entry, deduction) }.save!
    end

    def varied_run
      books_run.tap do |period|
        loan = EmployeeLoan.create!(company: company, employee: suri, name: "Laptop advance", tracking_mode: "recurring_no_balance",
          payment_amount: 10, first_deduction_date: period.pay_date)
        item = books_paycheck(period, employee: suri, loan_payment: 10, total_deductions: 50, net_pay: 130, non_taxable_pay: 40,
          custom_deductions: [ { label: "Dues: north", amount: 5 } ])
        books_deduction(item, "loan", 10, label: "Loan", loan: loan)
        withhold(item, field("Child support", "deduction", "child_support", "post_tax_deduction", payee_name: "Sample Support Office, Inc."), 15)
        withhold(item, field("Garnishment", "deduction", "garnishment", "post_tax_deduction"), 20)
        use_field(item, field("Phone allowance", "addition", "phone", "non_taxable_addition"), 40)
        item.payroll_item_earnings.create!(category: "non_taxable", label: "Phone allowance", amount: 40)
        item.payroll_item_earnings.create!(category: "reimbursement", label: "Mileage", amount: 40)
        books_paycheck(period, employee: create(:employee, :contractor, company: company), earnings: { "contract_fee" => 100 })
        post_books_run!(period)
      end
    end

    it "ask about pay to get back in terms of who was overpaid, and call it the same thing in the Accounts tab" do
      period = takes_pay_back(paycheck_of(two_person_run, milo))
      item = questions(period).find { |row| row["key"] == "negative_net_pay" }
      expect(item).to include("label" => "Pay to get back", "suggestion" => "Employee advances", "new_account_type" => "asset",
        "overpaid" => { "people" => 1, "person" => "Milo Practice", "cents" => 3_000 })

      choose_books_account("negative_net_pay", books_account("Employee advances", "asset"))
      expect(fetch("choices")["choices"].sole["label"]).to eq("Pay to get back")
    end

    it "give the number of people and the total when several were overpaid" do
      original = two_person_run
      period = correction_run(original)
      original.payroll_items.each { |item| corrected_paycheck(period, item, earnings: { "regular" => -40 }, gross_pay: -40, net_pay: -40) }
      post_books_run!(period)
      expect(questions(period).find { |row| row["key"] == "negative_net_pay" }["overpaid"]).to eq("people" => 2, "person" => nil, "cents" => 8_000)
    end

    it "suggest fitting accounts, group untaxed pay, name the payee and use the same names as the Accounts tab" do
      period = varied_run
      items = questions(period)
      expect(items.to_h { |item| [ item["label"], item.values_at("group", "suggestion", "new_account_type") ] }).to include(
        "Contractor fees" => [ "Wages", "Contract labor", "expense" ],
        "Phone allowance" => [ "Untaxed pay to people", "Reimbursements", nil ],
        "Mileage" => [ "Untaxed pay to people", "Reimbursements", nil ],
        "Child support · Sample Support Office, Inc." => [ "Loans and other deductions", "Child support payable", "liability" ],
        "Garnishment" => [ "Loans and other deductions", "Garnishments payable", "liability" ],
        "Laptop advance" => [ "Loans and other deductions", nil, nil ],
        "Dues: north" => [ "Loans and other deductions", "Payroll deductions payable", nil ]
      )
      expect(items.find { |item| item["label"] == "Dues: north" }["suggested_type"]).to eq("liability")

      answer_everything!(period)
      expect(fetch("choices")["choices"].to_h { |choice| choice.values_at("key", "label") }).to eq(items.to_h { |item| item.values_at("key", "label") })
    end

    it "fall back to the paycheck's own words when a key lost its label" do
      period = books_run
      label = "#{"Dues " * 250}north"
      books_paycheck(period, total_deductions: 5, net_pay: 95, custom_deductions: [ { label: label, amount: 5 } ])
      post_books_run!(period)
      item = questions(period).find { |row| row["key"].include?("sha256:") }
      expect(item["label"]).to eq(label)
      choose_books_account(item["key"], books_account("Dues", "liability"))
      expect(fetch("choices")["choices"].sole["label"]).to eq("Other deduction")
    end

    it "leave out payroll's own wording on a deduction type it made from a field" do
      names = [ "Payroll Field: Union dues (Other)", "Payroll Field Other: Union dues", "Uniform (Shirts)" ]
      keys = names.map { |name| "deduction_type:#{DeductionType.create!(company: company, name: name, category: "post_tax", sub_category: "other").id}:post_tax:other" }
      labels = Books::ChoiceLabels.new(company, keys)
      expect(keys.map { |key| labels.label(key) }).to eq([ "Union dues", "Union dues", "Uniform (Shirts)" ])
    end

    it "never take a name from another client's records" do
      other = create(:company, organization: company.organization)
      loan = EmployeeLoan.create!(company: other, employee: create(:employee, company: other), name: "Another client's loan",
        tracking_mode: "recurring_no_balance", payment_amount: 10, first_deduction_date: Date.new(2026, 1, 1))
      type = DeductionType.create!(company: other, name: "Another client's deduction", category: "post_tax", sub_category: "other")
      keys = [ "loan:#{loan.id}", "deduction_type:#{type.id}:post_tax:other" ]
      labels = Books::ChoiceLabels.new(company, keys)
      expect(keys.map { |key| labels.label(key) }).to eq([ "Loan repayment", "Other deduction" ])
    end
  end

  describe "what to sign next" do
    def waiting
      fetch("entries/unsigned")["entries"].map { |row| [ row.dig("payday", "id"), row["kind"] ] }
    end

    def listed
      fetch("entries/unsigned")["entries"].last.values_at("source_id", "date")
    end

    it "lists unsigned paydays and voids, oldest first, dated as their entries are" do
      newer = two_person_run(14)
      older = two_person_run
      create(:pay_period, company: company)
      expect(waiting).to eq([ [ older.id, "payday" ], [ newer.id, "payday" ] ])
      expect(fetch("entries/unsigned")["entries"].first["payday"]).to include("pay_date" => older.pay_date.iso8601, "run_type" => nil)

      answer_everything!(older)
      sign_books_entry!(older)
      expect(waiting).to eq([ [ newer.id, "payday" ] ])
      void_paycheck!(paycheck_of(older, suri))
      expect(waiting).to eq([ [ newer.id, "payday" ], [ older.id, "paycheck_reversal" ] ])
      reversal = books_entries(older).last
      expect(listed).to eq([ reversal.source_id, reversal.date ])

      sign_books_entry!(older, entry: reversal)
      void_books_run!(older, acknowledge_later_runs: true)
      expect(waiting).to eq([ [ newer.id, "payday" ], [ older.id, "payroll_void" ] ])
      void = books_entries(older).last
      expect(listed).to eq([ void.source_id, void.date ])
      copy = sign_books_entry!(older, entry: void)
      expect(waiting).to eq([ [ newer.id, "payday" ] ])
      token = Books::Exports.summary_for(company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)
      Books::SignOff.withdraw!(user: actor, company: company, id: copy.id, reason: "Practice", seen_token: token)
      expect(waiting).to eq([ [ newer.id, "payday" ], [ older.id, "payroll_void" ] ])
    end

    it "stays a fixed number of queries as paydays add up, and stops at its limit" do
      stub_const("Books::UnsignedEntries::LIMIT", 3)
      two_person_run
      waiting
      small = books_sql_during { expect(waiting.size).to eq(1) }
      4.times { |index| two_person_run(7 + index * 7) }
      large = books_sql_during { expect(waiting.size).to eq(3) }
      expect(large.size).to eq(small.size)
    end
  end

  it "reads names in a fixed number of queries for 60 people" do
    sizes = [ [ 0, 2 ], [ 14, 60 ] ].map do |date, people|
      period = books_run(date)
      people.times { books_paycheck(period, withholding_tax: 20, total_deductions: 20, net_pay: 80) }
      post_books_run!(period)
      detail(period)
      statements = books_sql_during do
        expect(detail(period)["entries"].sole["accounts"].sum { |row| row["lines"].size }).to eq(people * 3)
      end
      expect(statements.grep(/FROM "employees"/).size).to eq(1)
      statements.size
    end
    expect(sizes.uniq.size).to eq(1), "#{sizes.inspect} queries for 2 and 60 people"
  end

  describe "who gets nothing new" do
    around do |example|
      saved = ENV[DemoOutbound::ENV_KEY]
      ENV[DemoOutbound::ENV_KEY] = "client@books-demo.example,employee@books-demo.example"
      example.run
    ensure
      ENV[DemoOutbound::ENV_KEY] = saved
    end

    let!(:period) { two_person_run.tap { |run| void_paycheck!(paycheck_of(run, suri)) } }
    let(:paths) { [ "entries/#{period.id}", "entries/#{period.id}?summary=true", "entries/unsigned", "choices" ] }

    it "is every other login, with no names in the answer" do
      sibling = create(:company, organization: company.organization)
      {
        other_client: create(:user, company: sibling, role: "accountant", clerk_id: "user_books_sibling"),
        other_firm: create(:user, role: "admin", clerk_id: "user_books_outsider"),
        client_login: books_login("client", client_access_level: "manager", email: "client@books-demo.example", clerk_id: "user_books_client"),
        employee: books_login("employee", email: "employee@books-demo.example", clerk_id: "user_books_employee")
      }.to_a.product(paths).each do |(who, user), path|
        fetch(path, user: user)
        expect(response.status).to eq(403), "#{who} got #{response.status} from #{path}"
        expect(response.body).not_to match(/Suri|Milo|"payday"/)
      end
    end

    it "is anyone in View as, and Sign in as reads what the client's staff read" do
      answer_everything!(period)
      entries = fetch("entries/unsigned")
      expect(entries["entries"].pluck("kind")).to eq(%w[payday paycheck_reversal])
      headers = { "X-Company-Id" => company.id.to_s }
      get "/api/v1/admin/books/entries/unsigned", headers: bearer(actor.clerk_id, act: { "sub" => "user_books_support" }).merge(headers)
      expect([ response.status, response.parsed_body ]).to eq([ 200, entries ])

      reviewer = create(:user, company: company, role: "super_admin", clerk_id: "user_books_reviewer", view_as_allowed: true)
      client = books_login("client", client_access_level: "manager", email: "client@books-demo.example", clerk_id: "user_books_client")
      support = bearer(reviewer.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge(headers)
      post "/api/v1/auth/view_as", headers: support, as: :json, params: { target_type: "client", target_id: client.id, reason: "Review the practice client." }
      expect(response).to have_http_status(:created), response.body
      support[ViewAsGrant::HEADER] = response.parsed_body.fetch("token")
      paths.each do |path|
        get "/api/v1/admin/books/#{path}", headers: support
        expect([ response.status, response.parsed_body["code"] ]).to eq([ 404, "view_as_unavailable" ]), path
        expect(response.body).not_to match(/Suri|Milo|"payday"/)
      end
    end

    it "is everyone while the switch is off" do
      admin = create(:user, company: company, role: "admin")
      ModuleSwitch.turn_off!(company, ModuleSwitch::ACCOUNTING_ENTRIES_KEY, actor: admin, expected_id: CompanyModuleSwitch.sole.id, reason: "Practice")
      paths.each do |path|
        expect(fetch(path)).to eq("code" => "module_off", "error" => "Payroll accounting entries are off for this client."), path
      end
    end
  end
end
