# frozen_string_literal: true

require "rails_helper"

# A new hire the firm hasn't approved yet: the client sends their hours on the
# New hire row; nothing is created and nothing reaches payroll. Made-up people.
RSpec.describe "New hire row hours" do
  let(:company) { create(:company) }
  let(:normalizer) { PayrollSubmissions::ChangeRows }
  let(:row) { { "kind" => "new_hire", "name" => "Paul Sample", "starting_wage" => "15", "wage_unit" => "hourly", "start_date" => "2026-12-21" } }

  it "keeps the hours worked this payday with the new hire, and a row without them as before" do
    expect(normalizer.normalize!([ row.merge("hours" => "14") ], company_id: company.id).sole).to eq(
      "kind" => "new_hire", "name" => "Paul Sample", "starting_wage" => "15.00", "wage_unit" => "hourly", "start_date" => "2026-12-21", "hours" => "14"
    )
    expect(normalizer.normalize!([ row ], company_id: company.id).sole.keys).to eq(%w[kind name starting_wage wage_unit start_date])
  end

  it "refuses hours that aren't a number above zero" do
    %w[0 -2 abc 1001].each do |hours|
      expect { normalizer.normalize!([ row.merge("hours" => hours) ], company_id: company.id) }
        .to raise_error(normalizer::Invalid) { |error| expect(error.details["changes.1"].join).to include("New hire: enter hours greater than zero") }
    end
  end

  it "never creates an employee or puts the hours on a payroll" do
    period = create(:pay_period, company: company)
    source = PayrollSubmissionPeriod.create!(company: company, pay_period: period, source: "pay_period", start_date: period.start_date, end_date: period.end_date)
    rows = normalizer.normalize!([ row.merge("hours" => "14") ], company_id: company.id)
    submission = source.submissions.create!(company: company, revision: 1, submitted_at: Time.current,
      content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32), change_rows: rows)
    service = PayrollSubmissions::ImportChanges.new(submission: submission, pay_period: period)
    expect { expect(service.proposals).to eq([]) }.not_to change(Employee, :count)
    expect(service.apply_to([], reviewed: [], confirmed: false)).to eq([])
    expect(period.payroll_items).to be_empty
  end
end
