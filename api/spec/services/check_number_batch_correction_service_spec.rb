# frozen_string_literal: true

require "rails_helper"

RSpec.describe CheckNumberBatchCorrectionService do
  before { ensure_verified_test_tax_years(2026) }

  let(:company) { create(:company, next_check_number: 4000, check_stock_type: "bottom_check") }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
  end

  it "reads everything after the lock with the query cache off, even when the request has it on" do
    check = create(:non_employee_check, :with_check_number, company: company, pay_period: pay_period, payment_method: "check")
    change = { "source_type" => "non_employee_check", "source_id" => check.id, "check_number" => "3500",
               **reviewed_worksheet_row(check).stringify_keys }
    cache_on = []
    allow(CheckReconciliationStatus).to receive(:for).and_wrap_original do |original, *args, **kwargs|
      cache_on << [ :reconciliation, ActiveRecord::Base.connection.query_cache_enabled ]
      original.call(*args, **kwargs)
    end
    allow_any_instance_of(Company).to receive(:check_number_conflicts).and_wrap_original do |original, *args, **kwargs|
      cache_on << [ :conflicts, ActiveRecord::Base.connection.query_cache_enabled ]
      original.call(*args, **kwargs)
    end

    result = TenantScope.with_company(company.id) do
      ActiveRecord::Base.cache do
        described_class.new(pay_period: pay_period, actor: actor, changes: [ change ]).call
      end
    end

    expect(result).to eq(updated_count: 1)
    expect(check.reload.check_number).to eq("3500")
    expect(cache_on.map(&:first)).to include(:reconciliation, :conflicts)
    expect(cache_on.map(&:last).uniq).to eq([ false ])
  end
end
