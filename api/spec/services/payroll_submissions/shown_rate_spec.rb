# frozen_string_literal: true

require "rails_helper"

# The form sends the saved job's rate it showed beside an extra-hours row.
# The server refuses a row whose shown rate differs or isn't a number, and
# accepts a row without one exactly as before. Made-up people.
RSpec.describe "Extra hours: the rate the client saw" do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, first_name: "Ken", last_name: "Sample") }
  let(:normalizer) { PayrollSubmissions::ChangeRows }

  def row_for(rate, extra = {})
    { "kind" => "extra_hours", "employee_id" => employee.id, "employee_wage_rate_id" => rate.id, "regular_hours" => "4" }.merge(extra)
  end

  def refusal(row)
    normalizer.normalize!([ row ], company_id: company.id)
    nil
  rescue normalizer::Invalid => error
    error.details["changes.1"].join(" ")
  end

  it "accepts a row without a shown rate, as an old page or another caller sends it, and never stores the shown rate" do
    rate = employee.employee_wage_rates.create!(label: "Prep", rate: 18, is_primary: true)
    without = normalizer.normalize!([ row_for(rate) ], company_id: company.id).sole
    with = normalizer.normalize!([ row_for(rate, "shown_rate" => "18.00") ], company_id: company.id).sole
    expect(without).to eq(with)
    expect(without).not_to have_key("shown_rate")
    expect(without["wage_rate"]).to eq("18.0")
  end

  it "refuses a shown rate that differs or isn't a number" do
    rate = employee.employee_wage_rates.create!(label: "Prep", rate: 20, is_primary: true)
    expect(refusal(row_for(rate, "shown_rate" => "18"))).to eq("Ken Sample's Prep rate is now $20.00, not $18.00. Check it and send again.")
    expect(refusal(row_for(rate, "shown_rate" => "twenty"))).to eq("Ken Sample's Prep rate is now $20.00. Check it and send again.")
  end

  it "names a rate saved with more than two places at its real precision" do
    # New rates are kept to the cent; the column keeps six places, as older rates may have.
    rate = employee.employee_wage_rates.create!(label: "Prep", rate: 20, is_primary: true)
    EmployeeWageRateVersion.where(employee_wage_rate_id: rate.id).update_all(rate: BigDecimal("20.125"))
    rate.update_columns(rate: BigDecimal("20.125"))
    expect(refusal(row_for(rate, "shown_rate" => "20.13"))).to eq("Ken Sample's Prep rate is now $20.125, not $20.13. Check it and send again.")
    expect(refusal(row_for(rate, "shown_rate" => "20.125"))).to be_nil
  end

  it "checks the displayed regular rate and stores only the server's cents" do
    employee.update_columns(pay_rate: 20.125)
    employee.employee_compensation_changes.update_all(pay_rate: 20.125)
    row = { "kind" => "extra_hours", "employee_id" => employee.id, "rate_source" => "regular", "regular_hours" => "4" }
    expect(refusal(row)).to include("Check the regular pay rate shown")
    expect(refusal(row.merge("shown_rate" => "20.125"))).to include("$20.13")
    expect(refusal(row.merge("shown_rate" => "NaN"))).to include("$20.13")
    expect(normalizer.normalize!([ row.merge("shown_rate" => "20.13", "wage_rate" => "99") ], company_id: company.id).sole)
      .to include("rate_source" => "regular", "wage_rate" => "20.13", "wage_rate_label" => "Regular pay rate")
  end

  it "refuses regular-rate hours for salaried, flat-fee or other-company people" do
    salary = create(:employee, :salary, company: company)
    flat = create(:employee, company: company, employment_type: "contractor", contractor_pay_type: "flat_fee")
    other = create(:employee)
    row = { "kind" => "extra_hours", "rate_source" => "regular", "regular_hours" => "4", "shown_rate" => "20.13" }
    expect(refusal(row.merge("employee_id" => salary.id))).to include("paid a salary")
    expect(refusal(row.merge("employee_id" => flat.id))).to include("paid a flat fee")
    expect(refusal(row.merge("employee_id" => other.id))).to include("choose an employee from this company")
  end
end
