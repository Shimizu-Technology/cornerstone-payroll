# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe PayStubGenerator do
  include ActiveSupport::Testing::TimeHelpers
  include HistoricalYtdBridgeFixtureHelper

  let(:company) { create(:company, name: "Stub Company") }
  let(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 15))
  end
  let(:employee) do
    create(
      :employee,
      company: company,
      first_name: "Pat",
      last_name: "Stub",
      employment_type: "hourly",
      pay_rate: 20
    )
  end

  let(:payroll_item) do
    create(
      :payroll_item,
      pay_period: pay_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8,
      bonus: 50,
      reported_tips: 25,
      custom_earnings: [ { "label" => "Chief Stipend", "amount" => 75 } ],
      custom_deductions: [ { "label" => "Cash Advance", "amount" => 40 } ],
      gross_pay: 310,
      net_pay: 250,
      ytd_gross: 310,
      ytd_net: 250
    )
  end

  it "prints the income tax adjustment directly below income tax before the Medicare rows" do
    payroll_item.update_columns(withholding_tax_adjustment: 12.50, medicare_tax: 20, additional_medicare_tax: 5.50)
    pdf = described_class.new(payroll_item.reload, employee_copy: true).generate
    rows = PDF::Reader.new(StringIO.new(pdf)).pages.first.text.lines.map(&:strip).reject(&:empty?)
    income_tax_index = rows.index { |row| row.start_with?("Guam income tax ") }

    expect(income_tax_index).not_to be_nil
    expect(rows.drop(income_tax_index).first(5)).to match([
      /\AGuam income tax /,
      /\A\(Guam income tax adjustment \+12\.50\)\z/,
      /\ASocial Security /,
      /\AMedicare /,
      /\AAdditional Medicare /
    ])
  end

  it "prints the legal name with a suffix or with no trailing separator" do
    [ [ "JR", "Pat Stub Jr." ], [ nil, "Pat Stub" ] ].each do |suffix, legal_name|
      employee.update!(name_suffix: suffix)
      reader = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate))

      expect(reader.pages.first.runs.map(&:text)).to include(legal_name)
    end
  end

  it "prints full original work dates and overtime on the standalone statement" do
    extend PriorPeriodEarningsFixture
    captured_prior_period_earnings(payroll_item)
    before = payroll_item.attributes
    pdf = described_class.new(payroll_item).generate
    File.binwrite(ENV.fetch("PRIOR_PERIOD_PDF_DIR") + "/earnings-statement.pdf", pdf) if ENV["PRIOR_PERIOD_PDF_DIR"]
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")
    expect(text.gsub(/\s+/, " ")).to include("Dec 31, 2025", "Sep 15, 2026", "Prior-period hours", " OT", "$42.50", "$30.00")
    expect(payroll_item.reload.attributes).to eq(before)
  end

  it "keeps money and hours unbroken beside long mixed-source descriptions" do
    extend PriorPeriodEarningsFixture
    captured_prior_period_earnings(payroll_item)
    rates = payroll_item.wage_rate_hours.deep_dup
    rates.last["source_lines"].last["source_kind"] = "correction"
    payroll_item.update!(wage_rate_hours: rates)
    reader = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate))
    expect(reader.page_count).to eq(1)
    text = reader.pages.first.text
    expect(text).to include("$10.00", "$15.00", "$42.50", "$152.50", "Dec 31, 2025", "Sep 15, 2026")
    expect(reader.pages.first.runs.map(&:text)).to include("$10.00", "$15.00", "$152.50")
  end

  describe "plain-paper pagination" do
    [ 3, 8 ].each do |count|
      it "fits #{count} additional deductions and non-taxable pay on one readable page" do
        company.update!(address_line2: "Suite 100")
        payroll_item.update!(bonus: 0, reported_tips: 0, custom_earnings: [], non_taxable_pay: 20,
          custom_deductions: count.times.map { |index| { "label" => "Deduction #{index + 1}", "amount" => 5 } })

        reader = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate))

        expect(reader.page_count).to eq(1)
        expect(reader.pages.first.text).to include("NON-TAXABLE ADDITIONS", "$20.00", "Deduction #{count}",
          "SUMMARY", "YEAR-TO-DATE SUMMARY", "Net Pay")
      end
    end

    [ 10, 12, 15, 20, 25, 30 ].each do |count|
      it "keeps both summary blocks intact with #{count} additional deductions" do
        payroll_item.update!(non_taxable_pay: 20,
          custom_deductions: count.times.map { |index| { "label" => "Deduction #{index + 1}", "amount" => 1 } })
        pages = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text)
        expect(pages.length).to eq(2)
        ytd_page = pages.find { |text| text.include?("YEAR-TO-DATE SUMMARY") }
        expect(ytd_page).to include("Gross Earnings", "Deductions", "Net Pay")
        current_page = pages.find { |text| text.match?(/SUMMARY\s+Current/) }
        expect(current_page).to include("Gross Pay", "NET PAY", "YEAR-TO-DATE SUMMARY", "Gross Earnings", "Net Pay")
        expect(current_page).to eq(ytd_page)
      end
    end
  end

  it "shows historical reimbursements in non-taxable additions without inflating displayed gross earnings" do
    apply_historical_ytd_balance(
      company: company, employee: employee,
      through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
      gross_pay: 2_000, non_taxable_pay: 300,
      source_breakdown: { "earnings_breakdown" => { "Regular Pay" => "1700", "Reimb" => "300" } }
    )
    payroll_item.update!(ytd_gross: 2_310)

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n")

    expect(text).to include("NON-TAXABLE ADDITIONS", "Reimb", "$2,010.00")
    expect(text).not_to include("$2,310.00")
    expect(payroll_item.reload.ytd_gross).to eq(2_310.to_d)
  end

  it "uses the active bridge revision for both YTD gross and the reimbursement offset" do
    apply_historical_ytd_balance(
      company: company, employee: employee,
      through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
      gross_pay: 2_000, non_taxable_pay: 300,
      source_breakdown: { "earnings_breakdown" => { "Regular Pay" => "1700", "Reimb" => "300" } }
    )
    payroll_item.update!(ytd_gross: 2_310)
    apply_historical_ytd_balance(
      company: company, employee: employee,
      through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
      gross_pay: 2_200, non_taxable_pay: 400,
      source_breakdown: { "earnings_breakdown" => { "Regular Pay" => "1800", "Reimb" => "400" } }
    )

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n")

    expect(text).to include("$2,110.00")
    expect(text).not_to include("$2,010.00", "$2,310.00")
  end

  it "orders prior statement items by payday, period ID, and then payroll item ID" do
    create_period = lambda do |pay_date|
      create(:pay_period, :committed, company: company, run_purpose: "adjustment",
        start_date: pay_date - 5.days, end_date: pay_date - 1.day, pay_date: pay_date)
    end
    march = create_period.call(Date.new(2026, 3, 21))
    february_first = create_period.call(Date.new(2026, 2, 21))
    february_second = create_period.call(Date.new(2026, 2, 21))
    march_item = create(:payroll_item, pay_period: march, employee: employee, gross_pay: 100)
    higher_period = create(:payroll_item, pay_period: february_second, employee: employee, gross_pay: 100)
    lower_period = create(:payroll_item, pay_period: february_first, employee: employee, gross_pay: 100)

    expect(PayrollStatementYtdSources.new(payroll_item).items).to eq([ lower_period, higher_period, march_item, payroll_item ])
  end

  it "includes the current paycheck in a draft pay stub preview" do
    draft_period = create(:pay_period, company: company,
      start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 15))
    draft_item = create(:payroll_item, pay_period: draft_period, employee: employee, company: company,
      employment_type: "hourly", gross_pay: 310, ytd_gross: 310)

    text = PDF::Reader.new(StringIO.new(described_class.new(draft_item).generate)).pages.map(&:text).join("\n")

    expect(text).to include("$310.00")
  end

  it "prints the same direct deposit wording on the employee and staff copies" do
    payroll_item.update!(payment_delivery_method: "direct_deposit")
    employee_pdf = described_class.new(payroll_item, employee_copy: true).generate
    staff_pdf = described_class.new(payroll_item).generate
    employee_text = PDF::Reader.new(StringIO.new(employee_pdf)).pages.map(&:text).join(" ").squish
    staff_text = PDF::Reader.new(StringIO.new(staff_pdf)).pages.map(&:text).join(" ").squish

    expect(employee_text).to include("Payment: Direct deposit")
    expect(employee_text).not_to include("transfer not confirmed")
    expect(staff_text).to include("Payment: Direct deposit")
    expect(staff_text).not_to include("transfer not confirmed")
  end

  it "prints the assigned check number on the employee copy" do
    payroll_item.update!(payment_delivery_method: "paper_check", check_number: "1234")
    employee_pdf = described_class.new(payroll_item, employee_copy: true).generate
    staff_pdf = described_class.new(payroll_item).generate

    expect(PDF::Reader.new(StringIO.new(employee_pdf)).pages.map(&:text).join(" ").squish).to include("Payment: Check #1234")
    expect(PDF::Reader.new(StringIO.new(staff_pdf)).pages.map(&:text).join(" ").squish).to include("Check #: 1234")
  end

  it "identifies a zero-net earnings statement without implying a deposit or missing check" do
    payroll_item.update!(payment_delivery_method: "direct_deposit", net_pay: 0)

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n").gsub(/\s+/, " ")

    expect(text).to include("Earnings statement only - no payment issued", "$0.00", "$310.00")
    expect(text).not_to include("Direct deposit", "No check issued")
  end

  it "retains a historical check reference on a nonpositive adjustment statement" do
    payroll_item.update_columns(net_pay: -20, check_number: "8101")

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n").gsub(/\s+/, " ")

    expect(text).to include("Earnings statement only - no payment issued", "Check reference: 8101")
  end

  it "does not label missing check numbers as direct deposit" do
    payroll_item.update!(check_number: nil)

    pdf = described_class.new(payroll_item).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n").gsub(/\s+/, " ")

    expect(text).to include("Check #: No check issued")
    expect(text).not_to include("Direct Deposit")
  end

  it "prints supplemental earnings even when stored earning rows are partial" do
    payroll_item.payroll_item_earnings.create!(
      category: "regular",
      label: "Regular Pay",
      hours: 8,
      rate: 20,
      amount: 160
    )

    pdf = described_class.new(payroll_item).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")

    expect(text).to include("Regular Pay")
    expect(text).to include("Bonus")
    expect(text).to include("Reported Tips")
    expect(text).to include("Chief Stipend")
  end

  def taxable_bonus_field(item, amount: 50, source: "manual")
    definition = item.company.payroll_field_definitions.find_or_create_by!(name: "Bonus") do |field|
      field.kind = "addition"
      field.tax_treatment = "taxable_addition"
      field.category = "other"
    end
    item.payroll_item_field_entries.create!(payroll_field_definition: definition,
      label: "Bonus", kind: "addition", tax_treatment: "taxable_addition", category: "other",
      amount: amount, source: source, active: true)
  end

  def earnings_table(item)
    generator = described_class.new(item)
    pdf = Prawn::Document.new
    rows = nil
    allow(pdf).to receive(:table) { |data, **_options| rows = data }
    generator.send(:render_earnings, pdf)
    # A contractor statement with no hours prints no Hours column; these examples read it as "—".
    rows = rows.map { |row| row.dup.insert(1, "—") } unless rows.first.include?("Hours")
    rows.drop(1).take(rows.length - 2)
  end

  describe "a 1099 contractor's statement (round 1, I2 and I4)" do
    def statement_text(item)
      PDF::Reader.new(StringIO.new(described_class.new(item.reload, employee_copy: true).generate)).pages.map(&:text).join("\n")
    end

    def earnings_header(item)
      pdf = Prawn::Document.new
      header = nil
      allow(pdf).to receive(:table) { |data, **_options| header = data.first }
      described_class.new(item.reload).send(:render_earnings, pdf)
      header
    end

    let(:contractor) do
      create(:employee, :contractor, company: company, first_name: "Elliot", last_name: "Vale", pay_rate: 1500,
        ssn_encrypted: "900-70-4321")
    end
    let(:fee_item) do
      create(:payroll_item, pay_period: pay_period, employee: contractor, employment_type: "contractor", pay_rate: 1500,
        hours_worked: 0, bonus: 0, reported_tips: 0, custom_earnings: [], gross_pay: 1500, net_pay: 1500, ytd_gross: 1500, ytd_net: 1500)
    end

    it "says Contractor, not Employee, has no Hours column with no hours paid, and names the year total" do
      text = statement_text(fee_item)
      expect(text).to include("Contractor:", "Contractor ID:", "SSN:", "XXX-XX-4321", "Paid this year")
      expect(text).not_to match(/Employee|Gross Earnings/)
      expect(earnings_header(fee_item)).to eq([ "Description", "Rate", "Current", "YTD" ])
    end

    it "prints a business contractor's EIN masked, and no SSN line" do
      contractor.update_columns(contractor_type: "business", business_name: "Vale Flight LLC", contractor_ein: "98-7654321")
      text = statement_text(fee_item)
      expect(text).to include("EIN:", "XX-XXX4321")
      expect(text).not_to include("SSN:")
      expect(text).not_to include("98-7654321")
      expect(text).not_to include("987654321")
    end

    it "prints the EIN an individual contractor's 1099 is filed under when there is no SSN" do
      contractor.update_columns(ssn_encrypted: nil, contractor_ein: "98-7654321")
      expect(contractor.reload.form_1099_tin).to eq(type: "EIN", digits: "987654321")
      text = statement_text(fee_item)
      expect(text).to include("EIN:", "XX-XXX4321")
      expect(text).not_to include("SSN:", "98-7654321", "987654321")
    end

    it "keeps every amount: the fee, the totals and the year to date" do
      text = statement_text(fee_item)
      expect(text).to include("Contract Fee", "GROSS PAY")
      expect(text.scan("$1,500.00").length).to be >= 4
      expect(text).to include("NET PAY", "YEAR-TO-DATE SUMMARY", "Non-Taxable Pay", "Deductions")
    end

    it "keeps the Hours column for a contractor paid by the hour" do
      contractor.update_columns(contractor_pay_type: "hourly", pay_rate: 40)
      fee_item.update!(pay_rate: 40, hours_worked: 10, gross_pay: 400, net_pay: 400, ytd_gross: 400, ytd_net: 400)
      expect(earnings_header(fee_item)).to eq([ "Description", "Hours", "Rate", "Current", "YTD" ])
    end

    # Review 1, point 2: the words follow the paycheck's saved type, not the
    # worker's type today, and the tax number line never leaks partial digits.
    it "keeps Employee words on a W-2 paycheck of someone who is now a contractor" do
      employee.update_columns(employment_type: "contractor", contractor_type: "business", contractor_pay_type: "flat_fee",
        business_name: "Stub Flight LLC", contractor_ein: "98-7650011")
      text = statement_text(payroll_item)
      expect(text).to include("Employee:", "Employee ID:", "SSN:", "Gross Earnings")
      expect(text).not_to include("Contractor", "Paid this year", "EIN:", "XX-XXX0011")
      expect(earnings_header(payroll_item)).to eq([ "Description", "Hours", "Rate", "Current", "YTD" ])
    end

    it "keeps Contractor words on a contractor paycheck of someone who is now on W-2" do
      contractor.update_columns(employment_type: "hourly", contractor_type: nil, contractor_pay_type: nil)
      text = statement_text(fee_item)
      expect(text).to include("Contractor:", "Contractor ID:", "SSN:", "XXX-XX-4321", "Paid this year")
      expect(text).not_to match(/Employee|Gross Earnings/)
      expect(earnings_header(fee_item)).to eq([ "Description", "Rate", "Current", "YTD" ])
    end

    it "prints no digits for a contractor with no tax number on file" do
      contractor.update_columns(ssn_encrypted: nil, contractor_ein: nil)
      text = statement_text(fee_item)
      expect(text).to include("SSN:", "XXX-XX-****")
      expect(text).not_to include("EIN:")
    end

    it "prints no partial digits from a malformed SSN or EIN" do
      contractor.update_columns(ssn_encrypted: "900-70-43", contractor_ein: "98-76543")
      expect(contractor.reload.form_1099_tin).to be_nil
      text = statement_text(fee_item)
      expect(text).to include("SSN:", "XXX-XX-****")
      expect(text).not_to include("EIN:", "7043", "6543", "0704")
    end

    it "with both numbers on file prints the SSN for an individual and the EIN for a business" do
      contractor.update_columns(contractor_ein: "98-7650022")
      individual = statement_text(fee_item)
      expect(individual).to include("SSN:", "XXX-XX-4321")
      expect(individual).not_to include("EIN:", "0022")

      contractor.update_columns(contractor_type: "business", business_name: "Vale Flight LLC")
      business = statement_text(fee_item)
      expect(business).to include("EIN:", "XX-XXX0022")
      expect(business).not_to include("SSN:", "4321")
    end

    it "leaves an employee's statement as it was" do
      text = statement_text(payroll_item)
      expect(text).to include("Employee:", "Employee ID:", "SSN:", "Gross Earnings")
      expect(text).not_to include("Paid this year")
      expect(earnings_header(payroll_item)).to eq([ "Description", "Hours", "Rate", "Current", "YTD" ])
    end
  end

  it "prints a calculated salary field bonus once with its YTD, preserving gross" do
    payroll_item.update!(employment_type: "salary", bonus: 0, reported_tips: 0,
      custom_earnings: [], gross_pay: 1050)
    taxable_bonus_field(payroll_item)
    payroll_item.payroll_item_earnings.create!(category: "salary", label: "Salary", amount: 1000)
    payroll_item.payroll_item_earnings.create!(category: "other", label: "Bonus", amount: 50)
    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    prior_item = create(:payroll_item, company: company, employee: employee, pay_period: prior_period, gross_pay: 50)
    taxable_bonus_field(prior_item)

    rows = earnings_table(payroll_item)
    expect(rows.select { |row| row.first == "Bonus" }).to eq([ [ "Bonus", "—", "—", "$50.00", "$100.00" ] ])
    expect(rows.map { |row| row[3].delete("$,").to_d }.sum).to eq(payroll_item.gross_pay)
    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n")
    expect(text.scan(/\bBonus\b/).length).to eq(1)
  end

  # An owner's bonus set up as a payroll field, paid before the switch by the
  # prior provider: its year is the opening balance plus every paycheck since.
  describe "a payroll field continuing an opening balance's earning" do
    let(:owner) { create(:employee, company: company, employment_type: "salary", pay_rate: 26_000) }

    def owner_item(pay_date)
      period = create(:pay_period, :committed, company: company, start_date: pay_date - 14, end_date: pay_date - 1, pay_date: pay_date)
      item = create(:payroll_item, company: company, employee: owner, pay_period: period, employment_type: "salary",
        bonus: 0, reported_tips: 0, custom_earnings: [], gross_pay: 1050)
      taxable_bonus_field(item)
      item.payroll_item_earnings.create!(category: "salary", label: "Salary", amount: 1000)
      item.payroll_item_earnings.create!(category: "other", label: "Bonus", amount: 50)
      item
    end

    def printed(item) = earnings_table(item).map { |row| row.values_at(0, 3, 4) }

    def carry_in(earnings, gross_pay: 9_300, non_taxable_pay: 300)
      apply_historical_ytd_balance(company: company, employee: owner, through_pay_date: Date.new(2026, 2, 26),
        gross_pay: gross_pay, non_taxable_pay: non_taxable_pay, source_breakdown: { "earnings_breakdown" => earnings })
    end

    it "prints the whole year on the bonus and salary lines, footing to gross" do
      carry_in({ "Salary - Q Vale" => "8000", "Bonus" => "1000", "Rent - Sample" => "300" })
      owner_item(Date.new(2026, 3, 15))
      item = owner_item(Date.new(2026, 3, 29))

      expect(printed(item)).to eq([
        [ "Salary", "$1,000.00", "$10,000.00" ],
        [ "Bonus", "$50.00", "$1,100.00" ]
      ])
      expect(PayrollStatementYtdSources.new(item).totals[:gross] - 300).to eq(11_100)
    end

    def correct_by(amount, earlier)
      period = create(:pay_period, :committed, company: company, cycle: "supplemental", run_purpose: "correction",
        run_purpose_source: "system_correction", includes_base_salary: false, includes_recurring_items: false,
        corrects_pay_period_id: earlier.pay_period_id, start_date: Date.new(2026, 3, 16), end_date: Date.new(2026, 3, 18),
        pay_date: Date.new(2026, 3, 20))
      create(:payroll_item, company: company, employee: owner, pay_period: period, employment_type: "salary",
        correction_for_payroll_item: earlier, bonus: 0, reported_tips: 0, custom_earnings: [], gross_pay: amount, net_pay: amount)
    end

    def check_stub(item) = CheckGenerator.new(item.reload).send(:pay_rows)[0..-2].map { |row| row.values_at(0, 3, 4) }

    it "prints the same whole-year bonus on the check stub" do
      carry_in({ "Salary" => "8000", "Bonus" => "1000", "Rent - Sample" => "300" })
      expect(check_stub(owner_item(Date.new(2026, 3, 15))).map { |row| row.drop(1) }).to eq([ [ "1,000.00", "9,000.00" ], [ "50.00", "1,050.00" ] ])
    end

    it "keeps an opening bonus with another name on its own line, on both stubs" do
      carry_in({ "Salary" => "8000", "Signing Bonus" => "1000", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      expect(printed(item)).to eq([ [ "Salary", "$1,000.00", "$9,000.00" ], [ "Bonus", "$50.00", "$50.00" ], [ "Signing Bonus", "$0.00", "$1,000.00" ] ])
      expect(check_stub(item).map(&:last)).to eq([ "9,000.00", "50.00", "1,000.00" ])
    end

    it "never adds an opening bonus to a one-time bonus with another name" do
      carry_in({ "Salary" => "8000", "Bonus" => "500", "Signing Bonus" => "500", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      item.update!(custom_earnings: [ { "label" => "Referral Bonus", "amount" => "100" } ], gross_pay: 1150)
      item.payroll_item_earnings.create!(category: "other", label: "Referral Bonus", amount: 100)
      expect(printed(item.reload)).to contain_exactly([ "Salary", "$1,000.00", "$9,000.00" ], [ "Bonus", "$50.00", "$550.00" ],
        [ "Referral Bonus", "$100.00", "$100.00" ], [ "Signing Bonus", "$0.00", "$500.00" ])
    end

    it "prints a dash when the field and the wages share the opening pay's name" do
      carry_in({ "Regular Pay" => "9000", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      item.payroll_item_field_entries.update_all(label: "Regular Pay")
      item.payroll_item_earnings.where(label: "Bonus").update_all(label: "Regular Pay")
      item.payroll_item_earnings.where(label: "Salary").update_all(label: "Regular Pay", category: "regular")
      expect(printed(item.reload).map(&:last)).to eq([ "—", "—" ])
      expect(check_stub(item).map(&:last)).to eq([ "-", "-" ])
    end

    # The current wages may carry another name, or the opening amount a row of its own.
    [ [ "Regular Pay", "Regular Pay", "Carpenter", "regular" ], [ "Salary", "Salary", "Salary", "salary" ],
      [ "Salary - Q Vale", "Salary", "Salary", "salary" ] ].each do |opening, field, wages, category|
      it "prints dashes for a field named #{field} beside opening #{opening} and current #{wages}" do
        carry_in({ opening => "9000", "Rent - Sample" => "300" })
        item = owner_item(Date.new(2026, 3, 15))
        item.payroll_item_field_entries.update_all(label: field)
        item.payroll_item_earnings.where(label: "Bonus").update_all(label: field)
        item.payroll_item_earnings.where(label: "Salary", category: "salary").update_all(label: wages, category: category)
        expect(printed(item.reload).map(&:last)).to eq([ "—", "—" ])
        expect(check_stub(item).map(&:last)).to eq([ "-", "-" ])
      end
    end

    it "keeps bonuses apart when only the words in brackets differ" do
      carry_in({ "Salary" => "8000", "Bonus [Signing]" => "1000", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      item.update!(custom_earnings: [ { "label" => "Bonus [Referral]", "amount" => "100" } ], gross_pay: 1150)
      item.payroll_item_earnings.create!(category: "other", label: "Bonus [Referral]", amount: 100)
      expect(printed(item.reload)).to include([ "Bonus [Referral]", "$100.00", "$100.00" ], [ "Bonus [Signing]", "$0.00", "$1,000.00" ])
    end

    it "prints dashes when a one-time and a recurring bonus share the opening bonus's name" do
      carry_in({ "Salary" => "8000", "Bonus" => "1000", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      item.update!(bonus: 25, gross_pay: 1075)
      item.payroll_item_earnings.create!(category: "bonus", label: "Bonus", amount: 25)
      expect(printed(item.reload).map(&:last)).to eq([ "—", "—", "—" ])
    end

    it "prints dashes when the opening balance is one unclassified total" do
      carry_in({ PriorProviderHistory::SourceAdapter::UNCLASSIFIED_EARNINGS => "9000", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      expect(printed(item)).to eq([ [ "Salary", "$1,000.00", "—" ], [ "Bonus", "$50.00", "—" ] ])
      expect(check_stub(item).map(&:last)).to eq([ "-", "-" ])
    end

    it "never gives a field the opening balance's tips, even when it is named like tips" do
      carry_in({ "Salary" => "8000", "Reported Tips" => "1000", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      item.payroll_item_field_entries.update_all(label: "Reported Tips")
      item.payroll_item_earnings.where(label: "Bonus").update_all(label: "Reported Tips")
      expect(printed(item.reload)).to eq([ [ "Salary", "$1,000.00", "—" ], [ "Reported Tips", "$50.00", "—" ] ])
    end

    it "prints a dash after a correction saved as one unclassified amount" do
      carry_in({ "Salary" => "8000", "Bonus" => "1000", "Rent - Sample" => "300" })
      earlier = owner_item(Date.new(2026, 3, 15))
      correct_by(-30, earlier)
      expect(printed(owner_item(Date.new(2026, 3, 29)))).to eq([ [ "Salary", "$1,000.00", "—" ], [ "Bonus", "$50.00", "—" ] ])
    end

    it "prints a dash after an unclassified correction with no opening balance" do
      correct_by(-30, owner_item(Date.new(2026, 3, 15)))
      expect(printed(owner_item(Date.new(2026, 3, 29)))).to eq([ [ "Salary", "$1,000.00", "—" ], [ "Bonus", "$50.00", "—" ] ])
    end

    it "prints a dash, never the part since the switch, when the opening balance was not itemized" do
      carry_in({})
      item = owner_item(Date.new(2026, 3, 15))
      expect(earnings_table(item).map { |row| [ row.first, row.last ] }).to eq([ [ "Salary", "—" ], [ "Bonus", "—" ] ])
    end

    it "prints a dash beside an opening bonus when an earlier paycheck cannot be itemized" do
      carry_in({ "Salary" => "8000", "Bonus" => "1000", "Rent - Sample" => "300" })
      earlier = owner_item(Date.new(2026, 3, 15))
      earlier.payroll_item_earnings.where(label: "Bonus").update_all(amount: 40)
      item = owner_item(Date.new(2026, 3, 29))
      expect(earnings_table(item).map { |row| [ row.first, row.last ] }).to eq([ [ "Salary", "—" ], [ "Bonus", "—" ] ])
    end

    it "still refuses to merge two live fields that share one label" do
      carry_in({ "Salary" => "9000", "Rent - Sample" => "300" })
      item = owner_item(Date.new(2026, 3, 15))
      other = create(:payroll_field_definition, company: company, name: "Second bonus", category: "reimbursement")
      create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: other, label: "Bonus", amount: 20)
      item.payroll_item_earnings.find_by!(label: "Bonus").update!(amount: 70)
      item.update!(gross_pay: 1070)
      expect(printed(item.reload).first).to eq([ "Salary", "$1,000.00", "—" ])
    end
  end

  it "preserves a separate one-time bonus beside the same-label field mirror" do
    payroll_item.update!(reported_tips: 0, custom_earnings: [], gross_pay: 260)
    taxable_bonus_field(payroll_item)
    payroll_item.payroll_item_earnings.create!(category: "regular", label: "Regular Pay", amount: 160)
    payroll_item.payroll_item_earnings.create!(category: "bonus", label: "Bonus", amount: 50)
    payroll_item.payroll_item_earnings.create!(category: "other", label: "Bonus", amount: 50)

    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    prior_item = create(:payroll_item, company: company, employee: employee, pay_period: prior_period, gross_pay: 50)
    taxable_bonus_field(prior_item)
    rows = earnings_table(payroll_item)
    expect(rows.count { |row| row.first == "Bonus" }).to eq(2)
    expect(rows).to include([ "Bonus", "—", "—", "$50.00", "$100.00" ])
    expect(rows.map { |row| row[3].delete("$,").to_d }.sum).to eq(payroll_item.gross_pay)
  end

  [ "salary", "hourly", "contractor" ].each do |type|
    it "keeps legacy #{type} earnings and imported fields equal to gross" do
      payroll_item.update!(employee: create(:employee, :contractor, company: company)) if type == "contractor"
      payroll_item.update!(employment_type: type, bonus: 50, reported_tips: 0,
        custom_earnings: [], service_charge_wages: 25, gross_pay: type == "hourly" ? 285 : 1125)
      taxable_bonus_field(payroll_item, source: "import")

      rows = earnings_table(payroll_item)
      expect(rows.count { |row| row.first == "Bonus" }).to eq(2)
      expect(rows.map { |row| row[3].delete("$,").to_d }.sum).to eq(payroll_item.gross_pay)
    end
  end

  [ SalaryPayrollCalculator, HourlyPayrollCalculator, ContractorPayrollCalculator ].each do |calculator_class|
    it "does not duplicate taxable fields materialized by #{calculator_class}" do
      type = { SalaryPayrollCalculator => "salary", HourlyPayrollCalculator => "hourly",
        ContractorPayrollCalculator => "contractor" }.fetch(calculator_class)
      worker = create(:employee, type.to_sym, company: company)
      item = create(:payroll_item, employee: worker, company: company, pay_period: pay_period,
        employment_type: type, pay_rate: type == "salary" ? 26_000 : 20, hours_worked: 8)
      taxable_bonus_field(item)
      calculator = calculator_class.new(worker, item)
      calculator.send(:calculate_gross_pay)
      calculator.send(:record_earnings_breakdown)
      item.save!

      expect(item.bonus).to be_zero
      expect(item.payroll_item_earnings.select { |earning| earning.label == "Bonus" }.map(&:category)).to eq([ "other" ])
      rows = earnings_table(item)
      expect(rows.count { |row| row.first == "Bonus" }).to eq(1)
      expect(rows.map { |row| row[3].delete("$,").to_d }.sum).to eq(item.gross_pay)
      expect(PayrollEarningsYtdBreakdown.new(item).call.sum(&:current)).to eq(item.gross_pay)
      expect(PayrollItemDisclosure.new(item).as_json[:earnings].sum { |row| row[:amount].to_d }).to eq(item.gross_pay)
    end
  end

  it "retains the residual contract fee for a legacy zero-hour hourly contractor" do
    worker = create(:employee, :contractor, company: company, contractor_pay_type: "hourly")
    payroll_item.update!(employee: worker, employment_type: "contractor", hours_worked: 0,
      bonus: 0, reported_tips: 0, custom_earnings: [], gross_pay: 1000)

    rows = earnings_table(payroll_item)
    expect(rows.first.first).to eq("Contract Fee")
    expect(rows.map { |row| row[3].delete("$,").to_d }.sum).to eq(payroll_item.gross_pay)
  end

  it "shows negative saved service charges rather than inflating legacy salary" do
    payroll_item.update!(employment_type: "salary", bonus: 0, reported_tips: 0,
      custom_earnings: [], service_charge_wages: -25, gross_pay: 975)

    rows = earnings_table(payroll_item)
    expect(rows).to include([ "Service Charges", "—", "—", "-$25.00", "-$25.00" ])
    expect(rows.map { |row| row[3].delete("$,").to_d }.sum).to eq(payroll_item.gross_pay)
  end

  describe "per-row earnings YTD" do
    def calculated_item(worker, type, pay_date, **attributes)
      period = create(:pay_period, :committed, company: company, start_date: pay_date - 14, end_date: pay_date - 4, pay_date: pay_date)
      item = create(:payroll_item, company: company, employee: worker, pay_period: period, employment_type: type,
        pay_rate: worker.pay_rate, hours_worked: 0, **attributes)
      yield item if block_given?
      calculator = { "hourly" => HourlyPayrollCalculator, "salary" => SalaryPayrollCalculator,
        "contractor" => ContractorPayrollCalculator }.fetch(type).new(worker, item)
      calculator.send(:calculate_gross_pay)
      calculator.send(:record_earnings_breakdown)
      item.save!
      item
    end

    def hourly_worker = create(:employee, :hourly, company: company, pay_rate: 14.37)
    def salaried_worker = create(:employee, :salary, company: company, pay_rate: 41_234.56, pay_frequency: "biweekly")

    def statement_rows(item) = earnings_table(PayrollItem.find(item.id))

    def statement_lines(item)
      reader = PDF::Reader.new(StringIO.new(described_class.new(PayrollItem.find(item.id)).generate))
      [ reader.page_count, reader.pages.map(&:text).join("\n").gsub(/ +/, " ") ]
    end

    def money(cell) = cell.delete("$,").to_d

    def expect_rows_to_foot(item, rows)
      gross_ytd = described_class.new(item).send(:pay_ytd_total)
      expect(rows.sum { |row| money(row[3]) }).to eq(item.gross_pay)
      expect(rows.sum { |row| money(row[4]) }).to eq(gross_ytd)
    end

    it "prints wages, overtime and tips with their own YTD in the rendered statement" do
      worker = hourly_worker
      3.times do |index|
        calculated_item(worker, "hourly", Date.new(2026, 1, 15) + (index * 14), hours_worked: 76.33, overtime_hours: 2.25, reported_tips: 212.15)
      end
      item = calculated_item(worker, "hourly", Date.new(2026, 2, 26), hours_worked: 80.5, overtime_hours: 3.75, reported_tips: 188.4)

      rows = statement_rows(item)
      expect(rows).to eq([
        [ "Regular Pay", "80.50", "$14.37", "$1,156.79", "$4,447.37" ],
        [ "Overtime Pay", "3.75", "$21.56", "$80.83", "$226.33" ],
        [ "Tips", "—", "—", "$188.40", "$824.85" ]
      ])
      expect_rows_to_foot(item, rows)

      page_count, text = statement_lines(item)
      expect(page_count).to eq(1)
      expect(text).to include("Regular Pay 80.50 $14.37 $1,156.79 $4,447.37", "Tips — — $188.40 $824.85", "GROSS PAY $1,426.02 $5,498.55")
    end

    it "prints salary, bonus, service charges and other earnings with their own YTD" do
      worker = salaried_worker
      calculated_item(worker, "salary", Date.new(2026, 1, 15), bonus: 250, service_charge_wages: 310.55)
      calculated_item(worker, "salary", Date.new(2026, 1, 29), service_charge_wages: 95.2)
      item = calculated_item(worker, "salary", Date.new(2026, 2, 12), bonus: 100, service_charge_wages: 45.75,
        custom_earnings: [ { "label" => "Chief Stipend", "amount" => 75 } ])

      rows = statement_rows(item)
      expect(rows).to contain_exactly(
        [ "Salary", "—", "—", "$1,585.94", "$4,757.82" ],
        [ "Service Charges", "—", "—", "$45.75", "$451.50" ],
        [ "Bonus", "—", "—", "$100.00", "$350.00" ],
        [ "Chief Stipend", "—", "—", "$75.00", "$75.00" ]
      )
      expect_rows_to_foot(item, rows)
    end

    it "keeps earlier components on the statement when they are absent from this paycheck" do
      worker = hourly_worker
      calculated_item(worker, "hourly", Date.new(2026, 1, 15), hours_worked: 80, reported_tips: 150, bonus: 300)
      change_compensation!(worker, employment_type: "salary", pay_rate: 41_234.56, salary_type: "annual", pay_frequency: "biweekly")
      item = calculated_item(worker, "salary", Date.new(2026, 1, 29))

      rows = statement_rows(item)
      expect(rows.first).to eq([ "Salary", "—", "—", "$1,585.94", "$1,585.94" ])
      expect(rows.drop(1)).to contain_exactly(
        [ "Regular Pay", "—", "—", "$0.00", "$1,149.60" ],
        [ "Tips", "—", "—", "$0.00", "$150.00" ],
        [ "Bonus", "—", "—", "$0.00", "$300.00" ]
      )
      expect_rows_to_foot(item, rows)
      expect(statement_lines(item).first).to eq(1)
    end

    it "keeps both summaries together when many earlier components lengthen the statement" do
      worker = hourly_worker
      calculated_item(worker, "hourly", Date.new(2026, 1, 15), hours_worked: 80, overtime_hours: 4, holiday_hours: 8, pto_hours: 8,
        reported_tips: 150, bonus: 300, service_charge_wages: 20,
        custom_earnings: (1..4).map { |index| { "label" => "Stipend #{index}", "amount" => 10 * index } })
      item = calculated_item(worker, "hourly", Date.new(2026, 1, 29), hours_worked: 80, non_taxable_pay: 20,
        custom_deductions: (1..8).map { |index| { "label" => "Deduction #{index}", "amount" => 5 } })

      reader = PDF::Reader.new(StringIO.new(described_class.new(PayrollItem.find(item.id)).generate))
      expect(reader.page_count).to eq(2)
      expect(reader.pages.first.text).to include("GROSS PAY", "TOTAL DEDUCTIONS")
      expect(reader.pages.last.text).to include("NET PAY", "YEAR-TO-DATE SUMMARY", "Gross Earnings", "Net Pay")
    end

    # Review 2, point 2: a paycheck saved without earning rows is named by its
    # own pay type, not the worker's type today, and keeps its amounts.
    describe "a paycheck saved without earning rows after the worker changes type" do
      def saved_without_rows(worker, type, **attributes)
        item = calculated_item(worker, type, Date.new(2026, 1, 15), **attributes)
        item.payroll_item_earnings.destroy_all
        item
      end

      def printed(item) = [ statement_rows(item), statement_lines(item).last ]

      it "prints a contractor's fee as Contract Fee after the worker moves to salary" do
        worker = create(:employee, :contractor, company: company, pay_rate: 1_500)
        item = saved_without_rows(worker, "contractor")
        rows, = printed(item)
        expect(rows).to eq([ [ "Contract Fee", "—", "$1,500.00", "$1,500.00", "—" ] ])

        worker.update_columns(employment_type: "salary", salary_type: "annual", contractor_type: nil, pay_rate: 52_000)
        after_rows, text = printed(item)
        expect(after_rows).to eq(rows)
        expect(text).to include("Contract Fee")
        expect(text).not_to include("Salary", "/yr")
        expect(after_rows.sum { |row| money(row[3]) }).to eq(item.gross_pay)
      end

      it "prints a salaried paycheck as Salary after the worker becomes a contractor" do
        worker = salaried_worker
        item = saved_without_rows(worker, "salary")
        rows, = printed(item)
        expect(rows).to eq([ [ "Salary", "—", "$41,234.56/yr", "$1,585.94", "$1,585.94" ] ])

        worker.update_columns(employment_type: "contractor", contractor_type: "individual", contractor_pay_type: "flat_fee")
        after_rows, text = printed(item)
        # The line's own YTD prints "—" once the worker's type no longer matches the paycheck
        # (PayrollEarningsYtdBreakdown#unstored_pay_basis_established?); the year total stays.
        expect(after_rows.map { |row| row.first(4) }).to eq(rows.map { |row| row.first(4) })
        expect(text).to include("Gross Earnings $1,585.94")
        expect(text).to include("Salary")
        expect(text).not_to include("Contract Fee")
        expect(after_rows.sum { |row| money(row[3]) }).to eq(item.gross_pay)
      end

      it "keeps an hourly contractor's hours after the worker moves to a flat fee or to W-2" do
        worker = create(:employee, :contractor, company: company, contractor_pay_type: "hourly", pay_rate: 40)
        item = saved_without_rows(worker, "contractor", hours_worked: 10)
        rows, = printed(item)
        expect(rows).to eq([ [ "Regular", "10.00", "$40.00", "$400.00", "—" ] ])

        worker.update_columns(contractor_pay_type: "flat_fee", pay_rate: 1_500)
        expect(printed(item).first).to eq(rows)
        worker.update_columns(employment_type: "hourly", contractor_type: nil, contractor_pay_type: nil, pay_rate: 20)
        after_rows, text = printed(item)
        expect(after_rows).to eq(rows)
        expect(text).not_to include("Contract Fee", "Salary")
        expect(after_rows.sum { |row| money(row[3]) }).to eq(item.gross_pay)
      end

      it "reads the pay type the paycheck's calculation saved before the amounts" do
        worker = create(:employee, :contractor, company: company, pay_rate: 400)
        item = saved_without_rows(worker, "contractor", hours_worked: 10)
        # A flat fee of $400 with 10 hours on the clock: the saved type says it was not paid by the hour.
        item.update_columns(calculation_context_snapshot: { "employee" => { "contractor_pay_type" => "flat_fee" } }, pay_rate: 40)
        worker.update_columns(contractor_pay_type: "hourly", pay_rate: 40)
        expect(statement_rows(item)).to eq([ [ "Contract Fee", "—", "$40.00", "$400.00", "—" ] ])

        item.update_columns(calculation_context_snapshot: { "employee" => { "contractor_pay_type" => "hourly" } })
        worker.update_columns(contractor_pay_type: "flat_fee", pay_rate: 1_500)
        expect(statement_rows(item)).to eq([ [ "Regular", "10.00", "$40.00", "$400.00", "—" ] ])
      end
    end

    it "itemizes items saved without earning rows under their existing labels" do
      worker = salaried_worker
      prior = calculated_item(worker, "salary", Date.new(2026, 1, 15), bonus: 100)
      item = calculated_item(worker, "salary", Date.new(2026, 1, 29), service_charge_wages: 20)
      [ prior, item ].each { |saved| saved.payroll_item_earnings.destroy_all }

      rows = statement_rows(item)
      expect(rows).to eq([
        [ "Salary", "—", "$41,234.56/yr", "$1,585.94", "$3,171.88" ],
        [ "Service Charges", "—", "—", "$20.00", "$20.00" ],
        [ "Bonus", "—", "—", "$0.00", "$100.00" ]
      ])
      expect_rows_to_foot(item, rows)

      worker = hourly_worker
      prior = calculated_item(worker, "hourly", Date.new(2026, 1, 15), hours_worked: 80, overtime_hours: 2, reported_tips: 50)
      item = calculated_item(worker, "hourly", Date.new(2026, 1, 29), hours_worked: 80, reported_tips: 25)
      [ prior, item ].each { |saved| saved.payroll_item_earnings.destroy_all }

      rows = statement_rows(item)
      expect(rows.first(2)).to eq([
        [ "Regular", "80.00", "$14.37", "$1,149.60", "$2,299.20" ],
        [ "Reported Tips", "—", "—", "$25.00", "$75.00" ]
      ])
      expect(rows.last).to eq([ "Overtime Pay", "—", "—", "$0.00", "$43.11" ])
      expect_rows_to_foot(item, rows)
    end

    it "carries an itemized opening balance into the rows without its reimbursements" do
      worker = hourly_worker
      apply_historical_ytd_balance(company: company, employee: worker,
        through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
        gross_pay: 5_300, non_taxable_pay: 300,
        source_breakdown: { "earnings_breakdown" => { "Hourly Pay" => "4000", "Overtime" => "400", "Paycheck Tips" => "600", "Reimb" => "300" } })
      item = calculated_item(worker, "hourly", Date.new(2026, 4, 15), hours_worked: 80, overtime_hours: 2, reported_tips: 80)

      rows = statement_rows(item)
      expect(rows).to contain_exactly(
        [ "Regular Pay", "80.00", "$14.37", "$1,149.60", "$1,149.60" ],
        [ "Overtime Pay", "2.00", "$21.56", "$43.11", "$443.11" ],
        [ "Tips", "—", "—", "$80.00", "$680.00" ],
        [ "Hourly Pay", "—", "—", "$0.00", "$4,000.00" ]
      )
      expect_rows_to_foot(item, rows)
    end

    it "labels imported YTD Regular rows as Regular (prior payroll) alongside Regular Pay" do
      worker = hourly_worker
      apply_historical_ytd_balance(company: company, employee: worker,
        through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
        gross_pay: 800, non_taxable_pay: 0,
        source_breakdown: { "earnings_breakdown" => { "Regular" => "800.00" } })
      item = calculated_item(worker, "hourly", Date.new(2026, 4, 15), hours_worked: 80)

      rows = statement_rows(item)
      expect(rows).to contain_exactly(
        [ "Regular Pay", "80.00", "$14.37", "$1,149.60", "$1,149.60" ],
        [ "Regular (prior payroll)", "—", "—", "$0.00", "$800.00" ]
      )
      expect_rows_to_foot(item, rows)
    end

    context "when row YTD cannot be derived" do
      it "keeps dashes for an opening balance that was not itemized and retains the YTD total" do
        worker = hourly_worker
        apply_historical_ytd_balance(company: company, employee: worker,
          through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
          gross_pay: 5_000, non_taxable_pay: 0, source_breakdown: {})
        item = calculated_item(worker, "hourly", Date.new(2026, 4, 15), hours_worked: 80, reported_tips: 80)

        expect(statement_rows(item)).to eq([
          [ "Regular Pay", "80.00", "$14.37", "$1,149.60", "—" ],
          [ "Tips", "—", "—", "$80.00", "—" ]
        ])
        expect(statement_lines(item).last).to include("GROSS PAY $1,229.60 $6,229.60")
      end

      it "keeps dashes when same-label rows cannot be attributed separately" do
        worker = salaried_worker
        item = calculated_item(worker, "salary", Date.new(2026, 1, 15),
          custom_earnings: [ { "label" => "Stipend", "amount" => 25 } ])
        item.payroll_item_earnings.destroy_all
        item.update!(custom_earnings: [ { "label" => "Stipend", "amount" => 25 }, { "label" => "Stipend", "amount" => 30 } ],
          gross_pay: item.gross_pay + 30)

        rows = statement_rows(item)
        expect(rows.map(&:last).uniq).to eq([ "—" ])
        expect(rows.map(&:first)).to include("Salary", "Stipend")
      end

      it "keeps dashes on a correction without stored earning rows" do
        worker = hourly_worker
        original = calculated_item(worker, "hourly", Date.new(2026, 1, 15), hours_worked: 80)
        period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 1, 16), end_date: Date.new(2026, 1, 20), pay_date: Date.new(2026, 1, 29))
        correction = create(:payroll_item, company: company, employee: worker, pay_period: period, employment_type: "hourly",
          pay_rate: 14.37, hours_worked: 0, gross_pay: -143.70, net_pay: 0, correction_for_payroll_item_id: original.id)

        expect(statement_rows(correction)).to eq([ [ "Taxable earnings adjustment", "—", "—", "-$143.70", "—" ] ])
      end
    end

    context "when the database returns saved earnings out of entry order" do
      it "keeps the employee stub fingerprint stable when the association is loaded in reverse order" do
        item = calculated_item(hourly_worker, "hourly", Date.new(2026, 4, 15), hours_worked: 80, reported_tips: 80)
        fingerprint = described_class.new(item, employee_copy: true).employee_payroll_facts_sha256
        reversed = item.earnings_in_entry_order.reverse
        expect(reversed.size).to be > 1
        allow(item).to receive(:payroll_item_earnings).and_return(reversed)

        expect(described_class.new(item, employee_copy: true).employee_payroll_facts_sha256).to eq(fingerprint)
      end

      it "still prints them in entry order on the row-level and fallback paths" do
        worker = hourly_worker
        apply_historical_ytd_balance(company: company, employee: worker,
          through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
          gross_pay: 5_000, non_taxable_pay: 0, source_breakdown: { "earnings_breakdown" => [] })
        item = calculated_item(worker, "hourly", Date.new(2026, 4, 15), hours_worked: 80, reported_tips: 80)
        allow(PayrollItem).to receive(:find).and_wrap_original do |original, *args|
          original.call(*args).tap do |found|
            reversed = found.association(:payroll_item_earnings).reader.to_a.sort_by(&:id).reverse
            allow(found).to receive(:payroll_item_earnings).and_return(reversed)
          end
        end

        expect(statement_rows(item).map(&:first)).to eq([ "Regular Pay", "Tips" ])
        expect(statement_lines(item).last.index("Regular Pay")).to be < statement_lines(item).last.index("Tips")
      end
    end

    context "when an applied opening balance has a malformed earnings breakdown" do
      [ nil, [], [ { "label" => "Regular Pay", "amount" => "5000" } ], "not itemized", 7, { "Regular Pay" => "NaN" }, { "Reimb" => "NaN" } ].each do |breakdown|
        it "renders with dashes and the YTD total for #{breakdown.inspect}" do
          worker = hourly_worker
          apply_historical_ytd_balance(company: company, employee: worker,
            through_period_end: Date.new(2026, 3, 31), through_pay_date: Date.new(2026, 4, 1),
            gross_pay: 5_000, non_taxable_pay: 0, source_breakdown: { "earnings_breakdown" => breakdown })
          item = calculated_item(worker, "hourly", Date.new(2026, 4, 15), hours_worked: 80, reported_tips: 80)

          expect(statement_rows(item)).to eq([
            [ "Regular Pay", "80.00", "$14.37", "$1,149.60", "—" ],
            [ "Tips", "—", "—", "$80.00", "—" ]
          ])
          text = statement_lines(item).last
          expect(text).to include("GROSS PAY $1,229.60 $6,229.60")
          expect(text).not_to include("NaN")
        end
      end
    end

    context "when taxable payroll fields share a label" do
      def allowance(item, amount, category:)
        item.payroll_item_field_entries.create!(label: "Allowance", kind: "addition", tax_treatment: "taxable_addition",
          category: category, amount: amount, source: "manual", active: true)
      end

      it "keeps the current field's own YTD when another field's mirror has the same label" do
        worker = salaried_worker
        calculated_item(worker, "salary", Date.new(2026, 1, 15)) { |item| allowance(item, 100, category: "benefit") }
        item = calculated_item(worker, "salary", Date.new(2026, 1, 29)) { |saved| allowance(saved, 50, category: "other") }

        expect(statement_rows(item)).to eq([
          [ "Salary", "—", "—", "$1,585.94", "—" ],
          [ "Allowance", "—", "—", "$50.00", "$50.00" ]
        ])
      end

      it "keeps dashes when different fields would merge into an earlier-component row" do
        worker = salaried_worker
        calculated_item(worker, "salary", Date.new(2026, 1, 15)) { |item| allowance(item, 100, category: "benefit") }
        calculated_item(worker, "salary", Date.new(2026, 1, 29)) { |item| allowance(item, 50, category: "other") }
        item = calculated_item(worker, "salary", Date.new(2026, 2, 12))

        expect(statement_rows(item)).to eq([ [ "Salary", "—", "—", "$1,585.94", "—" ] ])
      end

      it "keeps dashes when a one-time earning shares the field's label" do
        worker = salaried_worker
        calculated_item(worker, "salary", Date.new(2026, 1, 15), custom_earnings: [ { "label" => "Allowance", "amount" => 100 } ])
        item = calculated_item(worker, "salary", Date.new(2026, 1, 29)) { |saved| allowance(saved, 50, category: "other") }

        expect(statement_rows(item)).to include([ "Allowance", "—", "—", "$50.00", "$50.00" ], [ "Salary", "—", "—", "$1,585.94", "—" ])
      end

      it "itemizes the field when one identity carries through the year" do
        worker = salaried_worker
        calculated_item(worker, "salary", Date.new(2026, 1, 15)) { |item| allowance(item, 100, category: "other") }
        item = calculated_item(worker, "salary", Date.new(2026, 1, 29)) { |saved| allowance(saved, 50, category: "other") }

        rows = statement_rows(item)
        expect(rows).to contain_exactly(
          [ "Salary", "—", "—", "$1,585.94", "$3,171.88" ],
          [ "Allowance", "—", "—", "$50.00", "$150.00" ]
        )
        expect_rows_to_foot(item, rows)
      end
    end

    context "for an hourly contractor after earlier paychecks saved contractor OT rows" do
      let(:worker) { create(:employee, :contractor, company: company, pay_rate: 30, contractor_pay_type: "hourly") }

      def contractor_item(pay_date, regular, overtime, overtime_rate:)
        period = create(:pay_period, :committed, company: company, start_date: pay_date - 14, end_date: pay_date - 4, pay_date: pay_date)
        regular_amount = (regular * 30).to_d
        overtime_amount = (overtime * overtime_rate).to_d
        create(:payroll_item, company: company, employee: worker, pay_period: period, employment_type: "contractor", pay_rate: 30,
          hours_worked: regular, overtime_hours: overtime, gross_pay: regular_amount + overtime_amount, net_pay: regular_amount + overtime_amount).tap do |item|
          item.payroll_item_earnings.create!(category: "regular", label: "Contract Labor", hours: regular, rate: 30, amount: regular_amount)
          item.payroll_item_earnings.create!(category: "overtime", label: "Contract OT", hours: overtime, rate: overtime_rate, amount: overtime_amount) if overtime.positive?
        end
      end

      it "folds the earlier OT into the contract row's YTD and lists no OT on the new statement" do
        prior = contractor_item(Date.new(2026, 1, 15), 40, 2, overtime_rate: 45)
        item = calculated_item(worker, "contractor", Date.new(2026, 1, 29), hours_worked: 40, overtime_hours: 1.2)

        rows = statement_rows(item)
        expect(rows).to eq([ [ "Contract Labor", "41.20", "$30.00", "$1,236.00", "$2,526.00" ] ])
        expect_rows_to_foot(item, rows)
        expect(statement_lines(item).last).not_to match(/\bOT\b|Overtime/)
        # The earlier paycheck still prints what it actually paid.
        expect(statement_rows(prior)).to eq([
          [ "Contract Labor", "40.00", "$30.00", "$1,200.00", "$1,200.00" ],
          [ "Contract OT", "2.00", "$45.00", "$90.00", "$90.00" ]
        ])
      end
    end

    context "with contractor items saved without earning rows" do
      def contractor(pay_type) = create(:employee, :contractor, company: company, pay_rate: 20, contractor_pay_type: pay_type)

      def unstored_contractor_item(worker, pay_date, saved_pay_type:, **attributes)
        period = create(:pay_period, :committed, company: company, start_date: pay_date - 14, end_date: pay_date - 4, pay_date: pay_date)
        snapshot = saved_pay_type ? { "employee" => { "contractor_pay_type" => saved_pay_type } } : {}
        create(:payroll_item, company: company, employee: worker, pay_period: period, employment_type: "contractor", pay_rate: 20,
          hours_worked: 0, **attributes).tap { |item| item.update_columns(calculation_context_snapshot: snapshot) }
      end

      it "keeps an hourly contractor's override as a contract fee rather than hours" do
        item = unstored_contractor_item(contractor("hourly"), Date.new(2026, 1, 15), saved_pay_type: "hourly",
          salary_override: 200, hours_worked: 10, gross_pay: 200)

        expect(statement_rows(item)).to eq([ [ "Contract Fee", "—", "$20.00", "$200.00", "—" ] ])
      end

      it "does not fold a saved flat fee into hourly YTD after the profile changes" do
        worker = contractor("flat_fee")
        unstored_contractor_item(worker, Date.new(2026, 1, 15), saved_pay_type: "flat_fee", hours_worked: 25, gross_pay: 500)
        change_compensation!(worker, effective_on: "2026-01-16", contractor_pay_type: "hourly")
        item = calculated_item(worker, "contractor", Date.new(2026, 1, 29), hours_worked: 10)

        expect(statement_rows(item)).to eq([ [ "Contract Labor", "10.00", "$20.00", "$200.00", "—" ] ])
      end

      it "keeps dashes when no saved pay basis exists" do
        item = unstored_contractor_item(contractor("flat_fee"), Date.new(2026, 1, 15), saved_pay_type: nil, gross_pay: 500)

        expect(statement_rows(item)).to eq([ [ "Contract Fee", "—", "$20.00", "$500.00", "—" ] ])
      end

      it "itemizes when the saved basis agrees with the profile" do
        worker = contractor("flat_fee")
        unstored_contractor_item(worker, Date.new(2026, 1, 15), saved_pay_type: "flat_fee", gross_pay: 500)
        item = unstored_contractor_item(worker, Date.new(2026, 1, 29), saved_pay_type: "flat_fee", gross_pay: 300)

        rows = statement_rows(item)
        expect(rows).to eq([ [ "Contract Fee", "—", "$20.00", "$300.00", "$800.00" ] ])
        expect_rows_to_foot(item, rows)
      end
    end

    context "when stored earning rows omit saved earnings whose amounts cancel" do
      def omit_offsetting_earnings(item)
        item.update_columns(bonus: 25, service_charge_wages: -25)
      end

      it "prints the saved earnings with dashes on the current statement" do
        item = calculated_item(hourly_worker, "hourly", Date.new(2026, 1, 15), hours_worked: 80)
        omit_offsetting_earnings(item)

        expect(statement_rows(item)).to eq([
          [ "Regular Pay", "80.00", "$14.37", "$1,149.60", "—" ],
          [ "Bonus", "—", "—", "$25.00", "—" ],
          [ "Service Charges", "—", "—", "-$25.00", "—" ]
        ])
      end

      it "keeps dashes on later statements because the earlier omission cannot be attributed" do
        worker = hourly_worker
        omit_offsetting_earnings(calculated_item(worker, "hourly", Date.new(2026, 1, 15), hours_worked: 80))
        item = calculated_item(worker, "hourly", Date.new(2026, 1, 29), hours_worked: 80)

        expect(statement_rows(item)).to eq([ [ "Regular Pay", "80.00", "$14.37", "$1,149.60", "—" ] ])
      end
    end

    it "does not change the saved payroll record" do
      worker = hourly_worker
      item = calculated_item(worker, "hourly", Date.new(2026, 1, 15), hours_worked: 80, reported_tips: 20)
      before = item.reload.attributes

      described_class.new(item).generate

      expect(item.reload.attributes).to eq(before)
    end
  end

  it "prints legacy insurance and loan YTD values when those rows are visible" do
    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    create(
      :payroll_item,
      pay_period: prior_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8,
      insurance_payment: 30,
      loan_payment: 15,
      gross_pay: 160,
      net_pay: 115,
      total_deductions: 45
    )
    payroll_item.update!(insurance_payment: 10, loan_payment: 5, total_deductions: payroll_item.total_deductions.to_f + 15)

    pdf = described_class.new(payroll_item).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")

    expect(text).to include("Health Insurance")
    expect(text).to include("Loan Repayment")
    expect(text).to include("$40.00")
    expect(text).to include("$20.00")
  end

  it "prints a direct loan and a separate named loan field on the same stub" do
    field = PayrollFieldDefinition.create!(company: company, name: "Loan - Devon Holbrook",
      kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", amount_type: "fixed")
    payroll_item.payroll_item_field_entries.create!(payroll_field_definition: field,
      label: field.name, kind: "deduction", tax_treatment: "post_tax_deduction",
      category: "loan", amount: BigDecimal("250"), source: "employee_default")
    payroll_item.update!(loan_deduction: BigDecimal("300.00"), loan_payment: BigDecimal("550.00"))

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n")

    expect(text).to include("Loan Repayment")
    expect(text).to include("Loan - Devon Holbrook")
    expect(text).to include("$300.00")
    expect(text).to include("$250.00")
  end

  it "prints legacy itemized deductions and includes them in YTD total deductions" do
    deduction_type = DeductionType.create!(
      company: company,
      name: "Garnishment",
      category: "post_tax",
      sub_category: "garnishment"
    )
    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    prior_item = create(:payroll_item,
      pay_period: prior_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8)
    prior_item.payroll_item_deductions.create!(
      deduction_type: deduction_type,
      label: "Garnishment",
      category: "post_tax",
      amount: 12
    )
    payroll_item.payroll_item_deductions.create!(
      deduction_type: deduction_type,
      label: "Garnishment",
      category: "post_tax",
      amount: 8
    )
    payroll_item.update!(custom_deductions: [])

    generator = described_class.new(payroll_item)
    text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")

    expect(text).to include("Garnishment")
    expect(text).to include("$20.00")
    expect(generator.send(:ytd_total_deductions)).to eq(20.0)
  end

  it "prints custom deductions by label" do
    pdf = described_class.new(payroll_item).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")

    expect(text).to include("Cash Advance")
  end

  it "prints treatment-aware payroll adjustments by label without duplicating non-taxable earnings" do
    payroll_item.update!(
      payroll_adjustments: [
        { "label" => "Taxable Bonus", "amount" => 100.0, "treatment" => "taxable_addition", "active" => true },
        { "label" => "Reimbursement", "amount" => 25.0, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Pre-Tax Deduction", "amount" => 10.0, "treatment" => "pre_tax_deduction", "active" => true },
        { "label" => "Post-Tax Deduction", "amount" => 15.0, "treatment" => "post_tax_deduction", "active" => true }
      ]
    )
    payroll_item.payroll_item_earnings.create!(category: "non_taxable", label: "Reimbursement", amount: 25.0)

    pdf = described_class.new(payroll_item).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")

    expect(text).to include("Taxable Bonus")
    expect(text).to include("NON-TAXABLE ADDITIONS")
    expect(text.scan("Reimbursement").count).to eq(1)
    expect(text).to include("Pre-Tax Deduction")
    expect(text).to include("Post-Tax Deduction")
  end

  it "prints total employer contribution YTD on pay stubs" do
    field = PayrollFieldDefinition.create!(
      company: company,
      name: "Employer Health",
      kind: "employer_contribution",
      tax_treatment: "employer_contribution",
      category: "insurance"
    )
    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    prior_item = create(:payroll_item,
      pay_period: prior_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8)
    prior_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Employer Health",
      kind: "employer_contribution",
      tax_treatment: "employer_contribution",
      category: "insurance",
      amount: 15,
      source: "manual",
      employee_paid: false,
      employer_paid: true
    )
    payroll_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Employer Health",
      kind: "employer_contribution",
      tax_treatment: "employer_contribution",
      category: "insurance",
      amount: 10,
      source: "manual",
      employee_paid: false,
      employer_paid: true
    )

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n")

    expect(text).to include("TOTAL EMPLOYER CONTRIBUTIONS")
    expect(text).to include("$25.00")
  end

  it "uses live tax YTD, not stale saved snapshots, and source-backed retirement in total deductions YTD" do
    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    create(:payroll_item,
      pay_period: prior_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8,
      withholding_tax: 999,
      social_security_tax: 999,
      medicare_tax: 999,
      retirement_payment: 999,
      roth_retirement_payment: 999)
    payroll_item.update!(
      ytd_withholding_tax: 10,
      ytd_social_security_tax: 20,
      ytd_medicare_tax: 5,
      ytd_retirement: 30,
      ytd_roth_retirement: 7,
      custom_deductions: []
    )

    # Three earlier taxes plus the earlier 401(k) and Roth rows, each 999.
    expect(described_class.new(payroll_item).send(:ytd_total_deductions)).to eq(4995.0)
  end

  it "keeps field histories separate while including all saved deductions in the YTD total" do
    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    prior_item = create(:payroll_item,
      pay_period: prior_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8)
    persist_legacy_configuration(PayrollItemFieldEntry, payroll_item: prior_item,
      label: "Rent Deduction",
      kind: "deduction",
      tax_treatment: "pre_tax_deduction",
      category: "insurance",
      amount: 999,
      source: "manual"
    )
    payroll_item.payroll_item_field_entries.create!(
      label: "Rent Deduction",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "rent",
      amount: 20,
      source: "manual"
    )
    persist_legacy_configuration(PayrollItemFieldEntry, payroll_item: payroll_item,
      label: "Uniform",
      kind: "deduction",
      tax_treatment: "pre_tax_deduction",
      category: "insurance",
      amount: 5,
      source: "manual"
    )

    generator = described_class.new(payroll_item)

    rent_entry = payroll_item.payroll_item_field_entries.find_by!(label: "Rent Deduction")
    expect(generator.send(:ytd_payroll_field_amount, rent_entry)).to eq(20.0)
    expect(PayrollStatementYtdBreakdown.new(payroll_item).deductions.sum(0.to_d, &:ytd)).to eq(1064.0)
  end

  it "prints earlier additional withholding when the current check has none" do
    prior_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 3, 15))
    create(:payroll_item,
      pay_period: prior_period,
      employee: employee,
      employment_type: "hourly",
      additional_withholding: 15)

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n")
    row = text.lines.find { |line| line.include?("Additional Guam income tax (W-4 4c)") }

    expect(row).to include("$0.00", "$15.00")
  end

  it "limits payroll field YTD values to the current calendar year" do
    field = PayrollFieldDefinition.create!(
      company: company,
      name: "Rent Deduction",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "rent"
    )
    prior_year_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2025, 12, 31))
    prior_year_item = create(:payroll_item,
      pay_period: prior_year_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8)
    prior_year_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Rent Deduction",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "rent",
      amount: 80,
      source: "manual"
    )
    payroll_item.payroll_item_field_entries.create!(
      payroll_field_definition: field,
      label: "Rent Deduction",
      kind: "deduction",
      tax_treatment: "post_tax_deduction",
      category: "rent",
      amount: 20,
      source: "manual"
    )

    entry = payroll_item.payroll_item_field_entries.find { |candidate| candidate.label == "Rent Deduction" }
    generator = described_class.new(payroll_item)

    expect(generator.send(:ytd_payroll_field_amount, entry)).to eq(20.0)
  end

  it "does not include later same-pay-date custom deductions in YTD custom deduction totals" do
    later_period = create(
      :pay_period,
      :committed,
      company: company,
      pay_date: pay_period.pay_date
    )
    create(
      :payroll_item,
      pay_period: later_period,
      employee: employee,
      employment_type: "hourly",
      pay_rate: 20,
      hours_worked: 8,
      custom_deductions: [ { "label" => "Cash Advance", "amount" => 60 } ],
      total_deductions: 60,
      gross_pay: 160,
      net_pay: 100
    )

    text = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate)).pages.map(&:text).join("\n")

    expect(text).to include("Cash Advance")
    expect(text).to include("$40.00")
    expect(text).not_to include("$100.00")
  end

  %w[calculated committed].each do |status|
    it "reconciles non-taxable pay, deductions and additional withholding in the #{status} YTD summary" do
      pay_period.update!(status: status, committed_at: status == "committed" ? Time.current : nil)
      payroll_item.update!(pay_rate: 10, hours_worked: 10, bonus: 0, reported_tips: 0, custom_earnings: [],
        gross_pay: 100, non_taxable_pay: 20, withholding_tax: 5,
        social_security_tax: 6.20, medicare_tax: 1.45, additional_withholding: 3,
        custom_deductions: [ { "label" => "Cash Advance", "amount" => 9 } ],
        total_deductions: 24.65, net_pay: 95.35, ytd_gross: 100,
        ytd_withholding_tax: 5, ytd_social_security_tax: 6.20, ytd_medicare_tax: 1.45, ytd_net: 95.35)

      reader = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate))
      ytd = reader.pages.map(&:text).join("\n").split("YEAR-TO-DATE SUMMARY").last.gsub(/\s+/, " ")
      expect(ytd).to include("Gross Earnings $100.00", "Non-Taxable Pay $20.00", "Additional Guam income tax (W-4 4c) $3.00",
        "Guam income tax $5.00", "Social Security $6.20", "Medicare $1.45", "Deductions $9.00", "Net Pay $95.35")
      expect(reader.page_count).to eq(1)
    end
  end

  it "keeps a standard earnings statement to one page" do
    payroll_item.payroll_item_earnings.create!(
      category: "regular",
      label: "Regular Pay",
      hours: 8,
      rate: 20,
      amount: 160
    )

    pdf = described_class.new(payroll_item).generate

    expect(PDF::Reader.new(StringIO.new(pdf)).page_count).to eq(1)
  end

  it "prints the generated timestamp in Guam time" do
    travel_to Time.utc(2026, 4, 29, 19, 48) do
      pdf = described_class.new(payroll_item).generate
      text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")

      expect(text).to include("Generated on April 30, 2026 at 05:48 AM Guam time")
    end
  end

  it "lets dense earnings statements flow to additional content pages without a footer-only page" do
    120.times do |index|
      payroll_item.payroll_item_earnings.create!(
        category: "other",
        label: "Supplemental Earning #{index + 1}",
        amount: 10 + index
      )
    end

    pdf = described_class.new(payroll_item).generate
    pages = PDF::Reader.new(StringIO.new(pdf)).pages

    expect(pages.count).to be > 1
    # SQL does not promise association order, and totals may occupy a final
    # content page. Verify every earning and distinguish content from a footer.
    earning_numbers = pages.flat_map { |page| page.text.scan(/Supplemental\s+Earning\s+(\d+)\b/).flatten.map(&:to_i) }
    expect(earning_numbers.sort).to eq((1..120).to_a)
    expect(pages.last.text).to match(/Supplemental\s+Earning|NET\s+PAY|YEAR-TO-DATE\s+SUMMARY/)
    expect(pages.last.text).to include("Generated on")
  end
end
