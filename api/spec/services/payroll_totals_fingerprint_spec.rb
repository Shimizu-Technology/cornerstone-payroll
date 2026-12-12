# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollTotalsFingerprint do
  let!(:company) { create(:company) }
  let!(:employee) { create(:employee, company: company) }
  let!(:pay_period) { create(:pay_period, :committed, company: company) }
  let!(:item) { create(:payroll_item, pay_period: pay_period, employee: employee, company: company, gross_pay: 1000, net_pay: 800) }

  def digest(for_company = company)
    described_class.for_company(for_company.id)
  end

  # A request commits in its own transaction, which is what moves a row's xmin.
  # The spec's single outer transaction would leave a write made right after
  # the insert with the xmin it already had.
  def committed_separately(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  it "is stable while nothing changes" do
    expect(digest).to eq(digest)
  end

  it "covers only tables that carry the company, so a company's digest is its own" do
    described_class::TABLES.each do |table|
      expect(ActiveRecord::Base.connection.column_exists?(table, :company_id)).to be(true), table
    end
  end

  it "does not move when another company's payroll changes, and moves for nobody else's" do
    other = create(:company)
    other_period = create(:pay_period, :committed, company: other)
    other_item = create(:payroll_item, pay_period: other_period, employee: create(:employee, company: other), company: other)
    own = digest
    others = digest(other)

    committed_separately { other_item.update_columns(gross_pay: 5) }

    expect(digest).to eq(own)
    expect(digest(other)).not_to eq(others)
  end

  it "moves when a paycheck is saved, updated in place, updated in bulk, or deleted" do
    seen = [ digest ]

    committed_separately { item.update!(gross_pay: 1100) }
    seen << digest
    committed_separately { item.update_columns(gross_pay: 1200) }
    seen << digest
    committed_separately { PayrollItem.where(id: item.id).update_all(gross_pay: 1300) }
    seen << digest
    committed_separately { create(:payroll_item, pay_period: pay_period, employee: create(:employee, company: company), company: company) }
    seen << digest
    committed_separately { PayrollItem.where(id: item.id).delete_all }
    seen << digest

    expect(seen.uniq.size).to eq(seen.size)
  end

  it "moves when any row it lists changes in the same way" do
    earning = PayrollItemEarning.create!(payroll_item: item, category: "regular", label: "Regular Pay", amount: 1000, hours: 80)
    entry = create(:payroll_item_field_entry, payroll_item: item, label: "Spot bonus", amount: 25)
    deduction_type = DeductionType.create!(company: company, category: "post_tax", name: "Uniform", active: true)
    deduction = PayrollItemDeduction.create!(payroll_item: item, deduction_type: deduction_type, category: "post_tax", label: "Uniform", amount: 15)

    [ company, employee, pay_period, item, earning, entry, deduction, deduction_type, entry.payroll_field_definition ].compact.each do |record|
      before = digest
      committed_separately { record.class.where(id: record.id).update_all(updated_at: Time.current + 1.minute) }
      expect(digest).not_to eq(before), record.class.name
    end
  end

  it "moves when a liability posting or one of its entries changes" do
    posting = PayrollLiabilityPosting.create!(company: company, pay_period: pay_period, posting_type: "commit",
      liability_date: pay_period.pay_date, posted_at: Time.current, idempotency_key: "fingerprint:#{company.id}")
    entry = posting.entries.create!(company: company, payroll_item: item, category: "guam_income_tax_withheld",
      authority: PayrollLiabilityPostingService::GUAM_DRT, amount: 100, component_key: "guam_income_tax_withheld")

    [ posting, entry ].each do |record|
      before = digest
      committed_separately { record.class.where(id: record.id).update_all(updated_at: Time.current + 1.minute) }
      expect(digest).not_to eq(before), record.class.name
    end
  end

  it "moves when imported history changes" do
    batch = HistoricalImportBatch.create!(company: company, source_label: "QuickBooks", source_system: "quickbooks_online",
      bundle_digest: "fingerprint-#{company.id}", importer_version: "quickbooks-online-payroll-v5", status: "locked",
      locked_at: Time.current, locked_by: User.create!(company: company, email: "fp-#{company.id}@example.com", name: "Admin", role: "admin", active: true))
    before = digest

    committed_separately { batch.class.where(id: batch.id).update_all(source_label: "Renamed") }

    expect(digest).not_to eq(before)
  end
end
