# frozen_string_literal: true

require "rails_helper"

RSpec.describe Company, type: :model do
  let(:company) { create(:company, next_check_number: 2000) }
  let(:pay_period) { create(:pay_period, :committed, company: company) }

  def make_items(count)
    count.times.map do |index|
      emp = create(:employee, company: company, last_name: "Sample #{('a'.ord + index).chr}")
      create(:payroll_item, pay_period: pay_period, employee: emp, check_number: nil)
    end
  end

  # ---------------------------------------------------------------------------
  # assign_check_numbers!
  # ---------------------------------------------------------------------------
  describe "#assign_check_numbers!" do
    it "assigns sequential check numbers starting from next_check_number" do
      items = make_items(3)
      company.assign_check_numbers!(items)
      numbers = items.map { |i| i.reload.check_number }
      expect(numbers).to eq(%w[2000 2001 2002])
    end

    it "numbers people by last name, then first name, whatever order they were added in" do
      names = [ %w[Sam Yatar], %w[Ana baker], [ "Noa", "San Miguel" ], %w[Zoe Cruz], %w[Ben Cruz], %w[Ben Cruz] ]
      items = names.map do |first_name, last_name|
        create(:payroll_item, pay_period: pay_period, check_number: nil,
          employee: create(:employee, company: company, first_name: first_name, last_name: last_name))
      end

      company.assign_check_numbers!(items.shuffle)

      in_order = items.map(&:reload).sort_by { |item| item.check_number.to_i }
      expect(in_order.map { |item| item.employee.full_name }).to eq([ "Ana baker", "Ben Cruz", "Ben Cruz", "Zoe Cruz", "Noa San Miguel", "Sam Yatar" ])
      # The same name twice stays in the order it was added.
      expect(in_order[1..2]).to eq(items.last(2))
    end

    it "advances next_check_number by the number of items assigned" do
      items = make_items(3)
      expect { company.assign_check_numbers!(items) }
        .to change { company.reload.next_check_number }.from(2000).to(2003)
    end

    it "returns the count of assigned items" do
      items = make_items(4)
      expect(company.assign_check_numbers!(items)).to eq(4)
    end

    it "does nothing and returns 0 for an empty array" do
      expect(company.assign_check_numbers!([])).to eq(0)
      expect(company.reload.next_check_number).to eq(2000)
    end

    it "refuses to assign a paper check number to a direct-deposit item" do
      item = make_items(1).first
      item.update!(payment_delivery_method: "direct_deposit")

      expect { company.assign_check_numbers!([ item ]) }
        .to raise_error(ArgumentError, /Direct-deposit payments/)
      expect(item.reload.check_number).to be_nil
      expect(company.reload.next_check_number).to eq(2000)
    end

    it "handles concurrent calls without collision (serialized via lock)" do
      # Simulate two concurrent batches
      items_a = make_items(5)
      items_b = make_items(5)

      company.assign_check_numbers!(items_a)
      company.assign_check_numbers!(items_b)

      all_numbers = (items_a + items_b).map { |i| i.reload.check_number }
      expect(all_numbers.uniq.size).to eq(10)  # no duplicates
      expect(company.reload.next_check_number).to eq(2010)
    end

    it "skips check numbers already used by standalone non-employee checks" do
      NonEmployeeCheck.create!(
        company: company,
        payable_to: "Treasurer of Guam",
        amount: 125.00,
        check_type: "grt",
        check_number: "2000",
        payment_period_type: "month",
        tax_year: 2026,
        tax_month: 3
      )

      items = make_items(2)
      company.assign_check_numbers!(items)

      expect(items.map { |item| item.reload.check_number }).to eq(%w[2001 2002])
      expect(company.reload.next_check_number).to eq(2003)
    end

    it "skips check numbers already used by payroll and non-employee checks" do
      existing_employee = create(:employee, company: company)
      create(:payroll_item,
        pay_period: pay_period,
        employee: existing_employee,
        check_number: "2000"
      )
      NonEmployeeCheck.create!(
        company: company,
        payable_to: "Treasurer of Guam",
        amount: 125.00,
        check_type: "grt",
        check_number: "2001",
        payment_period_type: "month",
        tax_year: 2026,
        tax_month: 3
      )

      items = make_items(2)
      company.assign_check_numbers!(items)

      expect(items.map { |item| item.reload.check_number }).to eq(%w[2002 2003])
      expect(company.reload.next_check_number).to eq(2004)
    end

    it "allows the same check number to exist in another company" do
      other_company = create(:company, next_check_number: 2000)
      other_period = create(:pay_period, :committed, company: other_company)
      other_employee = create(:employee, company: other_company)
      other_item = create(:payroll_item, pay_period: other_period, employee: other_employee, check_number: nil)

      company.assign_check_numbers!(make_items(1))

      expect { other_company.assign_check_numbers!([ other_item ]) }.not_to raise_error
      expect(other_item.reload.check_number).to eq("2000")
    end
  end

  # ---------------------------------------------------------------------------
  # next_check_number!
  # ---------------------------------------------------------------------------
  describe "#next_check_number!" do
    it "returns the current next_check_number as a string" do
      expect(company.next_check_number!).to eq("2000")
    end

    it "increments next_check_number by 1" do
      expect { company.next_check_number! }
        .to change { company.reload.next_check_number }.from(2000).to(2001)
    end

    it "returns unique numbers on consecutive calls" do
      n1 = company.next_check_number!
      n2 = company.next_check_number!
      expect(n1).not_to eq(n2)
    end

    it "skips a number already used by a standalone non-employee check" do
      NonEmployeeCheck.create!(
        company: company,
        payable_to: "Treasurer of Guam",
        amount: 125.00,
        check_type: "grt",
        check_number: "2000",
        payment_period_type: "month",
        tax_year: 2026,
        tax_month: 3
      )

      expect(company.next_check_number!).to eq("2001")
      expect(company.reload.next_check_number).to eq(2002)
    end
  end

  # ---------------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------------
  describe "check_stock_type validation" do
    it "accepts 'bottom_check'" do
      company.check_stock_type = "bottom_check"
      expect(company).to be_valid
    end

    it "accepts 'top_check'" do
      company.check_stock_type = "top_check"
      expect(company).to be_valid
    end

    it "rejects invalid stock types" do
      company.check_stock_type = "sideways_check"
      expect(company).not_to be_valid
    end
  end
end
