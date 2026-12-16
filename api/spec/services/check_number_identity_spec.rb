# frozen_string_literal: true

require "rails_helper"

RSpec.describe CheckNumberIdentity do
  describe ".normalize" do
    it "reads an all-digit number without leading zeros, and anything else trimmed as written" do
      expect(described_class.normalize("03000")).to eq("3000")
      expect(described_class.normalize(" 03000 ")).to eq("3000")
      expect(described_class.normalize("0")).to eq("0")
      expect(described_class.normalize("000")).to eq("0")
      expect(described_class.normalize(" VOID-03000 ")).to eq("VOID-03000")
      expect(described_class.normalize("  ")).to be_nil
      expect(described_class.same?("03127", "3127")).to be(true)
      expect(described_class.same?("", nil)).to be(false)
    end
  end

  describe "in SQL" do
    let(:company) { create(:company) }
    let(:pay_period) { create(:pay_period, :committed, company: company) }

    # The identity PostgreSQL computes for a stored check number.
    def sql_identity(value)
      item = create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company))
      item.update_columns(check_number: value)
      scope = PayrollItem.where(id: item.id)
      scope.pick(described_class.expression(scope, :check_number))
    end

    it "matches .normalize, whitespace and zeros included" do
      [ "03000", " 03000 ", "\t0450\n", "0", "000", "VOID-03000", " A12 " ].each do |value|
        expect(sql_identity(value)).to eq(described_class.normalize(value)), value.inspect
      end
    end

    it "finds a stored number by any padding of it" do
      item = create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company))
      item.update_columns(check_number: " 03000 ")

      expect(described_class.matching(PayrollItem.where(company_id: company.id), :check_number, [ "3000" ])).to contain_exactly(item)
      expect(described_class.identities(PayrollItem.where(company_id: company.id), :check_number, [ "003000" ])).to eq(Set["3000"])
      expect(described_class.matching(PayrollItem.all, :check_number, [ " ", nil ])).to be_empty
    end

    it "finds the highest all-digit number as a number of any size, padded or not, ignoring anything else" do
      scope = PayrollItem.where(company_id: company.id)
      expect(described_class.maximum_numeric(scope, :check_number)).to be_nil

      [ " 03000 ", "999", "VOID-99999", "A12" ].each do |value|
        create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company)).update_columns(check_number: value)
      end
      expect(described_class.maximum_numeric(scope, :check_number)).to eq(3000)

      # Above 2^63 - 1: PostgreSQL compares it as numeric, so nothing overflows.
      create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company))
        .update_columns(check_number: "099999999999999999999")
      expect(described_class.maximum_numeric(scope, :check_number)).to eq(99_999_999_999_999_999_999)
    end

    it "takes the identity of check-number columns only" do
      expect { described_class.matching(PayrollItem.all, :employee_id, [ "1" ]) }
        .to raise_error(ArgumentError, "Not a check-number column: :employee_id")
      expect { described_class.matching(PayrollItem.all, Arel.sql("1"), [ "1" ]) }.to raise_error(ArgumentError)
      expect { described_class.matching(PayrollItem.all, "check_number", [ "1" ]) }.to raise_error(ArgumentError)
    end
  end
end
