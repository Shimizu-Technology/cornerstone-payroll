# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe CheckGenerator do
  include HistoricalYtdBridgeFixtureHelper

  let(:company) do
    create(:company,
      name: "MoSa's Restaurant",
      address_line1: "123 Marine Drive",
      city: "Tamuning",
      state: "GU",
      zip: "96913",
      bank_name: "Bank of Guam",
      bank_address: "111 W Marine Corps Dr, Tamuning, GU 96913",
      next_check_number: 1042,
      check_stock_type: "bottom_check",
      check_offset_x: 0.0,
      check_offset_y: 0.0)
  end

  let(:pay_period) do
    create(:pay_period, :committed,
      company: company,
      start_date: Date.new(2026, 3, 1),
      end_date: Date.new(2026, 3, 14),
      pay_date: Date.new(2026, 3, 19))
  end

  let(:employee) do
    create(:employee,
      company: company,
      first_name: "John",
      last_name: "Santos",
      employment_type: "hourly",
      pay_rate: 15.24,
      address_line1: "123 Test St",
      city: "Barrigada",
      state: "GU",
      zip: "96913")
  end

  let(:payroll_item) do
    create(:payroll_item, :with_check,
      pay_period: pay_period,
      employee: employee,
      check_number: "1042",
      pay_rate: 15.24,
      hours_worked: 80,
      gross_pay: 1219.20,
      net_pay: 1008.14,
      withholding_tax: 120.00,
      social_security_tax: 75.59,
      medicare_tax: 17.68,
      total_deductions: 213.27)
  end

  subject(:generator) { described_class.new(payroll_item) }

  it "prints the legal name on the check face and both stubs" do
    [ [ "III", "John Santos III" ], [ nil, "John Santos" ] ].each do |suffix, legal_name|
      employee.update!(name_suffix: suffix)
      generator = described_class.new(payroll_item)
      reader = PDF::Reader.new(StringIO.new(generator.generate))

      expect(generator.render_input_payload.fetch("payee")).to eq(legal_name)
      expect(reader.pages.first.runs.map(&:text).count(legal_name)).to eq(3)
    end
  end

  it "keeps a check with a very long legal name on one stock page" do
    employee.update!(first_name: ("Example " * 40).strip, name_suffix: "III")

    reader = PDF::Reader.new(StringIO.new(generator.generate))

    expect(reader.page_count).to eq(1)
  end

  it "prints historical reimbursements only under OTHER PAY and adjusts the visible PAY total" do
    apply_historical_ytd_balance(
      company: company, employee: employee,
      through_period_end: Date.new(2026, 2, 28), through_pay_date: Date.new(2026, 3, 10),
      gross_pay: 2_000, non_taxable_pay: 300,
      source_breakdown: { "earnings_breakdown" => { "Regular Pay" => "1700", "Reimb" => "300" } }
    )

    expect(generator.send(:pay_rows).flatten.join(" ")).not_to include("Reimb")
    expect(generator.send(:pay_rows).last.last.fetch(:content)).to eq("2,919.20")
    expect(generator.send(:other_pay_rows).flatten.join(" ")).to include("Reimb", "300.00")
    expect(generator.render_input_payload.dig("summary", "ytd_gross")).to eq("2,919.20")
  end

  it "reconciles non-taxable pay in both copies of the check summary" do
    payroll_item.update!(gross_pay: 100, non_taxable_pay: 20, withholding_tax: 5, social_security_tax: 6.20, medicare_tax: 1.45,
      total_deductions: 12.65, net_pay: 107.35)
    text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")
    expect(text.scan(/SUMMARY[\s\S]*?Non-Taxable Pay/).size).to eq(2)
    expect(text).to include("100.00", "20.00", "12.65", "107.35")
    expect(text).not_to include("[SUMMARY]")
  end

  it "includes both a direct loan and a separate loan field in check deductions" do
    field = PayrollFieldDefinition.create!(company: company, name: "Loan - Devon Holbrook",
      kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", amount_type: "fixed")
    payroll_item.payroll_item_field_entries.create!(payroll_field_definition: field,
      label: field.name, kind: "deduction", tax_treatment: "post_tax_deduction",
      category: "loan", amount: BigDecimal("250"), source: "employee_default")
    payroll_item.update!(loan_deduction: BigDecimal("300.00"), loan_payment: BigDecimal("550.00"))

    expect(generator.send(:deduction_rows)).to include(
      [ "Loan Repayment", "300.00", "300.00" ],
      [ "Loan - Devon Holbrook", "250.00", "250.00" ]
    )
    expect(generator.send(:cur_deds)).to eq(BigDecimal("550.00"))
  end

  # A contractor check has no tax rows, but the deductions withheld from it
  # print on both stubs, as on the earnings statement, so the summary adds up.
  describe "contractor paychecks" do
    let(:contractor) do
      create(:employee, :contractor, company: company, first_name: "Reed", last_name: "Sample",
        address_line1: "9 Test Ave", city: "Hagatna", state: "GU", zip: "96910")
    end
    let(:loan_field) do
      PayrollFieldDefinition.create!(company: company, name: "Truck loan", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "loan", amount_type: "fixed")
    end

    let!(:tax_table) { create(:tax_table) }
    let(:draft_period) { create(:pay_period, company: company) }

    # Calculated as payroll would be: the loan field mirrors into a deduction
    # row, the custom deduction stays on the item, and net is gross less both.
    def contractor_check(loan: nil, custom: nil)
      if loan
        EmployeePayrollField.create!(employee: contractor, payroll_field_definition: loan_field, amount: loan, active: true)
      end
      item = create(:payroll_item, pay_period: draft_period, employee: contractor, company: company,
        employment_type: "contractor", salary_override: 2_500,
        custom_deductions: custom ? [ { "label" => "Tool rental", "amount" => custom } ] : [])
      item.calculate!
      item.update!(check_number: "1043")
      item.reload
    end

    def amount(text)
      BigDecimal(text.delete(","))
    end

    def expect_summary_to_reconcile!(payload, gross:, deductions:, net:)
      summary = payload.fetch("summary")
      expect(summary.values_at("gross", "taxes", "deductions", "net_pay")).to eq([ gross, "0.00", deductions, net ])
      expect(amount(summary["gross"]) - amount(summary["taxes"]) - amount(summary["deductions"])).to eq(amount(summary["net_pay"]))
    end

    {
      "bottom_check" => :generate,
      "top_check" => :generate,
      "bottom_check rehearsal preview" => :generate_rehearsal_preview,
      "bottom_check void copy" => :generate_voided
    }.each do |layout, render|
      it "prints the withheld deductions on both stubs of a #{layout} so total pay less deductions is net pay" do
        company.update!(check_stock_type: layout.split.first)
        item = contractor_check(loan: 60)
        generator = described_class.new(item)
        payload = generator.render_input_payload

        expect(payload.fetch("tax_rows")).to eq([])
        expect(payload.fetch("deduction_rows").first).to eq([ "Truck loan", "60.00", "60.00" ])
        expect(payload.fetch("deduction_rows").last.map { |cell| cell.fetch(:content) }).to eq([ "TOTAL", "60.00", "60.00" ])
        expect_summary_to_reconcile!(payload, gross: "2,500.00", deductions: "60.00", net: "2,440.00")

        text = PDF::Reader.new(StringIO.new(generator.public_send(render))).pages.map(&:text).join("\n")
        expect(text.scan("Truck loan").size).to eq(2)
        expect(text).to include("2,500.00", "2,440.00")
        expect(text).not_to include("Social Security")
      end
    end

    it "prints payroll field and custom deductions together" do
      item = contractor_check(loan: 60, custom: 15)
      payload = described_class.new(item).render_input_payload

      expect(payload.fetch("deduction_rows").map(&:first)).to include("Truck loan", "Tool rental")
      expect_summary_to_reconcile!(payload, gross: "2,500.00", deductions: "75.00", net: "2,425.00")
    end

    it "prints no deduction rows and net equal to total pay when nothing was withheld" do
      item = contractor_check
      generator = described_class.new(item)
      payload = generator.render_input_payload

      expect(payload.fetch("tax_rows")).to eq([])
      expect(payload.fetch("deduction_rows")).to eq([])
      expect_summary_to_reconcile!(payload, gross: "2,500.00", deductions: "0.00", net: "2,500.00")
      expect(PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")).to include("2,500.00")
    end
  end

  describe "captured prior-period work on paper stubs" do
    include PriorPeriodEarningsFixture

    it "prints exact cross-year dates and OT on both copies without changing saved pay" do
      captured_prior_period_earnings(payroll_item)
      before = payroll_item.attributes
      reader = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate))
      expect(reader.page_count).to eq(1)
      text = reader.pages.first.text
      expect(text.scan("12/31/25").size).to eq(4)
      expect(text.scan("09/15/26").size).to eq(4)
      expect(text.scan("Prior-period OT").size).to eq(2)
      expect(text).to include("4.25", "42.50", "30.00")
      expect(text).not_to include("[TABLE]", "[SUMMARY]")
      expect(payroll_item.reload.attributes).to eq(before)
      File.binwrite(ENV.fetch("PRIOR_PERIOD_PDF_DIR") + "/paper-check.pdf", described_class.new(payroll_item).generate_rehearsal_preview) if ENV["PRIOR_PERIOD_PDF_DIR"]
    end

    it "retains original dates and OT on prior-paycheck rows shown only in YTD" do
      captured_prior_period_earnings(payroll_item)
      later = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 30))
      later_item = create(:payroll_item, pay_period: later, employee: employee, hours_worked: 1, pay_rate: 10, gross_pay: 10, net_pay: 10)
      later_item.payroll_item_earnings.create!(category: "regular", label: "Regular Pay", hours: 1, rate: 10, amount: 10)
      rows = described_class.new(later_item).render_input_payload.fetch("pay_rows")
      prior_ot = rows.find { |row| row.first.to_s.start_with?("Prior-period OT") }
      expect(prior_ot.first).to include("12/31/25", "09/15/26")
      expect(prior_ot[3]).to eq("0.00")
      expect(prior_ot[4]).to eq("30.00")
    end

    it "keeps mixed source-kind dates and OT visible without splitting financial rows" do
      captured_prior_period_earnings(payroll_item)
      rates = payroll_item.wage_rate_hours.deep_dup
      rates.last["source_lines"].last["source_kind"] = "correction"
      payroll_item.update!(wage_rate_hours: rates)
      before = payroll_item.attributes
      reader = PDF::Reader.new(StringIO.new(described_class.new(payroll_item).generate))
      expect(reader.page_count).to eq(1)
      text = reader.pages.first.text
      expect(text.scan("Prior-period OT").size).to eq(2)
      expect(text.scan("Correction OT").size).to eq(2)
      expect(text.scan("12/31/25").size).to eq(4)
      expect(text.scan("09/15/26").size).to eq(4)
      expect(text).not_to include("[TABLE]")
      expect(payroll_item.reload.attributes).to eq(before)
    end

    it "refuses crowded earnings instead of losing work dates or overlapping sections" do
      allow(generator).to receive(:pay_rows).and_return(20.times.map { [ "Prior-period OT\n09/15/26\nAdmin Duties", "1", "10", "10", "10" ] })
      expect { generator.generate }.to raise_error(ArgumentError, /earnings cannot fit readably/)
    end
  end

  describe "#generate" do
    subject(:pdf) { generator.generate }

    it "returns a valid PDF binary" do
      expect(pdf).to start_with("%PDF")
    end

    it "produces a non-empty PDF" do
      expect(pdf.bytesize).to be > 5_000
    end

    it "returns a String (binary)" do
      expect(pdf).to be_a(String)
    end

    it "does not print decorative markers or a duplicate memo label on the check face" do
      text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")

      expect(text).not_to include("**")
      expect(text).not_to include("*****")
      expect(text).not_to include("Memo:")
      expect(text).not_to include("BENEFITS")
      expect(text).not_to include("Pay Period:")
    end

    it "prints the employee mailing address on the check face" do
      text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")

      expect(text).to include("123 Test St")
      expect(text).to include("Barrigada, GU 96913")
    end

    it "prints tips paid out as a deduction when present" do
      payroll_item.update!(tips_paid_out: 45.0, total_deductions: payroll_item.total_deductions + 45.0)

      text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")

      expect(text).to include("Tips Paid Out")
      expect(text).to include("45.00")
    end

    it "prints custom deductions as labeled deductions on the check stubs" do
      payroll_item.update!(
        custom_deductions: [ { "label" => "Cash Advance", "amount" => 40.0 } ],
        total_deductions: payroll_item.total_deductions + 40.0,
        net_pay: payroll_item.net_pay - 40.0
      )

      text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")

      expect(text).to include("Cash Advance")
      expect(text).to include("40.00")
    end

    it "keeps the full names of distinct loan fields and other pay on the stub" do
      field = PayrollFieldDefinition.create!(company: company, name: "Loan - Devon Holbrook",
        kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", amount_type: "fixed")
      payroll_item.payroll_item_field_entries.create!(payroll_field_definition: field,
        label: field.name, kind: "deduction", tax_treatment: "post_tax_deduction",
        category: "loan", amount: BigDecimal("250"), source: "employee_default")
      payroll_item.update!(custom_earnings: [ { "label" => "Auto Loan Reimbursement", "amount" => 121.0 } ])

      text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")

      expect(text).to include("Loan - Devon Holbrook")
      expect(text).to include("Auto Loan Reimbursement")
      expect(text).not_to include("Auto Loan Reimburs..")
    end

    it "bounds unusually long labels while keeping the deduction and summary readable" do
      long_label = "Loan - Devon Holbrook Extra Long Reimbursement Installment Reference Number"
      field = PayrollFieldDefinition.create!(company: company, name: long_label,
        kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", amount_type: "fixed")
      payroll_item.payroll_item_field_entries.create!(payroll_field_definition: field,
        label: long_label, kind: "deduction", tax_treatment: "post_tax_deduction",
        category: "loan", amount: BigDecimal("250"), source: "employee_default")

      reader = PDF::Reader.new(StringIO.new(generator.generate))
      text = reader.pages.map(&:text).join("\n")

      expect(reader.page_count).to eq(1)
      expect(text).to include("Loan - Devon Holbrook Extra Long", "Reimbursemen...")
      expect(text).to include("SUMMARY", "NET PAY")
      expect(text).not_to include("[TABLE]")
    end

    it "keeps details and summary below crowded statement tables" do
      crowded_rows = [
        [ "Allotment - Daniel", "400.00", "8,000.00" ],
        [ "Rent Reimbursement", "150.00", "3,000.00" ],
        [ "Auto Loan Reimbursement", "100.00", "1,600.00" ],
        [ "Loan (Nora Lee)", "0.00", "350.00" ],
        [ "Loan - Daniel Carter", "0.00", "300.00" ],
        [ "ER 401(k) Pre-Tax", "200.00", "4,200.00" ]
      ]
      crowded_deduction_rows = [
        [ "401(k) Pre-Tax", "500.00", "10,500.00" ],
        [ "Loan", "0.00", "350.00" ],
        [ "Loan - Devon Holbrook", "0.00", "2,500.00" ],
        [ "Health Insurance", "100.00", "2,100.00" ],
        [ "Remittance ID 0000101", "150.00", "3,150.00" ],
        [ "Tips Paid Out", "0.00", "1,200.00" ],
        [ { content: "TOTAL", font_style: :bold }, { content: "750.00", font_style: :bold }, { content: "19,800.00", font_style: :bold } ]
      ]
      allow(generator).to receive(:other_pay_rows).and_return(crowded_rows)
      allow(generator).to receive(:deduction_rows).and_return(crowded_deduction_rows)

      page = PDF::Reader.new(StringIO.new(generator.generate)).pages.first
      stub_bottoms = CheckGenerator.page_layout_metadata(company)
        .values_at(:stub1_section_bottom, :stub2_section_bottom)
      stub_bottoms.each do |stub_bottom|
        stub_runs = page.runs.select { |run| run.y.between?(stub_bottom, stub_bottom + CheckGenerator::SECTION_HEIGHT) }
        other_pay_bottom = stub_runs.filter_map do |run|
          run.y if crowded_rows.flatten.include?(run.text)
        end.min
        pay_period_top = stub_runs.find { |run| run.text == "Pay Period" }.y
        deduction_bottom = stub_runs.filter_map do |run|
          run.y if crowded_deduction_rows.filter_map { |row| row.first if row.first.is_a?(String) }.include?(run.text)
        end.min
        summary_top = stub_runs.find { |run| run.text == "SUMMARY" }.y

        expect(pay_period_top).to be < other_pay_bottom - 2.0
        expect(summary_top).to be < deduction_bottom - 2.0
      end
      expect(page.text).to include(
        "ER 401(k) Pre-Tax", "4,200.00", "Remittance ID 0000101", "19,800.00", "Pay Period", "MEMO:"
      )
    end

    it "keeps dense Other Pay YTD values clear of the summary box with a legacy offset" do
      company.update!(check_layout_config: { stub: { summary_x_offset: -18.0 } })
      allow(generator).to receive(:other_pay_rows).and_return([
        [ "Allotment - Daniel", "400.00", "8,000.00" ],
        [ "Rent Reimbursement", "150.00", "3,000.00" ],
        [ "Auto Loan Reimbursement", "100.00", "1,600.00" ],
        [ "Loan (Nora Lee)", "0.00", "350.00" ],
        [ "Loan - Daniel Carter", "0.00", "300.00" ],
        [ "ER 401(k) Pre-Tax", "200.00", "4,200.00" ]
      ])
      allow(generator).to receive(:deduction_rows).and_return([
        [ "401(k) Pre-Tax", "600.00", "12,000.00" ],
        [ "Loan", "50.00", "1,000.00" ],
        [ { content: "TOTAL", font_style: :bold }, { content: "650.00", font_style: :bold }, { content: "13,000.00", font_style: :bold } ]
      ])

      summary_boxes = []
      allow_any_instance_of(Prawn::Document).to receive(:stroke_rectangle).and_wrap_original do |method, point, width, height|
        summary_boxes << { x: point.first, y: point.last, height: height } if height == generator.send(:summary_box_height, CheckGenerator.resolved_layout_for(company)["stub"])
        method.call(point, width, height)
      end

      page = PDF::Reader.new(StringIO.new(generator.generate)).pages.first
      expect(summary_boxes.size).to eq(2)
      ytd_runs = page.runs.select { |run| run.text == "4,200.00" }
      expect(ytd_runs.size).to eq(2)
      ytd_runs.zip(summary_boxes).each do |run, box|
        expect(run.y).to be_between(box[:y] - box[:height], box[:y])
        expect(box[:x] - run.endx).to be >= 4.0
      end
    end

    it "fits a 95-to-108-point deductions table above the expanded summary" do
      rows = (1..9).map { |n| [ "Deduction #{n}", "10.00", "100.00" ] }
      rows << [ { content: "TOTAL", font_style: :bold }, "90.00", "900.00" ]
      allow(generator).to receive(:deduction_rows).and_return(rows)
      sections = []
      boxes = []
      allow(generator).to receive(:draw_section_table).and_wrap_original do |method, pdf, **args|
        height = method.call(pdf, **args)
        sections << { top: args[:y], bottom: args[:y] - height } if args[:title] == "DEDUCTIONS"
        height
      end
      allow_any_instance_of(Prawn::Document).to receive(:stroke_rectangle).and_wrap_original do |method, point, width, height|
        boxes << { top: point.last, bottom: point.last - height } if height == generator.send(:summary_box_height, CheckGenerator.resolved_layout_for(company)["stub"])
        method.call(point, width, height)
      end
      text = PDF::Reader.new(StringIO.new(generator.generate)).pages.first.text
      expect(boxes.size).to eq(2)
      sections.zip(boxes).each do |deductions, summary|
        expect(summary[:top]).to be <= deductions[:bottom] - 5
      end
      expect(sections.first[:top] - sections.first[:bottom]).to be_between(95, 108)
      expect(text.scan("Deduction 9").size).to eq(2)
      expect(text).not_to include("[SUMMARY]", "[TABLE]")
    end

    it "keeps every deduction readable in the compact fallback without inserting check-stock pages" do
      company.update!(check_layout_config: { stub: { table_padding_y: 2 } })
      payroll_item.update!(custom_deductions: (1..10).map { |n| { "label" => "Deduction #{n}", "amount" => 1 } })
      expect(generator).to receive(:draw_readable_deductions).twice.and_call_original
      reader = PDF::Reader.new(StringIO.new(generator.generate))
      expect(reader.page_count).to eq(1)
      page = reader.pages.first
      (1..10).each { |n| expect(page.text.scan(/Deduction #{n}\b/).size).to eq(2) }
      expect(page.text).not_to include("[TABLE]", "[SUMMARY]", "See attached")
      deduction_runs = page.runs.select { |run| run.text.match?(/Deduction \d+/) }
      expect(deduction_runs.size).to eq(20)
      expect(deduction_runs.map(&:font_size).min).to be >= 6.5
      expect_net_pay_inside_stubs(page)
    end

    it "refuses generation with guidance when even the readable list cannot fit" do
      payroll_item.update!(custom_deductions: (1..50).map { |n| { "label" => "Deduction #{n}", "amount" => 1 } })
      expect { generator.generate }.to raise_error(ArgumentError, /cannot fit readably.*No deductions were omitted/)
    end

    it "fits an empty deductions header in less than ten points without refusing the check" do
      company.update!(check_layout_config: { stub: { row1_y: 160.4, row2_y: 112, row3_y: 68 } })
      expect(generator.send(:deduction_rows)).to be_empty
      spaces = []
      allow(generator).to receive(:draw_section_table).and_wrap_original do |method, pdf, **args|
        spaces << args.fetch(:max_height) if args[:title] == "DEDUCTIONS"
        method.call(pdf, **args)
      end
      reader = PDF::Reader.new(StringIO.new(generator.generate))
      expect(spaces.size).to eq(2)
      expect(spaces).to all(be_between(9, 10))
      expect(reader.page_count).to eq(1)
      expect(reader.pages.first.text.scan("DEDUCTIONS").size).to eq(2)
      expect_net_pay_inside_stubs(reader.pages.first)
    end

    it "measures a wrapped summary in a narrow saved printer profile and reserves its entire height" do
      company.update!(check_layout_config: { stub: { left_ratio: 0.75, summary_padding_y: 2.5, summary_padding_x: 4 } })
      payroll_item.update!(custom_deductions: (1..5).map { |n| { "label" => "Deduction #{n}", "amount" => 1 } })
      summaries = []
      expect(generator).to receive(:draw_summary_box).twice.and_wrap_original do |method, pdf, **args|
        summaries << args
        method.call(pdf, **args)
      end
      reader = PDF::Reader.new(StringIO.new(generator.generate))
      expect(reader.page_count).to eq(1)
      expect(summaries.size).to eq(2)
      summaries.each do |summary|
        table = summary.fetch(:table)
        config = summary.fetch(:stub_cfg)
        height = generator.send(:summary_box_height, config, rendered_height: table.height)
        expect(height).to be >= table.height + 6
        expect(table.cells[2, 0].height).to be > table.cells[3, 0].height
      end
      expect(reader.pages.first.text).not_to include("[SUMMARY]", "[TABLE]")
      expect_net_pay_inside_stubs(reader.pages.first)
    end

    [ 12.0, 1_000.0 ].each do |offset|
      it "keeps the summary readable and within the right column with a #{offset} point offset" do
        company.update!(check_layout_config: { stub: { summary_x_offset: offset } })
        summary_boxes = []
        allow_any_instance_of(Prawn::Document).to receive(:stroke_rectangle).and_wrap_original do |method, point, width, height|
          summary_boxes << { x: point.first, width: width } if height == generator.send(:summary_box_height, CheckGenerator.resolved_layout_for(company)["stub"])
          method.call(point, width, height)
        end

        text = PDF::Reader.new(StringIO.new(generator.generate)).pages.first.text
        stub_layout = CheckGenerator::DEFAULT_LAYOUT.fetch(:stub)
        right_edge = CheckGenerator::PAGE_WIDTH - stub_layout.fetch(:right)
        left_edge = stub_layout.fetch(:left) +
          (right_edge - stub_layout.fetch(:left)) * stub_layout.fetch(:left_ratio)

        expect(summary_boxes.size).to eq(2)
        summary_boxes.each do |box|
          expect(box[:x]).to be >= left_edge
          expect(box[:width]).to be >= CheckGenerator::MIN_SUMMARY_BOX_WIDTH
          expect(box[:x] + box[:width]).to be_within(0.01).of(right_edge)
        end
        expect(text).to include("Total Pay", "Taxes", "Deductions")
        expect(text).not_to include("[SUMMARY]")
      end
    end

    it "prints payroll adjustment deduction YTD values on check stubs" do
      earlier_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 2, 1),
        end_date: Date.new(2026, 2, 14),
        pay_date: Date.new(2026, 2, 19))
      create(:payroll_item,
        pay_period: earlier_period,
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15.24,
        payroll_adjustments: [
          { "label" => "Uniform repayment", "amount" => 10.0, "treatment" => "post_tax_deduction", "active" => true }
        ],
        total_deductions: 10.0)
      payroll_item.update!(
        payroll_adjustments: [
          { "label" => "Uniform repayment", "amount" => 15.0, "treatment" => "post_tax_deduction", "active" => true }
        ],
        total_deductions: payroll_item.total_deductions + 15.0,
        net_pay: payroll_item.net_pay - 15.0
      )

      text = PDF::Reader.new(StringIO.new(generator.generate)).pages.map(&:text).join("\n")

      expect(text).to include("Uniform repayment")
      expect(text).to include("15.00")
      expect(text).to include("25.00")
    end

    it "prints earlier additional withholding when the current check has none" do
      earlier_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 2, 1),
        end_date: Date.new(2026, 2, 14),
        pay_date: Date.new(2026, 2, 19))
      create(:payroll_item,
        pay_period: earlier_period,
        employee: employee,
        company: company,
        additional_withholding: 15)

      expect(generator.send(:tax_rows)).to include([ "Add'l Guam income tax (4c)", "0.00", "15.00" ])
    end

    it "renders migrated deduction and employer contribution YTD balances on the check stubs" do
      apply_historical_ytd_balance(
        company: company,
        employee: employee,
        through_period_end: Date.new(2026, 2, 28),
        through_pay_date: Date.new(2026, 3, 10),
        source_breakdown: {
          "pretax_deduction_breakdown" => { "401(k) Pre-Tax" => "10000.00" },
          "after_tax_deduction_breakdown" => {
            "Health Insurance" => "2000.00",
            "Case No. 0000101" => "3000.00"
          },
          "employer_contribution_breakdown" => { "401(k) Pre-Tax" => "4000.00" }
        },
        tips_paid_out: 1_200.00
      )
      create_statement_field_entry(
        label: "Health Insurance", amount: 100, treatment: "post_tax_deduction", category: "insurance")
      create_statement_field_entry(
        label: "Remittance ID 0000101", amount: 150, treatment: "post_tax_deduction", category: "child_support")
      payroll_item.update!(retirement_payment: 500.00, employer_retirement_match: 200.00)

      deduction_rows = generator.send(:deduction_rows)
      other_pay_rows = generator.send(:other_pay_rows)
      text = PDF::Reader.new(StringIO.new(generator.generate_rehearsal_preview)).pages.map(&:text).join("\n")

      expect(deduction_rows).to include([ "401(k) Retirement", "500.00", "10,500.00" ])
      expect(deduction_rows).to include([ "Health Insurance", "100.00", "2,100.00" ])
      expect(deduction_rows).to include([ "Remittance ID 0000101", "150.00", "3,150.00" ])
      expect(deduction_rows).to include([ "Tips Paid Out", "0.00", "1,200.00" ])
      expect(other_pay_rows).to include([ "ER 401(k) Pre-Tax", "200.00", "4,200.00" ])
      expect(text).to include("401(k) Pre-Tax", "10,500.00")
      expect(text).to include("ER 401(k) Pre-Tax", "4,200.00")
      expect(text).to include("16,950.00")
    end
  end

  describe "#generate_voided" do
    subject(:pdf) { generator.generate_voided }

    it "returns a valid PDF binary" do
      expect(pdf).to start_with("%PDF")
    end

    it "produces a non-empty PDF" do
      expect(pdf.bytesize).to be > 5_000
    end
  end

  describe "#generate_rehearsal_preview" do
    it "marks the check face and both stubs only as VOID" do
      expect(generator).to receive(:draw_void_watermark).exactly(3).times.and_call_original
      void_draws = capture_void_draws

      text = PDF::Reader.new(StringIO.new(generator.generate_rehearsal_preview)).pages.map(&:text).join("\n")

      expect(void_draws).to contain_exactly(*Array.new(3, hash_including(style: :bold)))
      expect(text).not_to match(/TEST ONLY|NOT NEGOTIABLE|VOID - TEST/)
    end
  end

  describe "#alignment_test" do
    subject(:pdf) { generator.alignment_test }

    it "returns a valid PDF binary" do
      expect(pdf).to start_with("%PDF")
    end
  end

  describe "#filename" do
    it "includes the check number" do
      expect(generator.filename).to include("1042")
    end

    it "includes the employee id" do
      expect(generator.filename).to include(employee.id.to_s)
    end

    it "includes the pay date" do
      expect(generator.filename).to include("20260319")
    end
  end

  describe "year-to-date totals" do
    it "renders source-aware YTD earnings instead of repeating current amounts" do
      payroll_item.update!(gross_pay: 117.70, net_pay: 108.69, hours_worked: 10.70, pay_rate: 11)
      payroll_item.payroll_item_earnings.create!(
        category: "regular", label: "Joint", hours: 10.70, rate: 11, amount: 117.70)
      rows = [
        PayrollEarningsYtdBreakdown::Row.new(
          label: "Joint", source_label: "Joint", category: "regular",
          hours: 10.70, rate: 11.to_d, current: 117.70.to_d, ytd: 1_032.90.to_d
        )
      ]
      breakdown = instance_double(PayrollEarningsYtdBreakdown, source_items: [], pay_ytd_total: 117.70.to_d, call: rows,
        attributable_rows: rows)
      allow(PayrollEarningsYtdBreakdown).to receive(:new).with(payroll_item, sources: instance_of(PayrollStatementYtdSources)).and_return(breakdown)

      row = generator.send(:pay_rows).find { |candidate| candidate.first == "Joint" }

      expect(row).to eq([ "Joint", "10.70", "11.00", "117.70", "1,032.90" ])
      expect(PDF::Reader.new(StringIO.new(generator.generate_rehearsal_preview)).pages.map(&:text).join("\n"))
        .to include("1,032.90")
    end

    it "limits payroll field YTD totals to the current calendar year" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Rent Deduction",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent"
      )
      prior_year_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 12, 1),
        end_date: Date.new(2025, 12, 14),
        pay_date: Date.new(2025, 12, 19))
      prior_year_item = create(:payroll_item,
        pay_period: prior_year_period,
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15.24)
      prior_year_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Rent Deduction",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount: 90.0,
        source: "manual"
      )
      payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Rent Deduction",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount: 25.0,
        source: "manual"
      )

      row = generator.send(:statement_deduction_rows).find { |candidate| candidate.label == "Rent Deduction" }

      expect(row).to have_attributes(current: 25.to_d, ytd: 25.to_d)
      expect(generator.send(:ytd_visible_deds)).to eq(25.to_d)
    end

    it "prints taxable payroll field additions with year-to-date amounts in pay rows" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Certification Pay",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other"
      )
      earlier_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 2, 1),
        end_date: Date.new(2026, 2, 14),
        pay_date: Date.new(2026, 2, 19))
      earlier_item = create(:payroll_item,
        pay_period: earlier_period,
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15.24)
      earlier_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Certification Pay",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount: 10.0,
        source: "manual"
      )
      payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Certification Pay",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount: 25.0,
        source: "manual"
      )

      # Gross includes each paycheck's taxable field addition, so the rows foot
      # and the year can be attributed row by row on both statements.
      earlier_item.update_columns(gross_pay: payroll_item.gross_pay + 10)
      payroll_item.update_columns(gross_pay: payroll_item.gross_pay + 25)
      field_row = generator.send(:pay_rows).find { |row| row.first == "Certification Pay" }

      expect(field_row[3]).to eq("25.00")
      expect(field_row[4]).to eq("35.00")
      statement_row = PayStubGenerator.new(payroll_item.reload).statement.fetch(:earnings).find { |row| row[:label] == "Certification Pay" }
      expect(statement_row).to include(amount: 25.to_d, ytd: 35.to_d)
    end

    it "prints - for per-earning YTD where the earnings statement prints a dash" do
      payroll_item.update!(gross_pay: 117.70, net_pay: 108.69, hours_worked: 10.70, pay_rate: 11)
      payroll_item.payroll_item_earnings.create!(category: "regular", label: "Joint", hours: 10.70, rate: 11, amount: 117.70)
      row = PayrollEarningsYtdBreakdown::Row.new(label: "Joint", source_label: "Joint", category: "regular",
        hours: 10.70, rate: 11.to_d, current: 117.70.to_d, ytd: 1_032.90.to_d)
      breakdown = instance_double(PayrollEarningsYtdBreakdown, source_items: [], pay_ytd_total: 1_032.90.to_d, call: [ row ],
        attributable_rows: nil)
      allow(PayrollEarningsYtdBreakdown).to receive(:new).with(payroll_item, sources: instance_of(PayrollStatementYtdSources)).and_return(breakdown)

      expect(generator.send(:pay_rows).first).to eq([ "Joint", "10.70", "11.00", "117.70", "-" ])
    end

    it "exclude committed payroll from later pay dates" do
      later_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 19))

      create(:payroll_item,
        pay_period: later_period,
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15.24,
        gross_pay: 500.00,
        net_pay: 420.00,
        withholding_tax: 40.00,
        social_security_tax: 31.00,
        medicare_tax: 7.25,
        additional_withholding: 5.00,
        retirement_payment: 10.00,
        roth_retirement_payment: 6.00,
        insurance_payment: 4.00,
        loan_payment: 3.00)

      ytd = generator.send(:ytd)

      expect(ytd[:gross]).to eq(1219.20)
      expect(ytd[:fit]).to eq(120.00)
      expect(ytd[:ss]).to eq(75.59)
      expect(ytd[:med]).to eq(17.68)
      expect(ytd[:net]).to eq(1008.14)
    end
  end

  describe "with top_check stock type" do
    before { company.update!(check_stock_type: "top_check") }

    it "still generates a valid PDF" do
      expect(generator.generate).to start_with("%PDF")
    end
  end

  describe "with non-zero offsets" do
    before { company.update!(check_offset_x: 0.1, check_offset_y: -0.05) }

    it "generates without error" do
      expect { generator.generate }.not_to raise_error
    end
  end

  describe "with layout overrides" do
    before do
      company.update!(
        check_layout_config: {
          check_face: {
            date: { x: 486.0, y: 238.0 },
            payee: { x: 48.0 }
          },
          stub: {
            row1_y: 254.0,
            summary_y_offset: -4.0,
            table_padding_x: 2.0
          }
        }
      )
    end

    it "generates without error" do
      expect { generator.generate }.not_to raise_error
    end

    it "generates an alignment test without error" do
      expect { generator.alignment_test }.not_to raise_error
    end
  end

  describe "default check face layout" do
    it "uses the tuned default field coordinates" do
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:check_face, :date, :y)).to eq(216.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:check_face, :payee, :x)).to eq(64.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:check_face, :payee, :y)).to eq(168.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:check_face, :payee_address, :y)).to eq(102.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:check_face, :amount, :y)).to eq(182.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:check_face, :amount_words, :y)).to eq(136.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:check_face, :memo, :y)).to eq(64.0)
    end

    it "uses compact stub row positions that stay within each third" do
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:stub, :row1_y)).to eq(252.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:stub, :row2_y)).to eq(176.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:stub, :row3_y)).to eq(118.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:stub, :table_height)).to eq(56.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:stub, :summary_box_h)).to eq(48.0)
      expect(CheckGenerator::DEFAULT_LAYOUT.dig(:stub, :summary_x_offset)).to eq(0.0)
    end
  end

  def capture_void_draws
    void_draws = []
    allow_any_instance_of(Prawn::Document).to receive(:draw_text).and_wrap_original do |method, text, options|
      void_draws << options if text == "VOID"
      method.call(text, options)
    end
    void_draws
  end

  def expect_net_pay_inside_stubs(page)
    bottoms = CheckGenerator.page_layout_metadata(company).values_at(:stub1_section_bottom, :stub2_section_bottom)
    bottoms.each do |bottom|
      run = page.runs.find { |text| text.text == "NET PAY:" && text.y.between?(bottom, bottom + CheckGenerator::SECTION_HEIGHT) }
      expect(run).to be_present
      expect(run.y).to be >= bottom + 8
    end
  end

  def create_statement_field_entry(label:, amount:, treatment:, category:)
    definition = create(
      :payroll_field_definition,
      company: company,
      name: label,
      kind: "deduction",
      tax_treatment: treatment,
      category: category
    )
    create(
      :payroll_item_field_entry,
      payroll_item: payroll_item,
      payroll_field_definition: definition,
      label: label,
      kind: "deduction",
      tax_treatment: treatment,
      category: category,
      amount: amount
    )
  end
end
