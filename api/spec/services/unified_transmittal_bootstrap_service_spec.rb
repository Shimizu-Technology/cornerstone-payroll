# frozen_string_literal: true

require "rails_helper"

RSpec.describe UnifiedTransmittalBootstrapService do
  let(:company) { create(:company, name: "Mosa's Hotbox") }
  let(:actor) { create(:user, company: company, name: "Dafne") }
  let(:pay_period) do
    create(:pay_period, :calculated,
      company: company,
      start_date: Date.new(2026, 6, 14),
      end_date: Date.new(2026, 6, 27),
      pay_date: Date.new(2026, 7, 3))
  end
  let(:employee) { create(:employee, company: company, first_name: "Maria", last_name: "Santos") }

  before do
    create(:payroll_item, :with_check,
      pay_period: pay_period,
      employee: employee,
      withholding_tax: 42.00,
      additional_withholding: 8.00,
      social_security_tax: 74.40,
      employer_social_security_tax: 74.40,
      medicare_tax: 26.40,
      additional_medicare_tax: 9.00,
      employer_medicare_tax: 17.40)
    create(:non_employee_check, :with_check_number,
      company: company,
      pay_period: pay_period,
      payable_to: "Treasurer of Guam",
      amount: 50.00)
  end

  subject(:service) { described_class.new(pay_period: pay_period, actor: actor) }

  it "leaves an unnumbered paper draft out until a refresh after it gets a number" do
    draft = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Draft Vendor",
      payment_method: "check", check_number: nil)

    transmittal = service.call
    expect(transmittal.items.pluck(:source_key)).not_to include("non_employee_check:#{draft.id}")

    draft.update!(check_number: "7101")
    refreshed = described_class.new(pay_period: pay_period, actor: actor).call
    expect(refreshed.items.pluck(:source_key)).to include("non_employee_check:#{draft.id}")
  end

  it "keeps a paid paper check with no number in the packet" do
    paid = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Paid Vendor",
      payment_method: "check", check_number: nil)
    # Paid before this release, when a number could still be cleared.
    paid.update_columns(printed_at: 2.days.ago, paid_at: 1.day.ago,
      paid_by_id: create(:user, company:, organization: company.organization, role: "admin").id)

    expect(service.call.items.pluck(:source_key)).to include("non_employee_check:#{paid.id}")
  end

  it "builds one editable packet from checks, reports, and calculated obligations" do
    employee.update!(name_suffix: "JR")
    transmittal = service.call

    expect(transmittal).to be_pay_period_source
    expect(transmittal.pay_period).to eq(pay_period)
    expect(transmittal.notes).to eq([])
    expect(transmittal.items.pluck(:source_key)).to include(
      a_string_starting_with("payroll_item:"),
      a_string_starting_with("non_employee_check:"),
      "report:payroll_register",
      "tax_obligation:income_tax"
    )

    employee_check = transmittal.items.where("source_key LIKE ?", "payroll_item:%").sole
    expect(employee_check).to have_attributes(payable_to: "Maria Santos Jr.", title: "Employee check — Maria Santos Jr.")

    income_tax = transmittal.items.find_by!(source_key: "tax_obligation:income_tax")
    expect(income_tax.amount).to eq(50.00)
    expect(income_tax.metadata).to include("calculated_only" => true)
    expect(income_tax.details.join(" ")).to include("Payment is not recorded")

    employee_medicare = transmittal.items.find_by!(source_key: "tax_obligation:employee_medicare")
    employer_medicare = transmittal.items.find_by!(source_key: "tax_obligation:employer_medicare")
    expect(employee_medicare.amount).to eq(26.40)
    expect(employer_medicare.amount).to eq(17.40)
  end

  it "preserves legacy notes without adding migration instructions to the printed packet" do
    saved_notes = [ "Client will confirm pickup on Friday", "EFTPS payment to be done by client" ]
    Transmittal.create!(pay_period: pay_period, company: company, notes: saved_notes)

    expect(service.call.notes).to eq(saved_notes)
  end

  it "keeps an intentionally empty legacy notes list empty" do
    Transmittal.create!(pay_period: pay_period, company: company, notes: [])

    expect(service.call.notes).to eq([])
  end

  it "is idempotent and preserves operator edits while appending new source rows" do
    first = service.call
    report = first.items.find_by!(source_key: "report:payroll_register")
    report.update!(title: "CEO payroll register", included: false)

    second = service.call

    expect(second.id).to eq(first.id)
    expect(second.items.where(source_key: "report:payroll_register").count).to eq(1)
    expect(second.items.find_by!(source_key: "report:payroll_register")).to have_attributes(
      title: "CEO payroll register",
      included: false
    )
  end
end
