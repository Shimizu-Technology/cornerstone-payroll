# frozen_string_literal: true

# Posted payrolls and a client set up for accounting entries. Synthetic
# people and round amounts only. Needs `company` and `actor`.
module BooksPayrollHelpers
  def open_books_switch!(target = company, by: actor)
    CompanyModuleSwitch.create!(company: target, key: ModuleSwitch::ACCOUNTING_ENTRIES_KEY, turned_on_at: Time.current, turned_on_by: by)
  end

  def books_run(date = 0, **attributes)
    start = Date.new(2026, 1, 1) + date
    create(:pay_period, :committed, company: company, start_date: start, end_date: start + 6, pay_date: start + 7, **attributes)
  end

  def books_paycheck(period, earnings: { "regular" => 100 }, employee: nil, **attributes)
    employee ||= create(:employee, company: period.company)
    item = create(:payroll_item, pay_period: period, employee: employee, employment_type: employee.employment_type,
      **{ gross_pay: 100, net_pay: 100 }.merge(attributes))
    earnings.each { |category, amount| item.payroll_item_earnings.create!(category: category, label: category.humanize, amount: amount) }
    item
  end

  def books_deduction(item, kind, amount, category: "post_tax", label: kind.humanize, loan: nil)
    type = DeductionType.create!(company: item.company, name: label, category: category, sub_category: kind)
    item.payroll_item_deductions.create!(deduction_type: type, category: category, amount: amount, label: label, employee_loan: loan)
  end

  def post_books_run!(period)
    PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
  end

  # $100 of wages, $20 of income tax, $80 take-home.
  def simple_books_run(date = 0, **attributes)
    books_run(date).tap do |period|
      books_paycheck(period, withholding_tax: 20, total_deductions: 20, net_pay: 80, **attributes)
      post_books_run!(period)
    end
  end

  def void_books_run!(period, **options)
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
      pay_period: period, actor: actor, reason: "Practice void", **options)
  end

  def books_account(name, type = "expense", **attributes)
    BooksAccount.create!(company: company, name: name, account_type: type, created_by: actor, **attributes)
  end

  def choose_books_account(key, account, treatment: "use_account", expense: nil)
    before = BooksAccountChoice.current.find_by(company_id: company.id, choice_key: key)
    Books::AccountChoices.save!(user: actor, company: company, key: key, treatment: treatment, account_id: account.id,
      expense_account_id: expense&.id, expected_id: before&.id)
  end

  # The three accounts a simple run needs.
  def match_simple_accounts!
    {
      wages: books_account("Payroll:Wages", number: "6000"), tax: books_account("Guam withholding", "liability"),
      cash: books_account("Payroll checking", "asset")
    }.tap do |accounts|
      choose_books_account("category:wages_regular", accounts[:wages])
      choose_books_account("category:guam_income_tax_withheld", accounts[:tax])
      choose_books_account("category:net_pay", accounts[:cash])
    end
  end

  def books_entries(period, user: actor)
    service = Books::PaydayEntries.new(user: user, company: company)
    service.resolve(service.payroll(period.id))
  end

  def sign_books_entry!(period, entry: books_entries(period).first, user: actor, **overrides)
    Books::SignOff.sign!(user: user, company: company, pay_period_id: period.id, kind: entry.kind, source_id: entry.source_id,
      fingerprint: entry.fingerprint, **overrides).signed
  end

  # A client login or an employee of the client. Saved without the check that
  # a demo only invites approved addresses.
  def books_login(role, target = company, **attributes)
    build(:user, company: target, role: role, **attributes).tap do |user|
      user.save!(validate: false)
      CompanyAssignment.create!(user: user, company: target) if role == "client"
    end
  end

  def books_sql_during
    statements = []
    observer = ->(*, payload) { statements << payload.fetch(:sql) unless payload[:cached] || payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { yield }
    statements
  end
end
