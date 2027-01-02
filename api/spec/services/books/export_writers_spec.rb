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

            # Independently aggregate signed copy.lines by [account_name, side]
            # (without going through ExportReader) so swapped allocations fail.
            expected_by_account = copy.lines.each_with_object(Hash.new(0)) do |line, totals|
              totals[[ line.dig("account", "name").to_s.strip, line["side"].to_s ]] += line["amount_cents"]
            end
            actual_by_account = journal.lines.each_with_object(Hash.new(0)) do |line, totals|
              totals[[ line.account, "debit" ]] += line.debit_cents if line.debit_cents.positive?
              totals[[ line.account, "credit" ]] += line.credit_cents if line.credit_cents.positive?
            end
            expect(actual_by_account).to eq(expected_by_account)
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
      expect(csv_parsed.lines.find { |line| line.account == "Payroll Liabilities:Garnishments" }.name).to eq("")
      expect(csv_parsed.lines.find { |line| line.account == "Payroll:Wages" }.name).to eq("")
    end
  end

  it "guards spreadsheet formulas in CSV and cleans tabs, line breaks and quotes in IIF" do
    tricky = create(:employee, company: company, employment_type: "contractor", first_name: "=SUM(A1)",
      middle_name: nil, last_name: %Q(O"Connor\tLine\nBreak), business_name: nil)
    period = books_run(0)
    books_paycheck(period, employee: tricky, earnings: { "contract_fee" => 100 }, gross_pay: 100, net_pay: 100)
    post_books_run!(period)

    choose_books_account("category:contractor_contract_fee", books_account("Payroll:Contractors", "expense"))
    choose_books_account("category:contractor_net_pay", books_account("Accounts Payable", "liability"))
    copy = sign_books_entry!(period)

    entries = Books::ExportReader.new(company: company).read([ copy ]).map { |entry| entry.with(journal_number: "PR-0001") }
    csv_result = Books::QuickbooksOnlineCsv.write(entries)
    iif_result = Books::QuickbooksDesktopIif.write(entries)

    csv_journal = QuickbooksFileParsers.parse_qbo_csv(csv_result.bytes).sole
    expect(csv_journal.lines.find { |line| line.debit_cents == 10_000 }.account).to eq("Payroll:Contractors")
    expect(csv_journal.lines.find { |line| line.credit_cents == 10_000 }.name).to eq("SUM(A1) OConnor Line Break")
    expect(csv_journal.lines.find { |line| line.credit_cents == 10_000 }.name).not_to match(/[\r\n\t]/)

    iif_journal = QuickbooksFileParsers.parse_qbd_iif(iif_result.bytes).sole
    expect(iif_journal.lines.find { |line| line.credit_cents == 10_000 }.name).to eq("SUM(A1) OConnor Line Break")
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

  describe "review fixes: Desktop encoding, account name refusal, and A/R-A/P rules" do
    it "refuses formula-looking, quote-containing, or tab-containing account names in both writers instead of changing them" do
      [ "+Payroll:Wages", "=Wages", 'Payroll "Special"', "Payroll\tWages" ].each do |bad_account|
        entry = Books::ExportReader::ExportEntry.new(
          signed_entry_id: 1, pay_period_id: 1, kind: "payday", source_id: 1, journal_number: "PR-0001",
          date: Date.new(2026, 1, 8), debit_cents: 10_000, credit_cents: 10_000,
          lines: [
            Books::ExportReader::ExportLine.new(account_name: bad_account, description: "Regular wages", side: "debit", amount_cents: 10_000, name: nil),
            Books::ExportReader::ExportLine.new(account_name: "Payroll Checking", description: "Take-home pay", side: "credit", amount_cents: 10_000, name: nil)
          ]
        )

        expect { Books::QuickbooksOnlineCsv.write([ entry ]) }
          .to raise_error(Books::Write::Invalid, include(bad_account))
        expect { Books::QuickbooksDesktopIif.write([ entry ]) }
          .to raise_error(Books::Write::Invalid, include(bad_account))
      end
    end

    it "writes QuickBooks Desktop IIF in ASCII with plain hyphens in memos, preserves repeated spaces in accounts, plain-forms person names, and refuses bad account names" do
      plain_contractor = create(:employee, company: company, employment_type: "contractor", first_name: "Kai", middle_name: nil,
        last_name: "Builder", business_name: nil)
      period = books_run(0)
      books_paycheck(period, employee: plain_contractor, earnings: { "contract_fee" => 100 }, gross_pay: 100, net_pay: 100)
      post_books_run!(period)

      choose_books_account("category:contractor_contract_fee", books_account("Payroll:Workers  A", "expense"))
      choose_books_account("category:contractor_net_pay", books_account("Accounts Payable", "liability"))
      copy = sign_books_entry!(period)
      entry = Books::ExportReader.new(company: company).read([ copy ]).sole.with(journal_number: "PR-0001")

      result = Books::QuickbooksDesktopIif.write([ entry ])
      expect(result.content_type).to eq("text/plain; charset=us-ascii")
      expect(result.bytes.encoding).to eq(Encoding::US_ASCII)
      expect(result.bytes.ascii_only?).to be(true)
      expect(result.bytes).to include("Contractor fees - 01/08/2026 payday")
      expect(result.bytes).to include("Payroll:Workers  A")

      # Person/payee names are plain-formed to ASCII <= 41 chars and never block Desktop.
      accented_person = entry.with(lines: [
        entry.lines.first,
        entry.lines.last.with(name: "José Cruz")
      ])
      accented_result = Books::QuickbooksDesktopIif.write([ accented_person ])
      expect(QuickbooksFileParsers.parse_qbd_iif(accented_result.bytes).sole.lines.last.name).to eq("Jose Cruz")

      long_name = "Very Long Contractor Business Name Over Forty One Chars"
      long_name_entry = entry.with(lines: [
        entry.lines.first,
        entry.lines.last.with(name: long_name)
      ])
      long_name_result = Books::QuickbooksDesktopIif.write([ long_name_entry ])
      parsed_long_name = QuickbooksFileParsers.parse_qbd_iif(long_name_result.bytes).sole.lines.last.name
      expect(parsed_long_name.length).to be <= 41
      expect(parsed_long_name).to be_ascii_only

      # Non-ASCII account name is refused by name, naming the payday and Accounts.
      accented_account = entry.with(lines: [
        entry.lines.first.with(account_name: "Payroll:Café Wages"),
        entry.lines.last
      ])
      expect { Books::QuickbooksDesktopIif.write([ accented_account ], labels: { entry.signed_entry_id => "Jan 8, 2026 payday" }) }
        .to raise_error(Books::Write::Invalid, include("Jan 8, 2026 payday", "Payroll:Café Wages", "Accounts", "same new name"))

      # Account segment longer than QuickBooks Desktop's 31-character ACCNT limit is refused, naming it and the payday.
      long_account = "Payroll:This Account Segment Exceeds Thirty One Chars"
      too_long_account = entry.with(lines: [
        entry.lines.first.with(account_name: long_account),
        entry.lines.last
      ])
      expect { Books::QuickbooksDesktopIif.write([ too_long_account ], labels: { entry.signed_entry_id => "Jan 8, 2026 payday" }) }
        .to raise_error(Books::Write::Invalid, include("Jan 8, 2026 payday", long_account, "Accounts", "same new name"))
    end

    it "refuses Desktop journals with more than one A/R or A/P account, or one of each, while allowing multiple lines on the same A/P account" do
      two_ap = Books::ExportReader::ExportEntry.new(
        signed_entry_id: 1, pay_period_id: 1, kind: "payday", source_id: 1, journal_number: "PR-0001",
        date: Date.new(2026, 1, 8), debit_cents: 20_000, credit_cents: 20_000,
        lines: [
          Books::ExportReader::ExportLine.new(account_name: "Payroll:Wages", description: "Wages", side: "debit", amount_cents: 20_000, name: nil),
          Books::ExportReader::ExportLine.new(account_name: "Accounts Payable", description: "AP 1", side: "credit", amount_cents: 10_000, name: "Kai Builder"),
          Books::ExportReader::ExportLine.new(account_name: "Contractor Accounts Payable", description: "AP 2", side: "credit", amount_cents: 10_000, name: "Suri Example")
        ]
      )
      expect { Books::QuickbooksDesktopIif.write([ two_ap ]) }
        .to raise_error(Books::Write::Invalid, /Accounts Payable.*Contractor Accounts Payable/)

      ar_and_ap = Books::ExportReader::ExportEntry.new(
        signed_entry_id: 2, pay_period_id: 1, kind: "payday", source_id: 1, journal_number: "PR-0002",
        date: Date.new(2026, 1, 8), debit_cents: 10_000, credit_cents: 10_000,
        lines: [
          Books::ExportReader::ExportLine.new(account_name: "Accounts Receivable", description: "Advance", side: "debit", amount_cents: 10_000, name: "Milo Practice"),
          Books::ExportReader::ExportLine.new(account_name: "Accounts Payable", description: "Contractor", side: "credit", amount_cents: 10_000, name: "Kai Builder")
        ]
      )
      expect { Books::QuickbooksDesktopIif.write([ ar_and_ap ]) }
        .to raise_error(Books::Write::Invalid, /Accounts Receivable.*Accounts Payable/)

      same_ap = Books::ExportReader::ExportEntry.new(
        signed_entry_id: 3, pay_period_id: 1, kind: "payday", source_id: 1, journal_number: "PR-0003",
        date: Date.new(2026, 1, 8), debit_cents: 20_000, credit_cents: 20_000,
        lines: [
          Books::ExportReader::ExportLine.new(account_name: "Payroll:Contract Labor", description: "Contract", side: "debit", amount_cents: 20_000, name: nil),
          Books::ExportReader::ExportLine.new(account_name: "Accounts Payable", description: "Contractor 1", side: "credit", amount_cents: 10_000, name: "Kai Builder"),
          Books::ExportReader::ExportLine.new(account_name: "Accounts Payable", description: "Contractor 2", side: "credit", amount_cents: 10_000, name: "Suri Example")
        ]
      )
      expect { Books::QuickbooksDesktopIif.write([ same_ap ]) }.not_to raise_error
    end

    it "never blocks Desktop on ordinary contractor, accented, overlong, or colliding names, uses business name only, and puts Name only on A/R or A/P lines" do
      contractor1 = create(:employee, company: company, employment_type: "contractor", first_name: "José", middle_name: nil,
        last_name: "Cruz", business_name: "José's Pacific Island Contractors & Builders North")
      contractor2 = create(:employee, company: company, employment_type: "contractor", first_name: "Ana", middle_name: nil,
        last_name: "Santos", business_name: "José's Pacific Island Contractors & Builders South")
      period = books_run(0)
      suri_item = books_paycheck(period, employee: suri, withholding_tax: 20, total_deductions: 50, net_pay: 50)
      books_deduction(suri_item, "garnishment", 30, label: "Court order")
      books_paycheck(period, employee: contractor1, earnings: { "contract_fee" => 100 }, gross_pay: 100, net_pay: 100)
      books_paycheck(period, employee: contractor2, earnings: { "contract_fee" => 120 }, gross_pay: 120, net_pay: 120)
      post_books_run!(period)
      PayrollLiabilityEntry.where(company: company, category: "garnishment").update_all(authority: "Guam Child Support Agency")

      choose_books_account("category:wages_regular", books_account("Payroll:Wages", "expense"))
      choose_books_account("category:contractor_contract_fee", books_account("Payroll:Contract Labor", "expense"))
      choose_books_account("category:guam_income_tax_withheld", books_account("Payroll taxes payable", "liability"))
      choose_books_account("category:net_pay", books_account("Payroll Checking", "asset"))
      choose_books_account("category:contractor_net_pay", books_account("Accounts Payable", "liability"))
      garnishment_key = books_entries(period).sole.missing.sole[:key]
      choose_books_account(garnishment_key, books_account("Payroll Liabilities:Garnishments", "liability"))

      copy = sign_books_entry!(period)
      entry = Books::ExportReader.new(company: company).read([ copy ]).sole.with(journal_number: "PR-0001")

      # Non-A/R/A/P lines (including Garnishments liability) leave Name blank.
      garnishment_line = entry.lines.find { |line| line.account_name == "Payroll Liabilities:Garnishments" }
      expect(garnishment_line.name).to be_nil

      # Contractor lines on Accounts Payable use plain ASCII business name only (never personal name),
      # <= 41 chars, and distinct deterministic suffixes when two names collide after truncation.
      ap_names = entry.lines.select { |line| line.account_name == "Accounts Payable" }.map(&:name)
      expect(ap_names.size).to eq(2)
      expect(ap_names.uniq.size).to eq(2)
      ap_names.each do |name|
        expect(name).to be_ascii_only
        expect(name.length).to be <= 41
        expect(name).not_to include("Cruz", "Santos")
        expect(name).to start_with("Jose's Pacific Island Contractors")
      end
      expect(ap_names).to contain_exactly("Jose's Pacific Island Contractors & Build", a_string_ending_with("##{contractor2.id}"))

      # Both CSV and Desktop IIF succeed without refusing either contractor name.
      csv_result = Books::QuickbooksOnlineCsv.write([ entry ])
      iif_result = Books::QuickbooksDesktopIif.write([ entry ])
      expect(QuickbooksFileParsers.parse_qbo_csv(csv_result.bytes).sole.lines.select { |l| l.account == "Accounts Payable" }.map(&:name))
        .to match_array(ap_names)
      expect(QuickbooksFileParsers.parse_qbd_iif(iif_result.bytes).sole.lines.select { |l| l.account == "Accounts Payable" }.map(&:name))
        .to match_array(ap_names)
    end

    it "keeps the plain name for the lowest record id, strips leading formula chars so page and CSV match, and handles non-Latin names" do
      c1 = create(:employee, company: company, employment_type: "contractor", first_name: "Ana", middle_name: nil,
        last_name: "One", business_name: "Pacific Island Marine Maintenance Services North")
      c2 = create(:employee, company: company, employment_type: "contractor", first_name: "Ben", middle_name: nil,
        last_name: "Two", business_name: "pacific island marine maintenance services south")
      c_formula = create(:employee, company: company, employment_type: "contractor", first_name: "Dan", middle_name: nil,
        last_name: "Three", business_name: "+=ACME Repairs")
      c_nonlatin_biz = create(:employee, company: company, employment_type: "contractor", first_name: "Kenji", middle_name: nil,
        last_name: "Sato", business_name: "株式会社")
      c_nonlatin_all = create(:employee, company: company, employment_type: "contractor", first_name: "太郎", middle_name: nil,
        last_name: "山田", business_name: "株式会社テスト")

      period = books_run(0)
      [ c1, c2, c_formula, c_nonlatin_biz, c_nonlatin_all ].each do |emp|
        books_paycheck(period, employee: emp, earnings: { "contract_fee" => 100 }, gross_pay: 100, net_pay: 100)
      end
      post_books_run!(period)

      choose_books_account("category:contractor_contract_fee", books_account("Payroll:Contract Labor", "expense"))
      choose_books_account("category:contractor_net_pay", books_account("Accounts Payable", "liability"))
      copy = sign_books_entry!(period)

      reader = Books::ExportReader.new(company: company)
      entry = reader.read([ copy ]).sole.with(journal_number: "PR-0001")
      preflight = reader.preflight([ copy ]).fetch(copy.id)
      ap_names = entry.lines.select { |line| line.account_name == "Accounts Payable" }.map(&:name)

      # Lowest record id keeps the plain name (no suffix); later colliding id gets its fixed ending.
      expect(ap_names).to include("Pacific Island Marine Maintenance Service")
      expect(ap_names).to include(a_string_ending_with("##{c2.id}"))
      expect(ap_names.none? { |name| name&.end_with?("##{c1.id}") }).to be(true)

      # Leading =, +, -, @ stripped so page quickbooks_names and Online CSV write the exact same string.
      expect(ap_names).to include("ACME Repairs")
      expect(preflight[:quickbooks_names]).to include("ACME Repairs")
      csv_names = QuickbooksFileParsers.parse_qbo_csv(Books::QuickbooksOnlineCsv.write([ entry ]).bytes).sole
        .lines.select { |l| l.account == "Accounts Payable" }.map(&:name)
      expect(csv_names).to include("ACME Repairs")
      expect(csv_names.none? { |n| n.start_with?("'") }).to be(true)

      # Non-Latin business name falls back to contractor's own Latin name.
      expect(ap_names).to include("Kenji Sato")

      # When both business name and person name have no Latin letters, warning explains it can't be written in plain letters.
      expect(preflight[:missing_name_warnings]).to include(a_string_matching(/can't be written in plain letters/i))
    end

    it "does not let a newer employee take the plain name an existing payee already has" do
      older_period = books_run(0)
      suri_item = books_paycheck(older_period, employee: suri, withholding_tax: 20, total_deductions: 50, net_pay: 50)
      ded1 = books_deduction(suri_item, "garnishment", 30, label: "Support")
      post_books_run!(older_period)
      PayrollLiabilityEntry.where(company: company, category: "garnishment")
        .update_all(authority: "Pacific Benefits Authority", created_at: 2.days.ago)

      newer_contractor = create(:employee, company: company, employment_type: "contractor", first_name: "New", middle_name: nil,
        last_name: "Vendor", business_name: "Pacific Benefits Authority")
      period = books_run(7)
      item2 = books_paycheck(period, employee: suri, withholding_tax: 20, total_deductions: 50, net_pay: 50)
      item2.payroll_item_deductions.create!(deduction_type: ded1.deduction_type, category: "post_tax", amount: 30, label: "Support")
      books_paycheck(period, employee: newer_contractor, earnings: { "contract_fee" => 100 }, gross_pay: 100, net_pay: 100)
      post_books_run!(period)
      PayrollLiabilityEntry.where(company: company, payroll_item_id: item2.id, category: "garnishment").update_all(authority: "Pacific Benefits Authority")

      choose_books_account("category:wages_regular", books_account("Payroll:Wages", "expense"))
      choose_books_account("category:contractor_contract_fee", books_account("Payroll:Contract Labor", "expense"))
      choose_books_account("category:guam_income_tax_withheld", books_account("Payroll taxes payable", "liability"))
      choose_books_account("category:net_pay", books_account("Payroll Checking", "asset"))
      ap = books_account("Accounts Payable", "liability")
      choose_books_account("category:contractor_net_pay", ap)
      garnishment_key = books_entries(period).sole.missing.sole[:key]
      choose_books_account(garnishment_key, ap)

      copy = sign_books_entry!(period)
      entry = Books::ExportReader.new(company: company).read([ copy ]).sole
      ap_lines = entry.lines.select { |line| line.account_name == "Accounts Payable" }
      payee_line = ap_lines.find { |line| line.amount_cents == 3_000 }
      contractor_line = ap_lines.find { |line| line.amount_cents == 10_000 }

      expect(payee_line.name).to eq("Pacific Benefits Authority")
      expect(contractor_line.name).to eq("Pacific Benefits Authority ##{newer_contractor.id}")
    end
  end
end
