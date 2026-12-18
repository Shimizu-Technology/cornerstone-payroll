# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe TransmittalLogPdfGenerator do
  let(:company) { create(:company, name: "AIRE Services") }
  let(:department) { create(:department, company: company) }
  let(:employee) { create(:employee, company: company, department: department) }
  let(:pay_period) do
    create(:pay_period, :committed,
      company: company,
      start_date: Date.new(2026, 4, 1),
      end_date: Date.new(2026, 4, 14),
      pay_date: Date.new(2026, 4, 16))
  end

  before do
    create(:payroll_item, :with_check,
      company: company,
      employee: employee,
      pay_period: pay_period,
      check_number: "1007",
      gross_pay: 1200.00,
      withholding_tax: 50.52,
      social_security_tax: 74.40,
      employer_social_security_tax: 74.40,
      medicare_tax: 17.40,
      employer_medicare_tax: 17.40)

    create(:non_employee_check,
      company: company,
      pay_period: pay_period,
      payable_to: "Treasurer of Guam",
      amount: 50.52,
      check_number: "1008",
      memo: "FIT Withholding - PPE 04/14/2026 - Form 500")
  end

  it "includes additional withholding exactly once in the FIT tax obligations" do
    pay_period.payroll_items.sole.update!(additional_withholding: 66)
    pdf = described_class.new(pay_period).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join(" ").gsub(/\s+/, " ")
    expect(text).to match(/Guam income tax withheld\s+\$116\.52/)
    expect(text).to match(/Guam income tax subtotal\s+\$116\.52/)
  end

  it "uses the transmittal date for Date while preserving pay date for Pay Day" do
    pdf = described_class.new(pay_period, transmittal_date: Date.new(2026, 4, 20)).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.first.text.gsub(/\s+/, " ")

    expect(text).to include("Date: 04/20/2026")
    expect(text).to include("Pay Day: 04/16/2026")
  end

  it "leaves unnumbered paper drafts off the log but keeps electronic payments" do
    create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Draft Vendor",
      payment_method: "check", check_number: nil, amount: 12)
    create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Electronic Vendor",
      payment_method: "eftps", check_number: nil, amount: 13)

    text = PDF::Reader.new(StringIO.new(described_class.new(pay_period).generate)).pages.map(&:text).join(" ")

    expect(text).not_to include("Draft Vendor")
    expect(text).to include("Electronic Vendor")
    expect(text).to include("Check for Treasurer of Guam")
  end

  it "keeps a paid paper check with no number on the log, with a blank number and its amount" do
    paid = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Paid Vendor",
      payment_method: "check", check_number: nil, amount: 14.25, payment_date: Date.new(2026, 4, 15))
    # Paid before this release, when a number could still be cleared.
    paid.update_columns(printed_at: 2.days.ago, paid_at: 1.day.ago,
      paid_by_id: create(:user, company:, organization: company.organization, role: "admin").id)

    text = PDF::Reader.new(StringIO.new(described_class.new(pay_period).generate)).pages.map(&:text).join(" ")

    expect(text).to include("Check for Paid Vendor")
    expect(text).to match(/Check #:\s+____\s+Payable to:\s+Paid Vendor\s+Amount:\s+\$14\.25/)
  end

  it "ignores a cover number override for a paid paper check with no number, keeping it blank" do
    paid = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Paid Vendor",
      payment_method: "check", check_number: nil, amount: 14.25, payment_date: Date.new(2026, 4, 15))
    paid.update_columns(printed_at: 2.days.ago, paid_at: 1.day.ago,
      paid_by_id: create(:user, company:, organization: company.organization, role: "admin").id)

    pdf = described_class.new(pay_period, non_employee_check_numbers: { paid.id => "9999" }).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join(" ")

    expect(text).not_to include("9999")
    expect(text).to match(/Check #:\s+____\s+Payable to:\s+Paid Vendor\s+Amount:\s+\$14\.25/)
  end

  it "prints non-employee GRT check type in all caps" do
    pdf = described_class.new(pay_period).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.first.text

    expect(text).to include("Check for Treasurer of Guam (GRT)")
  end

  it "uses editable payroll check numbers when provided" do
    pdf = described_class.new(pay_period, payroll_check_numbers: %w[3001 3005 3006]).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.first.text.gsub(/\s+/, " ")

    expect(text).to include("Checks #: 3001, 3005-3006")
    expect(text).not_to include("1007")
  end

  it "honors an explicitly empty editable payroll check list" do
    pdf = described_class.new(pay_period, payroll_check_numbers: []).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.first.text.gsub(/\s+/, " ")

    expect(text).not_to include("Payroll Checks")
    expect(text).not_to include("Checks #:")
  end

  it "prints exact check ranges without implying missing check numbers were issued" do
    create(:payroll_item, :with_check,
      company: company,
      employee: create(:employee, company: company),
      pay_period: pay_period,
      check_number: "1010",
      gross_pay: 100.00)
    create(:payroll_item, :with_check,
      company: company,
      employee: create(:employee, company: company),
      pay_period: pay_period,
      check_number: "1011",
      gross_pay: 100.00)

    pdf = described_class.new(pay_period).generate
    text = PDF::Reader.new(StringIO.new(pdf)).pages.first.text

    normalized_text = text.gsub(/\s+/, " ")

    expect(normalized_text).to include("Checks #: 1007, 1010-1011")
    expect(normalized_text).not_to include("1007 through 1011")
  end

  it "keeps a normal pay-period transmittal on one page" do
    pdf = described_class.new(
      pay_period,
      preparer_name: "Cornerstone Tax Services",
      notes: [
        "FICA Obligation (Social Security & Medicare): $183.60",
        "EFTPS payment to be done by client"
      ]
    ).generate
    reader = PDF::Reader.new(StringIO.new(pdf))

    expect(reader.page_count).to eq(1)
    expect(reader.pages.first.text).to include("Documents Provided to Client")
    expect(reader.pages.first.text).to include("Employer Tax Obligations")
  end
end
