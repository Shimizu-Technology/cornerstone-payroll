# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "payroll:repair_paycheck_label", :check_write_guard do
  let(:task) { Rake::Task["payroll:repair_paycheck_label"] }
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:actor) { create(:user, company: company) }
  let(:period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 2), end_date: Date.new(2026, 3, 15), pay_date: Date.new(2026, 3, 20))
  end
  let(:item) do
    create(:payroll_item, company: company, employee: employee, pay_period: period, employment_type: "contractor",
      gross_pay: 1000, withholding_tax: 40, social_security_tax: 62, employer_social_security_tax: 62,
      medicare_tax: 14.50, employer_medicare_tax: 14.50, total_deductions: 116.50, net_pay: 883.50)
  end
  let(:expected_keys) { PaycheckLabelRepair::EXPECTED_FIELDS.to_h { |field| [ "EXPECTED_#{field.upcase}", field ] } }

  around do |example|
    keys = %w[COMPANY_ID PAYROLL_ITEM_ID EMPLOYEE_ID ACTOR_ID REASON REPAIR APPLY LINE_LABEL LINE_AMOUNT FILED_QUARTER_ACK] + expected_keys.keys
    original = keys.index_with { |key| ENV.delete(key) }
    example.run
  ensure
    ENV.update(original)
  end

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("payroll:repair_paycheck_label")
    task.reenable
    create(:information_return_threshold, tax_year: 2026, threshold_amount: 2_000)
    create(:filing_status_config, annual_tax_config: create(:annual_tax_config, tax_year: 2026, ss_wage_base: 184_500))
    item.payroll_item_earnings.create!(category: "regular", label: "Regular", amount: item.gross_pay)
    ENV.update("COMPANY_ID" => company.id.to_s, "PAYROLL_ITEM_ID" => item.id.to_s, "EMPLOYEE_ID" => employee.id.to_s,
      "ACTOR_ID" => actor.id.to_s, "REASON" => "Synthetic label repair", "REPAIR" => "employee_wages")
    ENV.update(expected_keys.transform_values { |field| item[field].to_d.to_s("F") })
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 5, 12))
  end

  it "defaults to a dry run and prints the late-quarter warning, figures and open payrolls" do
    open_period = create(:pay_period, company: company, pay_date: period.pay_date + 2.weeks)
    create(:payroll_item, company: company, employee: employee, pay_period: open_period)
    expect { task.invoke }.to output(a_string_including(
      "Dry run. No changes saved.", "2026 Q1 is past its 941 due date", "may already have been filed outside the app",
      "Recalculate these before finishing them: #{open_period.pay_date}",
      "Figure\tBefore\tAfter", "941 Q1 / Line 5a Social Security wages\t0.00\t1000.00", "941 Q1 / Line 5a Social Security tax\t0.00\t124.00",
      "941 Q1 / Line 5c Medicare wages\t0.00\t1000.00", "941 Q1 / Line 5c Medicare tax\t0.00\t29.00",
      "SWICA Q1 / Total wages\t0.00\t1000.00", "SWICA Q1 / Total tax withheld\t0.00\t40.00",
      "Form 500 Q1 / Withholding\t0.00\t40.00", "W-1 Q1 / Withholding\t0.00\t40.00", "SWICA Q1 / Employee count\t0\t1\n"
    )).to_stdout
    expect(item.reload.employment_type).to eq("contractor")
    expect(AuditLog.where(action: PaycheckLabelRepair::ACTION, record_id: item.id)).to be_empty
  end

  it "applies only on the exact value 1 and prints the late-quarter warning" do
    ENV["APPLY"] = "1"
    expect { task.invoke }.to output(a_string_including("Repair saved.", "may already have been filed outside the app")).to_stdout
    expect(item.reload.employment_type).to eq("hourly")
  end

  it "accepts an explicit preview flag" do
    ENV["APPLY"] = "0"
    expect { task.invoke }.to output(a_string_including("Dry run. No changes saved.")).to_stdout
    expect(item.reload.employment_type).to eq("contractor")
  end

  { "APPLY" => [ "true", /APPLY must be 0 or 1/ ],
    "EMPLOYEE_ID" => [ nil, /Employee ID must be a positive whole number/ ],
    "PAYROLL_ITEM_ID" => [ "3.5", /Paycheck ID must be a positive whole number/ ],
    "EXPECTED_GROSS_PAY" => [ "1000.005", /Gross pay must be given in dollars and cents/ ],
    "EXPECTED_NET_PAY" => [ nil, /Net pay must be given in dollars and cents/ ] }.each do |key, (value, message)|
    it "refuses #{value.nil? ? 'missing' : 'malformed'} #{key}" do
      ENV[key] = value
      expect { task.invoke }.to raise_error(SystemExit).and output(message).to_stderr
      expect(item.reload.employment_type).to eq("contractor")
    end
  end

  it "passes the exact quarterly acknowledgement to the repair and prints it" do
    PayrollFilingRecord.create!(company: company, filing_type: "federal_941", quarter: 1, tax_year: 2026,
      status: "submitted", submitted_at: Time.current, confirmation_number: "SYNTHETIC", source_fingerprint: "a" * 64)
    ENV["APPLY"] = "1"
    expect { task.invoke }.to raise_error(SystemExit).and output(/FILED_QUARTER_ACK='941 2026 Q1'/).to_stderr
    task.reenable
    ENV["FILED_QUARTER_ACK"] = "941 2026 Q1"
    expect { task.invoke }.to output(a_string_including("Acknowledged recorded quarterly filings: 941 2026 Q1.", "Repair saved.")).to_stdout
    expect(AuditLog.find_by!(action: PaycheckLabelRepair::ACTION, record_id: item.id).metadata).to include("filed_quarter_ack" => "941 2026 Q1")
  end

  context "with contractor inputs" do
    let(:employee) { create(:employee, :contractor, company: company, contractor_pay_type: "hourly") }
    let(:item) do
      create(:payroll_item, company: company, employee: employee, pay_period: period, employment_type: "contractor",
        gross_pay: 1000, net_pay: 1075, non_taxable_pay: 75)
    end

    it "passes the contractor line label and amount and prints both earnings amounts in cents" do
      ENV.update("REPAIR" => "contractor_pay", "APPLY" => "1", "LINE_LABEL" => "Non-Taxable Pay", "LINE_AMOUNT" => "75.00")
      expect { task.invoke }.to output(a_string_including("Repair saved.", "1099 / Total compensation\t1000.00\t1075.00",
        '["regular","Regular","1000.00"]', '["other","Pay for earlier work — Non-Taxable Pay","75.00"]')).to_stdout
      expect(item.reload).to have_attributes(gross_pay: 1075, net_pay: 1075, non_taxable_pay: 0)
      expect(item.payroll_item_earnings.find_by!(category: "other").amount).to eq(75)
    end
  end
end
