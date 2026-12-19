# frozen_string_literal: true

require "rails_helper"

RSpec.describe CheckPayee do
  let(:company) { create(:company) }

  it "normalizes whitespace and keeps one payee per name per company, ignoring case" do
    payee = described_class.create!(company: company, name: "  Treasurer   of Guam ")
    expect(payee.name).to eq("Treasurer of Guam")

    duplicate = described_class.new(company: company, name: "TREASURER OF  GUAM")
    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:name].join).to include("already a saved payee")
    expect(described_class.new(company: create(:company), name: "Treasurer of Guam")).to be_valid

    payee.update!(active: false, deactivated_at: Time.current)
    expect(duplicate.tap(&:valid?).errors[:name].join).to include("reactivate it instead")
  end

  it "accepts only payment types as the default type" do
    expect(described_class.new(company: company, name: "Treasurer of Guam", default_check_type: "grt")).to be_valid
    expect(described_class.new(company: company, name: "Treasurer of Guam", default_check_type: "")).to be_valid
    expect(described_class.new(company: company, name: "Treasurer of Guam", default_check_type: "paycheck")).not_to be_valid
  end

  it "never changes a past payment's payable_to when renamed" do
    payee = described_class.create!(company: company, name: "Treasurer of Guam")
    check = create(:non_employee_check, company: company, payable_to: payee.name)
    payee.update!(name: "Guam Department of Revenue and Taxation")
    expect(check.reload.payable_to).to eq("Treasurer of Guam")
  end

  it "uses optimistic locking so a stale instance raises StaleObjectError" do
    payee = described_class.create!(company: company, name: "Treasurer of Guam")
    first = described_class.find(payee.id)
    second = described_class.find(payee.id)

    first.update!(name: "Treasurer of Guam (DRT)")
    expect(first.lock_version).to eq(1)
    expect { second.update!(name: "Conflicting Name") }.to raise_error(ActiveRecord::StaleObjectError)
  end
end
