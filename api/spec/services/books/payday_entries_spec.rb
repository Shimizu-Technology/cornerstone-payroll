# frozen_string_literal: true

require "rails_helper"

RSpec.describe Books::PaydayEntries do
  include BooksPayrollHelpers

  let(:company) { create(:company, demo: true, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "admin") }

  before { open_books_switch! }

  def line(entry, category)
    entry.lines.find { |row| row["category"] == category }
  end

  it "asks for each account once, then is ready with the accounts on its lines" do
    period = books_run
    2.times { books_paycheck(period, withholding_tax: 20, total_deductions: 20, net_pay: 80) }
    post_books_run!(period)

    entry = books_entries(period).sole
    expect(entry.status).to eq("not_ready")
    expect(entry.missing.pluck(:message)).to eq([
      "Choose an account for Regular wages.", "Choose an account for Guam income tax withheld.", "Choose an account for Take-home pay."
    ])
    expect(entry.missing.first).to include(key: "category:wages_regular", treatments: %w[use_account])

    accounts = match_simple_accounts!
    entry = books_entries(period).sole
    expect(entry).to have_attributes(status: "ready", missing: [], kind: "payday", source_id: period.id, debit_cents: 20_000, credit_cents: 20_000)
    expect(line(entry, "wages_regular")).to include("description" => "Regular", "side" => "debit", "amount_cents" => 10_000, "treatment" => "use_account",
      "account" => { "id" => accounts[:wages].id, "name" => "Payroll:Wages", "number" => "6000", "type" => "expense" })
    expect(line(entry, "net_pay")).to include("description" => "Take-home pay", "side" => "credit", "amount_cents" => 8_000)
  end

  it "uses a side's own account before the category's, with the side taken before any reversal" do
    period = simple_books_run
    match_simple_accounts!
    other = books_account("Wages paid", "expense")
    choose_books_account("category:wages_regular:debit", other)
    choose_books_account("category:wages_regular:credit", books_account("Wages taken back", "expense"))
    sign_books_entry!(period)
    void_books_run!(period)

    payday, reversal = books_entries(period)
    expect([ line(payday, "wages_regular"), line(reversal, "wages_regular") ].map { |row| [ row["side"], row["account"]["name"] ] })
      .to eq([ [ "debit", "Wages paid" ], [ "credit", "Wages paid" ] ])
  end

  it "matches employer tax expense and payable separately" do
    period = books_run
    books_paycheck(period, social_security_tax: 10, employer_social_security_tax: 10, total_deductions: 10, net_pay: 90)
    post_books_run!(period)
    choose_books_account("category:social_security_employer_expense", books_account("Payroll taxes"))
    choose_books_account("category:social_security_employer", books_account("FICA owed", "liability"))

    entry = books_entries(period).sole
    expect(line(entry, "social_security_employer_expense")["account"]["name"]).to eq("Payroll taxes")
    expect(line(entry, "social_security_employer")["account"]["name"]).to eq("FICA owed")
    expect(entry.missing.pluck(:key)).to eq(%w[category:wages_regular category:social_security_employee category:net_pay])
  end

  it "asks an open question in plain words, and puts an employer contribution's answer on both lines" do
    period = books_run
    item = books_paycheck(period, total_deductions: 5, net_pay: 95)
    books_deduction(item, "garnishment", 5)
    books_deduction(item, "benefit", 12, category: "employer_contribution")
    post_books_run!(period)
    match_simple_accounts!

    entry = books_entries(period).sole
    garnishment, benefit = entry.missing
    expect(garnishment[:message]).to eq("Garnishment: Which account should this deduction go to? Use the one for whoever it's owed to.")
    expect(benefit).to include(treatments: %w[employer_contribution], message: /\ABenefit: Which expense and payable accounts/)

    choose_books_account(garnishment[:key], books_account("Garnishments owed", "liability"))
    choose_books_account(benefit[:key], books_account("Benefits owed", "liability"), treatment: "employer_contribution", expense: books_account("Benefits"))
    entry = books_entries(period).sole
    expect(entry.status).to eq("ready")
    expect(line(entry, "benefit_employer_expense")["account"]["name"]).to eq("Benefits")
    expect(line(entry, "benefit_employer")["account"]["name"]).to eq("Benefits owed")
  end

  it "uses one answer about a phone allowance for the next payday too" do
    field = PayrollFieldDefinition.create!(company: company, name: "Phone allowance", kind: "addition", category: "phone",
      tax_treatment: "non_taxable_addition")
    match_simple_accounts!
    first, second = [ 0, 7 ].map do |date|
      books_run(date).tap do |period|
        item = books_paycheck(period, net_pay: 140, earnings: { "regular" => 100 })
        item.payroll_item_field_entries.create!(payroll_field_definition: field, label: field.name, kind: "addition", category: "phone",
          tax_treatment: "non_taxable_addition", amount: 40)
        item.payroll_item_earnings.create!(category: "non_taxable", label: field.name, amount: 40)
        post_books_run!(period)
      end
    end
    question = books_entries(first).sole.missing.sole
    expect(question).to include(treatments: %w[reimbursement_claim new_expense], message: /\APhone allowance: Is this an existing/)
    expect(Books::ChoiceLabels.new(company, [ question[:key] ]).label(question[:key])).to eq("Phone allowance")
    choose_books_account(question[:key], books_account("Phone expense"), treatment: "new_expense")

    [ first, second ].each do |period|
      entry = books_entries(period).sole
      expect(entry.status).to eq("ready")
      expect(line(entry, "untaxed_pay")).to include("amount_cents" => 4_000, "account" => include("name" => "Phone expense"))
    end
  end

  it "can answer a question about a very long typed label" do
    period = books_run
    labels = %w[a b].map { |last| "#{"Dues " * 200}#{last}" }
    books_paycheck(period, total_deductions: 10, net_pay: 90, custom_deductions: labels.map { |label| { label: label, amount: 5 } })
    post_books_run!(period)
    match_simple_accounts!
    accounts = labels.map { |label| books_account("Dues #{label.last}", "liability") }

    missing = books_entries(period).sole.missing
    expect(missing.size).to eq(2)
    accounts.each { |account| choose_books_account(missing.find { |row| row[:message].include?("Dues #{account.name.last}:") }[:key], account) }
    entry = books_entries(period).sole
    expect(entry.status).to eq("ready")
    expect(entry.lines.select { |row| row["label"].in?(labels) }.to_h { |row| [ row["label"], row["account"]["id"] ] }).to eq(labels.zip(accounts.map(&:id)).to_h)
  end

  it "says so when a matched account was retired" do
    period = simple_books_run
    cash = match_simple_accounts![:cash]
    Books::Accounts.update!(user: actor, company: company, id: cash.id, attrs: { active: false }, expected_lock_version: cash.lock_version)

    entry = books_entries(period).sole
    expect(entry.status).to eq("not_ready")
    expect(entry.missing.pluck(:message)).to eq([ "Payroll checking is retired. Choose another account for Take-home pay." ])
  end

  it "shows tips, and ties the entry to the register and the posted liabilities" do
    period = books_run
    books_paycheck(period, earnings: { "regular" => 100, "tips" => 50, "non_taxable" => 10 }, gross_pay: 150, reported_tips: 50, tips_paid_out: 30,
      non_taxable_pay: 10, withholding_tax: 20, social_security_tax: 10, employer_social_security_tax: 10, total_deductions: 60, net_pay: 100)
    post_books_run!(period)

    service = described_class.new(user: actor, company: company)
    payroll = service.payroll(period.id)
    expect(payroll.tie_outs[:tips]).to eq(reported_cents: 5_000, already_paid_cents: 3_000, in_paychecks_cents: 2_000)
    expect(payroll.tie_outs[:register].map { |check| [ check.key, check.payroll_cents, check.entry_cents, check.ties? ] }).to eq([
      [ "gross_pay", 15_000, 15_000, true ], [ "total_deductions", 6_000, 6_000, true ], [ "net_pay", 10_000, 10_000, true ]
    ])
    expect(payroll.tie_outs[:liabilities].map { |check| [ check.key, check.payroll_cents, check.entry_cents ] }).to eq([
      [ "guam_income_tax_withheld", 2_000, 2_000 ], [ "social_security_employee", 1_000, 1_000 ], [ "social_security_employer", 1_000, 1_000 ]
    ])
  end

  it "ties a tracked loan to its recorded payment, and stops when they differ" do
    period = books_run
    item = books_paycheck(period, loan_payment: 30, total_deductions: 30, net_pay: 70)
    loan = EmployeeLoan.create!(company: company, employee: item.employee, name: "Practice advance",
      tracking_mode: "recurring_no_balance", payment_amount: 30, first_deduction_date: period.pay_date)
    books_deduction(item, "loan", 30, loan: loan)
    post_books_run!(period)
    match_simple_accounts!
    choose_books_account("loan:#{loan.id}", books_account("Advances", "asset"), treatment: "company_advance")

    entry = books_entries(period).sole
    expect(entry.loans.sole).to have_attributes(payroll_cents: 0, entry_cents: 3_000)
    expect(entry.missing.pluck(:message)).to eq([ "Loan: the amount in this entry doesn't match the loan record." ])

    LoanTransaction.create!(employee_loan: loan, transaction_type: "payment", amount: 30, transaction_date: period.pay_date, pay_period: period, payroll_item: item)
    entry = books_entries(period).sole
    expect(entry.loans.sole).to be_ties
    expect(entry.status).to eq("ready")
  end

  # Payroll can find the loan only when it finalizes, after the deduction was calculated.
  it "uses the loan a recorded payment names, and stops for a payment with no line" do
    period = books_run
    item = books_paycheck(period, loan_payment: 30, total_deductions: 30, net_pay: 70)
    row = books_deduction(item, "loan", 30)
    loan = lambda do |name, type|
      EmployeeLoan.create!(company: company, employee: item.employee, name: name, tracking_mode: "recurring_no_balance", payment_amount: 30,
        first_deduction_date: period.pay_date, deduction_type: type)
    end
    first = loan.call("First advance", row.deduction_type)
    pay = ->(to) { LoanTransaction.create!(employee_loan: to, transaction_type: "payment", amount: 30, transaction_date: period.pay_date, pay_period: period, payroll_item: item) }
    payment = pay.call(first)
    post_books_run!(period)
    match_simple_accounts!

    entry = books_entries(period).sole
    expect(entry.missing.pluck(:key)).to eq([ "loan:#{first.id}" ])
    choose_books_account("loan:#{first.id}", books_account("Advances", "asset"), treatment: "company_advance")
    entry = books_entries(period).sole
    expect(entry.status).to eq("ready")
    expect(line(entry, "loan")["source_ids"]).to include("employee_loan_id" => first.id)
    expect(entry.loans.sole).to have_attributes(payroll_cents: 3_000, entry_cents: 3_000)

    other = loan.call("Second advance", nil)
    pay.call(other)
    entry = books_entries(period).sole
    expect(entry.status).to eq("not_ready")
    expect(entry.missing.pluck(:message)).to eq([ "Second advance: payroll recorded a loan payment that isn't in this entry." ])

    payment.destroy!
    expect(books_entries(period).sole.missing.pluck(:key)).to eq([ "loan:#{other.id}" ])
  end

  # Older payrolls could cap a payment at the loan's balance, below its deduction.
  it "never gives a payment to another loan's deduction because the amounts match" do
    period = books_run
    item = books_paycheck(period, loan_payment: 80, total_deductions: 80, net_pay: 20)
    capped = books_deduction(item, "loan", 50, label: "Nearly repaid")
    books_deduction(item, "loan", 30, label: "Unrelated")
    loan = EmployeeLoan.create!(company: company, employee: item.employee, name: "Nearly repaid", tracking_mode: "recurring_no_balance", payment_amount: 50,
      first_deduction_date: period.pay_date, deduction_type: capped.deduction_type)
    LoanTransaction.create!(employee_loan: loan, transaction_type: "payment", amount: 30, transaction_date: period.pay_date, pay_period: period, payroll_item: item)
    post_books_run!(period)
    match_simple_accounts!
    advances = books_account("Advances", "asset")
    books_entries(period).sole.missing.pluck(:key).compact.each { |key| choose_books_account(key, advances, treatment: "company_advance") }

    entry = books_entries(period).sole
    expect(entry.lines.select { |row| row["category"] == "loan" }.map { |row| row["source_ids"]["employee_loan_id"] }).to eq([ nil, nil ])
    expect(entry.status).to eq("not_ready")
    expect(entry.missing.pluck(:message)).to eq([ "Nearly repaid: payroll recorded a loan payment that isn't in this entry." ])
  end

  it "asks again when the account an answer uses changes to a type it can't use" do
    period = books_run
    item = books_paycheck(period, loan_deduction: 30, loan_payment: 30, total_deductions: 30, net_pay: 70)
    books_deduction(item, "benefit", 12, category: "employer_contribution")
    post_books_run!(period)
    match_simple_accounts!
    advances = books_account("Advances", "asset")
    benefits = books_account("Benefits")
    choose_books_account("loan:loan_deduction:#{item.id}", advances, treatment: "company_advance")
    choose_books_account(books_entries(period).sole.missing.sole[:key], books_account("Benefits owed", "liability"), treatment: "employer_contribution", expense: benefits)
    expect(books_entries(period).sole.status).to eq("ready")

    { advances => "liability", benefits => "income" }.each do |account, type|
      Books::Accounts.update!(user: actor, company: company, id: account.id, attrs: { account_type: type }, expected_lock_version: account.lock_version)
    end
    entry = books_entries(period).sole
    expect(entry.status).to eq("not_ready")
    expect(entry.missing.pluck(:message)).to contain_exactly(
      "Advances is now of type liability, and this needs asset. Choose another account for Loan deduction.",
      "Benefits is now of type income, and this needs expense. Choose another account for Benefit."
    )
  end

  it "has nothing to sign for a payroll with no amounts" do
    period = books_run
    books_paycheck(period, earnings: {}, gross_pay: 0, net_pay: 0)
    post_books_run!(period)

    expect(books_entries(period).sole.missing.pluck(:message)).to eq([ "This payroll has no amounts to book." ])
  end

  it "waits for the payday to be signed before a void's entry, then reverses the accounts that were signed" do
    period = simple_books_run
    accounts = match_simple_accounts!
    void_books_run!(period)
    _payday, reversal = books_entries(period)
    expect(reversal).to have_attributes(kind: "payroll_void", status: "not_ready")
    expect(reversal.missing.pluck(:message)).to eq([ "Sign the payday entry first, so this reverses the same accounts." ])

    sign_books_entry!(period)
    choose_books_account("category:net_pay", books_account("New checking", "asset"))
    payday, reversal = books_entries(period)
    expect(payday.status).to eq("signed")
    expect(reversal.status).to eq("ready")
    expect(line(reversal, "net_pay")).to include("side" => "debit", "amount_cents" => 8_000, "account" => include("id" => accounts[:cash].id))
  end

  # A pre-tax and a post-tax "Dues" of the same amount, each with its own account.
  def dues_run(*treatments)
    books_run.tap do |period|
      books_paycheck(period, total_deductions: 30, net_pay: 70, payroll_adjustments: treatments.map { |treatment| { label: "Dues", treatment: treatment, amount: 15 } })
      post_books_run!(period)
      match_simple_accounts!
    end
  end

  it "reverses each of two lines alike in label and amount to the account it was signed with" do
    period = dues_run("pre_tax_deduction", "post_tax_deduction")
    books_entries(period).sole.missing.pluck(:key).each_with_index { |key, index| choose_books_account(key, books_account("Dues #{index}", "liability")) }
    payday = sign_books_entry!(period)
    void_books_run!(period)

    accounts = ->(lines) { lines.select { |row| row["label"] == "Dues" }.to_h { |row| [ row["choice_key"], row["account"]["name"] ] } }
    reversal = books_entries(period).last
    expect(reversal.status).to eq("ready")
    expect(accounts.call(reversal.lines)).to eq(accounts.call(payday.lines))
    expect(accounts.call(reversal.lines).values).to contain_exactly("Dues 0", "Dues 1")
  end

  it "refuses to reverse when two signed lines are the same but for their account" do
    period = dues_run("post_tax_deduction", "post_tax_deduction")
    choose_books_account(books_entries(period).sole.missing.sole[:key], books_account("Dues", "liability"))
    entry = books_entries(period).sole
    lines = entry.lines.map(&:deep_dup)
    lines.reverse.find { |row| row["label"] == "Dues" }["account"]["name"] = "Somewhere else"
    BooksSignedEntry.create!(company: company, pay_period_id: period.id, kind: "payday", source_id: period.id, revision: 1, entry_date: entry.date,
      lines: lines, debit_cents: entry.debit_cents, credit_cents: entry.credit_cents, fingerprint: entry.fingerprint,
      payroll_fingerprint: entry.payroll_fingerprint, signed_by: actor, signed_by_name: actor.name)
    void_books_run!(period)

    reversal = books_entries(period).last
    expect(reversal.status).to eq("not_ready")
    expect(reversal.missing.pluck(:message).sole).to include("look the same but use different accounts")
  end

  it "keeps a fixed number of queries for a 60-person payroll and writes nothing" do
    match_simple_accounts!
    counts = [ [ 0, 2 ], [ 14, 60 ] ].map do |date, people|
      period = books_run(date)
      people.times { books_paycheck(period, withholding_tax: 20, total_deductions: 20, net_pay: 80) }
      post_books_run!(period)
      statements = books_sql_during do
        expect(books_entries(period).sole).to have_attributes(status: "ready", debit_cents: people * 10_000, credit_cents: people * 10_000)
      end
      expect(statements.grep(/\b(?:INSERT INTO|UPDATE|DELETE FROM|FOR SHARE)\b/i)).to be_empty
      statements.grep(/\bSELECT\b/i).size
    end
    expect(counts.uniq.size).to eq(1), "#{counts.inspect} queries for 2 and 60 people"
    expect(counts.first).to be < 50
  end

  # Payroll must never call into a client's accounting.
  it "is not used anywhere in payroll's own code" do
    own = %r{/(?:services/books/|models/books_|controllers/api/v1/admin/books/)}
    users = Dir[Rails.root.join("app/**/*.rb")].reject { |path| path.match?(own) }.select { |path| File.read(path).gsub(/^\s*#.*/, "").match?(/\bBooks::|\bBooks(?:Account|Signed)/) }
    expect(users.map { |path| Pathname(path).relative_path_from(Rails.root).to_s }).to eq([ "app/services/audit_tracked_models.rb" ])
  end
end
