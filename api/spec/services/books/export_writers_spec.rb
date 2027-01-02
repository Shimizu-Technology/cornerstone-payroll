# frozen_string_literal: true

require "rails_helper"

# Books step 1, part C: one reader, two thin file writers (QuickBooks Online
# CSV and QuickBooks Desktop IIF). Verifies cent conservation across every
# supported payroll event, golden files read back by strict Intuit-rule parsers,
# parent account paths, A/R & A/P Names, formula neutralization, IIF row safety,
# and whole-entry file splitting at Intuit's row limit. Synthetic data only.
RSpec.describe "Books QuickBooks file writers" do
  include BooksPayrollHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, demo: true, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "accountant", name: "Sample Signer") }
  let(:suri) { create(:employee, company: company, first_name: "Suri", middle_name: nil, last_name: "Example") }
  let(:milo) { create(:employee, company: company, first_name: "Milo", middle_name: nil, last_name: "Practice") }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", first_name: "Kai", middle_name: nil, last_name: "Builder",
      business_name: nil)
  end

  before { open_books_switch! }

  def two_person_run(date = 0)
    books_run(date).tap do |period|
      books_paycheck(period, employee: suri, withholding_tax: 20, social_security_tax: 10, employer_social_security_tax: 10,
        total_deductions: 30, net_pay: 70, check_number: "#{date}01")
      books_paycheck(period, employee: milo, withholding_tax: 20, total_deductions: 20, net_pay: 80, check_number: "#{date}02")
      post_books_run!(period)
    end
  end

  def void_paycheck!(item)
    item.employee.ytd_totals_for(item.pay_period.pay_date.year).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: item.pay_period.pay_date.year).add_payroll_item!(item)
    ReversePaycheckService.call(payroll_item: item, actor: actor, reason: "Practice reversal")
  end

  def answer_all_accounts!(period)
    service = Books::PaydayEntries.new(user: actor, company: company)
    entries = service.resolve(service.payroll(period.id))
    keys = entries.flat_map { |entry| entry.missing.pluck(:key) }.compact.uniq
    keys.each_with_index do |key, index|
      next if BooksAccountChoice.current.exists?(company_id: company.id, choice_key: key)

      treatment = Books::ChoiceRules.treatments_for(key).first
      types = Books::ChoiceRules::TREATMENTS[treatment]
      account = books_account("Payroll:Account #{index} #{period.id}", types&.first || "liability")
      expense = books_account("Payroll:Expense #{index} #{period.id}", "expense") if treatment == "employer_contribution"
      choose_books_account(key, account, treatment: treatment, expense: expense)
    end
  end

  def sign_all!(period)
    books_entries(period).map { |entry| sign_books_entry!(period, entry: entry) }
  end

  def export_both(copies, edition_override: nil)
    reader = Books::ExportReader.new(company: company)
    entries = reader.read(copies).each_with_index.map do |entry, index|
      entry.with(journal_number: BooksJournalNumber.format_sequence(index + 1))
    end
    {
      online: Books::QuickbooksOnlineCsv.write(entries),
      desktop: Books::QuickbooksDesktopIif.write(entries)
    }
  end

  describe "cent conservation across all payroll event types" do
    scenarios = {
      "a normal payday" => -> { two_person_run },
      "a correction that takes pay back" => lambda do
        original = two_person_run
        item = original.payroll_items.find_by!(employee: milo)
        books_run(14, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: original).tap do |period|
          books_paycheck(period, employee: milo, correction_for_payroll_item: item, correction_reason: "Practice correction",
            calculation_context_snapshot: { "corrective_paycheck" => { "component_ledger_version" => 1 } },
            earnings: { "regular" => -40 }, gross_pay: -40, net_pay: -30, total_deductions: -10, withholding_tax: -10)
          post_books_run!(period)
        end
      end,
      "a bonus" => lambda do
        books_run(7, run_purpose: "bonus").tap do |period|
          books_paycheck(period, employee: suri, earnings: { "bonus" => 500 }, gross_pay: 500, bonus: 500,
            withholding_tax: 110, total_deductions: 110, net_pay: 390)
          post_books_run!(period)
        end
      end,
      "one voided paycheck" => -> { two_person_run.tap { |period| void_paycheck!(period.payroll_items.find_by!(employee: suri)) } },
      "a whole voided payday" => -> { two_person_run.tap { |period| void_books_run!(period) } },
      "a void dated in the next year" => lambda do
        period = books_run(357) # Dec 24-30, pay_date Dec 31, 2026
        books_paycheck(period, employee: suri, withholding_tax: 20, total_deductions: 20, net_pay: 80)
        post_books_run!(period)
        travel_to(Time.find_zone!("Pacific/Guam").local(2027, 1, 5, 10, 0, 0)) do
          void_books_run!(period)
        end
        period
      end
    }

    scenarios.each do |name, build|
      it "balances debits and credits to the cent and matches signed lines for #{name}" do
        period = instance_exec(&build)
        answer_all_accounts!(period)
        copies = sign_all!(period)
        outputs = export_both(copies)

        csv_journals = QuickbooksFileParsers.parse_qbo_csv(outputs[:online].bytes)
        iif_journals = QuickbooksFileParsers.parse_qbd_iif(outputs[:desktop].bytes)

        ordered_copies = Books::ExportReader.new(company: company).order_entries(copies)
        [ csv_journals, iif_journals ].each do |parsed|
          expect(parsed.size).to eq(ordered_copies.size)
          parsed.zip(ordered_copies).each do |journal, copy|
            expect(journal.date).to eq(copy.entry_date)
            expect(journal.debit_cents).to eq(copy.debit_cents)
            expect(journal.credit_cents).to eq(copy.credit_cents)
            expect(journal.debit_cents).to eq(journal.credit_cents)
          end
        end

        if name == "a void dated in the next year"
          expect(csv_journals.map { |journal| journal.date.year }).to eq([ 2026, 2027 ])
          expect(iif_journals.map { |journal| journal.date.year }).to eq([ 2026, 2027 ])
        end
      end
    end
  end

  describe "golden files for both editions" do
    let(:golden_dir) { Rails.root.join("spec/fixtures/files/books_export_golden") }

    it "matches the golden QuickBooks Online CSV and QuickBooks Desktop IIF byte-for-byte and parses cleanly" do
      # Build a representative payday with subaccounts, contractor A/P, employee advance, and garnishment payee.
      period = books_run(0) # pay_date 2026-01-08
      suri_item = books_paycheck(period, employee: suri, withholding_tax: 20, total_deductions: 50, net_pay: 50)
      books_deduction(suri_item, "garnishment", 30, label: "Court order")
      books_paycheck(period, employee: contractor, earnings: { "contract_fee" => 250 }, gross_pay: 250, net_pay: 250)
      post_books_run!(period)
      PayrollLiabilityEntry.where(company: company, category: "garnishment").update_all(authority: "Guam Child Support Agency")

      wages = books_account("Payroll:Wages", "expense", number: "6000")
      contract_labor = books_account("Payroll:Contract Labor", "expense", number: "6050")
      taxes = books_account("Payroll Liabilities:Guam Withholding", "liability", number: "2100")
      garnishments = books_account("Payroll Liabilities:Garnishments", "liability", number: "2150")
      checking = books_account("Payroll Checking", "asset", number: "1010")
      ap = books_account("Accounts Payable", "liability", number: "2000")

      choose_books_account("category:wages_regular", wages)
      choose_books_account("category:contractor_contract_fee", contract_labor)
      choose_books_account("category:guam_income_tax_withheld", taxes)
      choose_books_account("category:net_pay", checking)
      choose_books_account("category:contractor_net_pay", ap)
      garnishment_key = books_entries(period).sole.missing.sole[:key]
      choose_books_account(garnishment_key, garnishments)

      copy = sign_books_entry!(period)
      entries = Books::ExportReader.new(company: company).read([ copy ]).map { |entry| entry.with(journal_number: "PR-0001") }

      csv_result = Books::QuickbooksOnlineCsv.write(entries, base_name: "golden-qbo")
      iif_result = Books::QuickbooksDesktopIif.write(entries, base_name: "golden-qbd")

      csv_path = golden_dir.join("quickbooks_online.csv")
      iif_path = golden_dir.join("quickbooks_desktop.iif")

      expect(csv_result.bytes.b).to eq(File.binread(csv_path))
      expect(iif_result.bytes.b).to eq(File.binread(iif_path))

      csv_parsed = QuickbooksFileParsers.parse_qbo_csv(csv_result.bytes).sole
      iif_parsed = QuickbooksFileParsers.parse_qbd_iif(iif_result.bytes).sole
      expect(csv_parsed.lines.map { |line| [ line.account, line.debit_cents, line.credit_cents, line.name ] }).to eq(
        iif_parsed.lines.map { |line| [ line.account, line.debit_cents, line.credit_cents, line.name ] }
      )
      expect(csv_parsed.lines.find { |line| line.account == "Accounts Payable" }.name).to eq("Kai Builder")
      expect(csv_parsed.lines.find { |line| line.account == "Payroll Liabilities:Garnishments" }.name).to eq("Guam Child Support Agency")
      expect(csv_parsed.lines.find { |line| line.account == "Payroll:Wages" }.name).to eq("")
    end
  end

  it "guards spreadsheet formulas in CSV and cleans tabs, line breaks and quotes in IIF" do
    tricky = create(:employee, company: company, employment_type: "contractor", first_name: "=SUM(A1)",
      middle_name: nil, last_name: %Q(O"Connor\tLine\nBreak), business_name: nil)
    period = books_run(0)
    books_paycheck(period, employee: tricky, earnings: { "contract_fee" => 100 }, gross_pay: 100, net_pay: 100)
    post_books_run!(period)

    choose_books_account("category:contractor_contract_fee", books_account("+Payroll:Contractors", "expense"))
    choose_books_account("category:contractor_net_pay", books_account("Accounts Payable", "liability"))
    copy = sign_books_entry!(period)

    entries = Books::ExportReader.new(company: company).read([ copy ]).map { |entry| entry.with(journal_number: "PR-0001") }
    csv_result = Books::QuickbooksOnlineCsv.write(entries)
    iif_result = Books::QuickbooksDesktopIif.write(entries)

    csv_journal = QuickbooksFileParsers.parse_qbo_csv(csv_result.bytes).sole
    expect(csv_journal.lines.find { |line| line.debit_cents == 10_000 }.account).to eq("'+Payroll:Contractors")
    expect(csv_journal.lines.find { |line| line.credit_cents == 10_000 }.name).to start_with("'=SUM(A1)")
    expect(csv_journal.lines.find { |line| line.credit_cents == 10_000 }.name).not_to match(/[\r\n\t]/)

    iif_journal = QuickbooksFileParsers.parse_qbd_iif(iif_result.bytes).sole
    expect(iif_journal.lines.find { |line| line.credit_cents == 10_000 }.name).to eq("=SUM(A1) O'Connor Line Break")
    expect(iif_result.bytes).not_to include('"')
  end

  it "splits whole entries across CSV files in a ZIP when exceeding the row limit and never splits one entry" do
    match_simple_accounts!
    copies = 3.times.map { |index| sign_books_entry!(simple_books_run(index * 7)) }
    entries = Books::ExportReader.new(company: company).read(copies).each_with_index.map do |entry, index|
      entry.with(journal_number: BooksJournalNumber.format_sequence(index + 1))
    end
    # Each simple entry has 3 lines. With max 5 data rows per file, entries 1 (3 rows)
    # go into part 1, entry 2 (3 rows) into part 2, entry 3 (3 rows) into part 3.
    stub_const("Books::QuickbooksOnlineCsv::MAX_DATA_ROWS_PER_FILE", 5)

    result = Books::QuickbooksOnlineCsv.write(entries)
    expect(result.filename).to end_with(".zip")
    expect(result.content_type).to eq("application/zip")
    expect(result.files.size).to eq(3)

    parts = QuickbooksFileParsers.parse_qbo_zip(result.bytes)
    expect(parts.values.flatten.map(&:journal_number)).to eq(%w[PR-0001 PR-0002 PR-0003])
    expect(result.entry_parts.values).to eq([ 1, 2, 3 ])

    # A single entry larger than the limit is refused instead of split.
    stub_const("Books::QuickbooksOnlineCsv::MAX_DATA_ROWS_PER_FILE", 2)
    expect { Books::QuickbooksOnlineCsv.write([ entries.first ]) }
      .to raise_error(Books::Write::Invalid, /1,000-row CSV limit/)
  end

  it "reads stored signed lines and never re-derives amounts or uses later account renames" do
    accounts = match_simple_accounts!
    period = simple_books_run
    copy = sign_books_entry!(period)

    Books::Accounts.update!(user: actor, company: company, id: accounts[:wages].id,
      attrs: { name: "Renamed Wages" }, expected_lock_version: accounts[:wages].lock_version)

    entry = Books::ExportReader.new(company: company).read([ copy ]).sole
    expect(entry.lines.map(&:account_name)).to include("Payroll:Wages")
    expect(entry.lines.map(&:account_name)).not_to include("Renamed Wages")
  end
end
