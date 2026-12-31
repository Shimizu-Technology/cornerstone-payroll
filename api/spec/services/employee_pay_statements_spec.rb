# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeePayStatements do
  subject(:statements) { described_class.new(company: company, employee: employee) }

  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }

  def paycheck(pay_date, worker: employee, status: "committed", **attributes)
    period = create(:pay_period, company: worker.company, status: status, pay_date: pay_date,
      start_date: pay_date - 14, end_date: pay_date - 4, committed_at: (Time.current if status == "committed"))
    create(:payroll_item, employee: worker, company: worker.company, pay_period: period, **attributes)
  end

  it "filters to the pay year and pages eligible statements in the same newest-first order as the full list" do
    prior_year = paycheck(Date.new(2025, 12, 31), gross_pay: 100)
    original = paycheck(Date.new(2026, 1, 1), gross_pay: 100, payment_delivery_method: "direct_deposit")
    original.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: create(:user, company: company).id,
      payroll_reversal_reason: "Replaced by a corrected check")
    replacement = paycheck(Date.new(2026, 1, 15), gross_pay: 100, check_number: "1235",
      correction_for_payroll_item: original)
    row_only = paycheck(Date.new(2026, 1, 15))
    row_only.payroll_item_earnings.create!(category: "regular", label: "Offset earnings", amount: 10)
    paycheck(Date.new(2026, 1, 29), check_number: " \u00A0\u2007")
    later_year = paycheck(Date.new(2027, 1, 1), gross_pay: 100)
    # A legacy cross-year check date (PayrollItem now rejects one) still files under its pay date's year.
    later_year.update_columns(check_date: Date.new(2026, 12, 31))

    expect(statements.list).to eq([ later_year, row_only, replacement, original, prior_year ])
    expect(statements.list(year: 2026, page_size: 2)).to eq([ row_only, replacement ])
    expect(statements.list(year: 2026, page: 2, page_size: 2)).to eq([ original ])
    expect(statements.list(year: 2026, page: 3, page_size: 2)).to be_empty
    expect(statements.find(original.id)).to eq(original)
  end

  # The paged path restates EarningsStatementEligibility in SQL. Keep the two in step.
  it "pages exactly the statements the Ruby eligibility rule lists, across mixed rows" do
    random = Random.new(553)
    other_fields = EarningsStatementEligibility::FINANCIAL_FIELDS - %i[gross_pay net_pay]
    reviewer = create(:user, company: company)

    40.times do |index|
      item = paycheck(Date.new(2026, 1, 1) + (index / 3) * 7,
        gross_pay: [ 0, 0, 125 ].sample(random: random),
        net_pay: [ 0, 0, 98.5 ].sample(random: random),
        # Check numbers are unique per company, so each blank variant differs by length.
        check_number: [ nil, " " * (index + 1), "\u00A0#{" " * index}", "10#{index}" ].sample(random: random))
      item.update_columns(other_fields.sample(random: random) => 12.34) if random.rand < 0.3
      item.payroll_item_earnings.create!(category: "regular", label: "Row #{index}", amount: [ 0, 10 ].sample(random: random)) if random.rand < 0.4
      item.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: reviewer.id, payroll_reversal_reason: "Probe") if random.rand < 0.2
      item.pay_period.update_columns(correction_status: "voided") if random.rand < 0.15
    end

    expected = statements.list.map(&:id)
    paged = (1..).lazy.map { |page| statements.list(page: page, page_size: 7).map(&:id) }.take_while(&:any?).to_a.flatten

    # The mix must exercise both sides of the rule.
    expect(expected.size).to be_between(1, 39)
    expect(paged).to eq(expected)
  end

  it "refuses page sizes above the maximum" do
    expect { statements.list(page_size: described_class::MAX_PAGE_SIZE + 1) }.to raise_error(ArgumentError)
    expect(statements.list(page_size: described_class::MAX_PAGE_SIZE)).to eq([])
  end

  it "scopes pages and detail to the supplied company, employee and committed payroll" do
    date = Date.new(2026, 1, 1)
    own = paycheck(date, gross_pay: 100)
    draft = paycheck(date + 14, status: "draft", gross_pay: 100)
    colleague = paycheck(date, worker: create(:employee, company: company), gross_pay: 100)
    outsider = paycheck(date, worker: create(:employee), gross_pay: 100)
    mismatched = described_class.new(company: outsider.company, employee: employee)

    RlsSpecContext.strict do
      TenantScope.with_company(company.id) do
        expect(statements.list(year: 2026, page_size: 10)).to eq([ own ])
        expect(statements.find(own.id)).to eq(own)
        [ draft, colleague, outsider ].each { |item| expect(statements.find(item.id)).to be_nil }
        expect(mismatched.list(page_size: 10)).to be_empty
        expect(mismatched.find(own.id)).to be_nil
      end
    end
  end

  it "adds the year-to-date tax total for the employee app only, so AIRE's response stays as it is" do
    item = paycheck(Date.new(2026, 1, 15), gross_pay: 100, withholding_tax: 5, social_security_tax: 6.2, medicare_tax: 1.45)
    presenter = described_class::Presenter.new(item)

    expect(presenter.detail.fetch(:ytd).keys).to eq(%i[gross net])
    expect(presenter.detail(employee_app: true).dig(:ytd, :taxes)).to eq("12.65")
  end

  it "gives a contractor, who has no tax lines, no tax total" do
    contractor = create(:employee, :contractor, company: company)
    item = paycheck(Date.new(2026, 1, 15), worker: contractor, employment_type: "contractor", gross_pay: 100)
    detail = described_class::Presenter.new(item).detail(employee_app: true)

    expect(detail).to include(taxes: [])
    expect(detail.dig(:ytd, :taxes)).to be_nil
  end
end
