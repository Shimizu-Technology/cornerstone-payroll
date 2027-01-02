# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Books accounts and choices" do
  include BooksPayrollHelpers

  let(:company) { create(:company, demo: true, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "admin") }

  before { open_books_switch! }

  def add(**attrs)
    Books::Accounts.create!(user: actor, company: company, attrs: attrs)
  end

  def update(account, version: account.lock_version, **attrs)
    Books::Accounts.update!(user: actor, company: company, id: account.id, attrs: attrs, expected_lock_version: version)
  end

  describe Books::Accounts do
    it "adds, renames, retires and restores an account, with an audit entry for each" do
      account = add(name: " Expenses:Payroll:Wages ", number: "6000", account_type: "expense")
      expect(account).to have_attributes(name: "Expenses:Payroll:Wages", number: "6000", created_by: actor)
      update(account, name: "Expenses:Wages", number: "")
      expect(account.reload).to have_attributes(name: "Expenses:Wages", number: nil)
      update(account, active: false)
      expect(account.reload).to be_retired
      expect(account.retired_by).to eq(actor)
      add(name: "Expenses:Wages", account_type: "expense")
      expect { update(account.reload, active: true) }.to raise_error(Books::Write::Conflict, Books::Accounts::TAKEN)

      logs = AuditLog.where(company: company, record_type: "BooksAccount", record_id: account.id).order(:id)
      expect(logs.pluck(:action)).to eq(%w[books_account#create books_account#update books_account#update])
      expect(logs.second.metadata).to include("changed_fields" => %w[name number], "before_values" => { "number" => "6000" }, "after_values" => { "number" => nil })
    end

    # The books keep the name. The log says which account by ID and number.
    it "keeps an account's name out of the activity log, since it can be a person's" do
      account = add(name: "Employee advances:Sample Person", number: "1300", account_type: "asset")
      update(account, name: "Employee advances:Other Sample")
      choice = Books::AccountChoices.save!(user: actor, company: company, key: "category:net_pay", treatment: "use_account", account_id: account.id)
      logs = AuditLog.where(company: company).where("action LIKE 'books%'").order(:id)
      expect(logs.pluck(:subject_name)).to eq([ "Account ID #{account.id}, number 1300" ] * 3)
      expect(logs.second.metadata).to include("changed_fields" => [ "name" ])
      expect(logs.last.metadata["after_values"]).to eq("treatment" => "use_account", "account_id" => account.id, "account_number" => "1300")
      expect(logs.to_json).not_to match(/Sample|Employee advances/)
      expect(Books::AccountChoices.json(choice)[:account]).to include(name: "Employee advances:Other Sample")

      changes = AuditChanges.new
      changes.track(account.reload.tap { |row| row.update!(name: "Employee advances:Third Sample") }, "updated")
      expect(changes.take(company_id: company.id, organization_id: company.organization_id).to_json).not_to include("Sample")
    end

    it "refuses a taken name or number, a wrong type, an empty name and a stale edit" do
      account = add(name: "Payroll checking", number: "1000", account_type: "asset")
      expect { add(name: "payroll CHECKING", account_type: "asset") }.to raise_error(Books::Write::Conflict, Books::Accounts::TAKEN)
      expect { add(name: "Savings", number: "1000", account_type: "asset") }.to raise_error(Books::Write::Conflict, Books::Accounts::TAKEN)
      expect { add(name: "Savings", account_type: "bank") }.to raise_error(Books::Write::Invalid, /must be asset, liability/)
      expect { add(name: " ", account_type: "asset") }.to raise_error(Books::Write::Invalid, /Name can't be blank/)
      expect { add(name: "Two\nlines", account_type: "asset") }.to raise_error(Books::Write::Invalid, /line breaks/)
      update(account, name: "Checking")
      expect { update(account, version: 0, name: "Other") }.to raise_error(Books::Write::Conflict, Books::Accounts::STALE)
      expect { update(account, version: nil, name: "Other") }.to raise_error(Books::Write::Conflict, Books::Accounts::STALE)
    end
  end

  describe Books::AccountChoices do
    let(:expense) { books_account("Wages") }
    let(:liability) { books_account("Owed", "liability") }

    def save(key, account, treatment: "use_account", **options)
      described_class.save!(user: actor, company: company, key: key, treatment: treatment, account_id: account.id, **options)
    end

    it "keeps the old answer as history and only the newest as current" do
      first = save("category:wages_regular", expense)
      expect { save("category:wages_regular", liability) }.to raise_error(Books::Write::Conflict, described_class::STALE)
      second = save("category:wages_regular", liability, expected_id: first.id)
      expect { save("category:wages_regular", expense, expected_id: first.id) }.to raise_error(Books::Write::Conflict, described_class::STALE)

      expect(BooksAccountChoice.current.where(company: company).sole).to eq(second)
      expect(second).to have_attributes(replaces_choice: first, chosen_by: actor)
      expect(first.reload.account).to eq(expense)
      expect(AuditLog.where(action: "books_account_choice#create").order(:id).last.metadata).to include("choice" => "category:wages_regular",
        "before_values" => { "treatment" => "use_account", "account_id" => expense.id }, "after_values" => { "treatment" => "use_account", "account_id" => liability.id })
    end

    it "keeps a person and a typed label out of the activity log" do
      save("custom_deductions:987654:Court order", liability)
      save("untaxed_earning:payroll_field:987654:phone:Sample Person phone", liability, treatment: "reimbursement_claim")
      logs = AuditLog.where(action: "books_account_choice#create").order(:id)
      expect(logs.map { |log| log.metadata["choice"] }).to eq(%w[custom_deductions untaxed_earning])
      expect(logs.to_json).not_to match(/Court order|987654|Sample Person/)
    end

    it "checks the key, the treatment, the account's type and its owner" do
      asset = books_account("Advances", "asset")
      other_company = create(:company, organization: company.organization)
      foreign = BooksAccount.create!(company: other_company, name: "Theirs", account_type: "asset", created_by: actor)
      retired = books_account("Old", "asset", retired_at: Time.current, retired_by: actor)

      expect { save("category:made_up", asset) }.to raise_error(Books::Write::Invalid, /isn't part of a payroll entry/)
      expect { save("category:net_pay\0", asset) }.to raise_error(Books::Write::Invalid, /isn't part of a payroll entry/)
      expect { save("category:net_pay", asset, treatment: "new_expense") }.to raise_error(Books::Write::Invalid, /how to treat/)
      expect { save("loan:1", liability, treatment: "company_advance") }
        .to raise_error(Books::Write::Invalid, "This needs an account of type asset. Owed is liability.")
      expect { save("employer_contribution:deduction_type:1:benefit:benefit plan", liability, treatment: "employer_contribution") }
        .to raise_error(Books::Write::Invalid, /active accounts/)
      [ foreign, retired ].each do |account|
        expect { save("category:net_pay", account) }.to raise_error(Books::Write::Invalid, "Choose one of this client's active accounts.")
      end
      expect(BooksAccountChoice.count).to eq(0)
    end
  end

  describe Books::ChoiceRules do
    it "has a plain label for every category and accepts each as a key" do
      described_class::CATEGORIES.each do |category|
        expect(described_class.label(category)).to match(/\A[A-Z4][\w()%',. -]+\z/)
        expect(described_class.treatments_for("category:#{category}")).to eq(%w[use_account])
        expect(described_class.treatments_for("category:#{category}:debit")).to eq(%w[use_account])
      end
      expect(described_class::CATEGORIES).to include("wages_rounding", "wages_pto", "contractor_contract_fee", "roth_retirement_employer_expense")
      expect(described_class.treatments_for("contractor:category:net_pay")).to be_nil
    end

    it "shortens a key too long to save, keeping its fixed parts and never sharing an answer" do
      long = "\u8077" * 400
      {
        "earning:custom_earnings:1:%s" => "earning:", "custom_deductions:1:%s" => "custom_deductions:1:",
        "untaxed_earning:payroll_field:1:phone:%s" => "untaxed_earning:payroll_field:1:phone:",
        "contractor:payroll_adjustments:1:pre_tax_deduction:%s" => "contractor:payroll_adjustments:1:pre_tax_deduction:",
        "payroll_field:snapshot:1:post_tax_deduction:loan:%s" => "payroll_field:snapshot:1:post_tax_deduction:loan:",
        "payroll_field:snapshot:1:post_tax_deduction:benefit:plan:%s" => "payroll_field:snapshot:1:post_tax_deduction:benefit:",
        "deduction_type:1:post_tax:garnishment:%s" => "deduction_type:1:post_tax:garnishment:",
        "employer_contribution:payroll_field:1:benefit:%s" => "employer_contribution:payroll_field:1:benefit:",
        "employer_contribution:payroll_field:snapshot:1:benefit:plan:%s" => "employer_contribution:payroll_field:snapshot:1:benefit:"
      }.each do |pattern, start|
        short, *keys = [ "a", "#{long}a", "#{long}b" ].map { |label| described_class.bounded_key(pattern % label) }
        expect(short).to eq(pattern % "a")
        expect(keys.uniq.size).to eq(2)
        expect(keys).to all(match(/\A#{Regexp.escape(start)}sha256:[0-9a-f]{64}\z/))
        expect(described_class.treatments_for(short)).to be_present
        expect(keys.map { |key| described_class.treatments_for(key) }).to all(eq(described_class.treatments_for(short)))
        expect(described_class.bounded_key(keys.first)).not_to eq(keys.first)
      end
      expect("custom_deductions:1:#{"a" * 980}".then { |key| described_class.bounded_key(key) == key }).to be(true)
    end

    it "shows an untaxed field's label as typed" do
      label = ->(key) { Books::ChoiceLabels.new(company, [ key ]).label(key) }
      start = "untaxed_earning:payroll_field:1:phone:"
      [ "Phone allowance", "Allowance: Phone", "mileage", "401" ].each do |typed|
        expect(described_class.treatments_for(start + typed)).to eq(%w[reimbursement_claim new_expense])
        expect(label.call(start + typed)).to eq(typed)
        expect(label.call("contractor:#{start}#{typed}")).to eq(typed)
      end
      [ "untaxed_earning:12", described_class.bounded_key("#{start}#{"a" * 1000}") ].each do |key|
        expect(label.call(key)).to eq("Reimbursement or untaxed pay")
      end
    end

    # Every line Part A can make either has a category to match or a question
    # this module knows how to answer.
    it "covers every line of a payroll with every kind of earning and deduction" do
      period = books_run
      item = books_paycheck(period, earnings: {
        "regular" => 700, "overtime" => 100, "bonus" => 50, "service_charge" => 50, "other" => 100, "tips" => 100, "non_taxable" => 40
      }, gross_pay: 1_100, reported_tips: 100, tips_paid_out: 50, bonus: 50, service_charge_wages: 50, non_taxable_pay: 40, withholding_tax: 80,
        social_security_tax: 60, medicare_tax: 15, additional_medicare_tax: 5, employer_social_security_tax: 60, employer_medicare_tax: 10,
        retirement_payment: 40, roth_retirement_payment: 10, employer_retirement_match: 25, employer_roth_retirement_match: 5, loan_deduction: 10,
        loan_payment: 40, insurance_payment: 20, custom_deductions: [ { label: "Uniform", amount: 5 } ],
        payroll_adjustments: [ { label: "Pretax adjustment", treatment: "pre_tax_deduction", amount: 5 } ], total_deductions: 350, net_pay: 790)
      loan = EmployeeLoan.create!(company: company, employee: item.employee, name: "Practice advance", tracking_mode: "recurring_no_balance",
        payment_amount: 30, first_deduction_date: period.pay_date)
      books_deduction(item, "loan", 30, loan: loan)
      books_deduction(item, "insurance", 20)
      books_deduction(item, "garnishment", 25)
      books_deduction(item, "benefit", 12, category: "employer_contribution")
      match = books_deduction(item, "retirement", 25, category: "employer_contribution", label: "401(k) Employer Match")
      item.update!(calculation_context_snapshot: {
        "built_in_employer_match_mirrors" => { "version" => 1, "sources" => { "employer_retirement_match" => match.deduction_type_id } }
      })
      contractor = create(:employee, :contractor, company: company)
      books_paycheck(period, earnings: { "other" => 100 }, employee: contractor, net_pay: 90, total_deductions: 10, insurance_payment: 10)
      post_books_run!(period)

      result = Books::PayrollJournal.new(user: actor, company_id: company.id).call(pay_period_id: period.id)
      expect(result.reason).to be_nil
      lines = result.journals.sole.lines
      expect(lines.size).to be > 25
      lines.each do |line|
        key = line.choice&.key || "category:#{line.category}"
        expect(described_class.treatments_for(key)).to be_present, "nothing can be saved for #{key}"
      end
      entry = books_entries(period).sole
      expect(entry.missing.select { |row| row[:key] }).to all(include(treatments: be_present, message: match(/\S/)))
      expect(Books::PaydayEntries.new(user: actor, company: company).payroll(period.id).tie_outs.values_at(:register, :liabilities).flatten).to all(be_ties)
    end
  end
end
