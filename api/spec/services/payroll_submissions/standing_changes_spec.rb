# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollSubmissions::StandingChanges do
  let(:company) { create(:company) }
  let(:owner) { create(:employee, :salary, company: company, salary_type: "variable", pay_rate: 0) }
  let!(:default) { PayrollStandingChange.create!(company: company, employee: owner, kind: "owner_pay", required: true) }

  it "shows only previous locked payroll as a hint and never an amount field" do
    previous = create(:pay_period, :committed, company: company, pay_date: "2026-10-22")
    create(:payroll_item, company: company, employee: owner, pay_period: previous, salary_override: 4500.00)
    newer = create(:pay_period, company: company, pay_date: "2026-11-02")
    create(:payroll_item, company: company, employee: owner, pay_period: newer, salary_override: 9999)
    row = described_class.new(company: company, before_pay_date: Date.new(2026, 11, 5)).rows.sole
    expect(row).to include(last_period_amount: "4500.00", standing_change_id: default.id, employee_id: owner.id)
    expect(row).not_to have_key(:amount)
    expect(described_class.new(company: company, before_pay_date: Date.new(2026, 10, 1)).rows.sole).not_to have_key(:last_period_amount)
  end

  it "validates every default is answered, stores skips, and rejects foreign references" do
    normalizer = PayrollSubmissions::ChangeRows
    expect { normalizer.normalize!([], company_id: company.id) }.to raise_error(normalizer::Invalid, /Every period defaults changed/)
    row = { kind: "owner_pay", standing_change_id: default.id, employee_id: owner.id, skipped: true }
    expect(normalizer.normalize!([ row ], company_id: company.id).sole).to eq("kind" => "owner_pay", "standing_change_id" => default.id, "employee_id" => row[:employee_id], "label" => default.display_label, "skipped" => true)
    # The browser can't say an entry was unavailable; only the server's own check does.
    expect(normalizer.normalize!([ row.merge(skipped_unavailable: true) ], company_id: company.id).sole).not_to have_key("skipped_unavailable")
    expect { normalizer.normalize!([ row.merge(employee_id: create(:employee).id) ], company_id: company.id) }.to raise_error(normalizer::Invalid)
    expect { normalizer.normalize!([ row.merge(skipped: false, amount: "4500.001") ], company_id: company.id) }.to raise_error(normalizer::Invalid)
  end

  it "requires a per-person owner and one row per person, with exact decimal amounts" do
    row = { kind: "owner_pay", standing_change_id: default.id, employee_id: owner.id, amount: "4500.00" }
    expect(PayrollSubmissions::ChangeRows.normalize!([ row ], company_id: company.id).sole).to include("amount" => "4500.00")
    expect { PayrollSubmissions::ChangeRows.normalize!([ row, row ], company_id: company.id) }.to raise_error(PayrollSubmissions::ChangeRows::Invalid, /one owner-pay/)
    expect { PayrollSubmissions::ChangeRows.normalize!([ { kind: "owner_pay", amount: "100", basis: "each" } ], company_id: company.id) }.to raise_error(PayrollSubmissions::ChangeRows::Invalid)
  end

  it "rejects a value for an inactive default, and always takes None this period for one" do
    # Even where None this period is off: nobody could fill the entry in, and the client must be able to send.
    default.update!(allow_none: false)
    owner.update!(status: "inactive")
    row = { kind: "owner_pay", standing_change_id: default.id, employee_id: owner.id, amount: "1" }
    expect(described_class.new(company: company, before_pay_date: Date.current).rows.sole[:availability_error]).to include("inactive")
    expect { PayrollSubmissions::ChangeRows.normalize!([ row ], company_id: company.id) }.to raise_error(PayrollSubmissions::ChangeRows::Invalid)
    skip = row.merge(skipped: true)
    stored = PayrollSubmissions::ChangeRows.normalize!([ skip ], company_id: company.id).sole
    expect(stored).to include("skipped" => true, "skipped_unavailable" => true, "standing_change_id" => default.id)
    expect(stored).not_to have_key("amount")
    expect(default.reload).to be_active
  end

  it "takes None this period, never hours, for an every-period entry whose saved job is gone" do
    worker = create(:employee, company: company)
    rate = create(:employee_wage_rate, employee: worker)
    hours = PayrollStandingChange.create!(company: company, employee: worker, kind: "extra_hours", employee_wage_rate: rate, required: true, allow_none: false)
    default.update!(active: false)
    row = { kind: "extra_hours", standing_change_id: hours.id, employee_id: worker.id, employee_wage_rate_id: rate.id }
    expect { PayrollSubmissions::ChangeRows.normalize!([ row.merge(skipped: true) ], company_id: company.id) }.to raise_error(PayrollSubmissions::ChangeRows::Invalid, /not allowed/)
    change_wage_rate!(rate, active: false)
    expect { PayrollSubmissions::ChangeRows.normalize!([ row.merge(regular_hours: "4") ], company_id: company.id) }.to raise_error(PayrollSubmissions::ChangeRows::Invalid, /missing or inactive/)
    stored = PayrollSubmissions::ChangeRows.normalize!([ row.merge(skipped: true, hours: "4") ], company_id: company.id).sole
    expect(stored).to include("skipped" => true, "skipped_unavailable" => true)
    expect(stored.keys).not_to include("hours", "wage_rate")
  end
end

RSpec.describe 'Configured portal entry answers' do
  let(:company) { create(:company) }
  let(:owner) { create(:employee, :salary, company: company, salary_type: 'variable', pay_rate: 0) }
  let!(:field) { PayrollStandingChange.create!(company: company, employee: owner, kind: 'owner_pay', label: 'Period pay', required: true, allow_none: false) }
  let(:row) { { kind: 'owner_pay', employee_id: owner.id, standing_change_id: field.id } }

  it 'requires values, rejects prohibited none, and snapshots the configured label' do
    expect { PayrollSubmissions::ChangeRows.normalize!([], company_id: company.id) }.to raise_error(PayrollSubmissions::ChangeRows::Invalid)
    expect { PayrollSubmissions::ChangeRows.normalize!([ row.merge(skipped: true) ], company_id: company.id) }.to raise_error(PayrollSubmissions::ChangeRows::Invalid, /not allowed/)
    expect(PayrollSubmissions::ChangeRows.normalize!([ row.merge(amount: '1200') ], company_id: company.id).sole).to include('label' => 'Period pay', 'amount' => '1200.00')
  end

  it 'does not block sending when a required mapped employee is unavailable' do
    owner.update!(status: 'inactive')
    expect(PayrollSubmissions::ChangeRows.normalize!([], company_id: company.id)).to eq([])
  end
end
