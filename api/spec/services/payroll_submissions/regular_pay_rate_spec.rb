# frozen_string_literal: true

require "rails_helper"

# Extra hours for an hourly person with no saved job (made-up people only).
RSpec.describe PayrollSubmissions::RegularPayRate do
  let(:company) { create(:company) }
  let(:period_end) { Date.new(2026, 12, 26) }
  let(:no_job) { create(:employee, company: company, first_name: "Ken", last_name: "Sample", pay_rate: 18.00) }
  let(:normalizer) { PayrollSubmissions::ChangeRows }

  def regular_row(employee, **extra)
    { "kind" => "extra_hours", "employee_id" => employee.id, "rate_source" => "regular", "regular_hours" => "4", "overtime_hours" => "0" }.merge(extra.stringify_keys)
  end

  def normalize(*rows)
    normalizer.normalize!(with_shown_rates(rows, end_date: period_end), company_id: company.id, rates_on: period_end, extra_hours_config: { mode: "split", workweeks: [] })
  end

  it "resolves the person's own hourly rate on the period end date, never one the browser sent" do
    row = normalize(regular_row(no_job, wage_rate: "99.00", employee_wage_rate_id: "")).sole
    expect(row).to eq(
      "kind" => "extra_hours", "employee_id" => no_job.id, "rate_source" => "regular",
      "wage_rate_label" => "Regular pay rate", "wage_rate" => "18.0",
      "hours" => "4", "regular_hours" => "4", "overtime_hours" => "0", "hours_mode" => "split"
    )
  end

  it "keeps a saved job's row exactly as before (same keys, same order)" do
    job = create(:employee_wage_rate, employee: no_job, label: "Kitchen", rate: 19.50, is_primary: true)
    row = normalize(regular_row(no_job, rate_source: nil, employee_wage_rate_id: job.id)).sole
    expect(row.keys).to eq(%w[kind employee_id employee_wage_rate_id wage_rate_label wage_rate hours regular_hours overtime_hours hours_mode])
    expect(row).to include("employee_wage_rate_id" => job.id, "wage_rate" => "19.5")
    expect(row).not_to have_key("rate_source")
  end

  it "never stores the rate the form showed: a match gives the same row, keys in the same order" do
    job = create(:employee_wage_rate, employee: no_job, label: "Kitchen", rate: 19.50, is_primary: true)
    saved = regular_row(no_job, rate_source: nil, employee_wage_rate_id: job.id)
    expect(normalize(saved.merge("shown_rate" => "19.50")).sole.to_a).to eq(normalize(saved).sole.to_a)
    other = create(:employee, company: company, first_name: "Ann", last_name: "Sample", pay_rate: 15.00)
    expect(normalize(regular_row(other, shown_rate: "15")).sole.to_a).to eq(normalize(regular_row(other)).sole.to_a)
    expect { normalize(regular_row(other, shown_rate: "not a rate")) }.to raise_error(normalizer::Invalid) { |error|
      expect(error.details["changes.1"]).to eq([ "Ann Sample's regular pay rate is now $15.00. Check it and send again." ])
    }
  end

  it "refuses the regular pay rate, in plain words, for anyone it doesn't fit" do
    salaried = create(:employee, :salary, company: company, first_name: "Sal", last_name: "Aried")
    flat_fee = create(:employee, :contractor, company: company, first_name: "Flat", last_name: "Fee", contractor_pay_type: "flat_fee")
    no_rate = create(:employee, company: company, first_name: "No", last_name: "Rate", pay_rate: 0)
    with_job = create(:employee, company: company, first_name: "Has", last_name: "Job", pay_rate: 18.00)
    create(:employee_wage_rate, employee: with_job, label: "Bar", rate: 18.00, is_primary: true)
    other_company = create(:employee, first_name: "Other", last_name: "Company", pay_rate: 18.00)

    messages = {
      salaried => /paid a salary, not by the hour. Write what to pay in the notes/,
      flat_fee => /paid a flat fee, not by the hour/,
      no_rate => /no hourly rate on file for this payday/,
      with_job => /has a saved job. Choose the job/,
      other_company => /choose an employee from this company/
    }
    messages.each do |employee, message|
      expect { normalize(regular_row(employee)) }.to raise_error(normalizer::Invalid) { |error|
        expect(error.details["changes.1"].join(" ")).to match(message)
      }
    end
  end

  it "takes an hourly contractor's hours as straight time at their own rate" do
    contractor = create(:employee, :contractor, company: company, first_name: "Hour", last_name: "Contractor", contractor_pay_type: "hourly", pay_rate: 30.00)
    row = normalize({ "kind" => "extra_hours", "employee_id" => contractor.id, "rate_source" => "regular", "hours" => "3" }).sole
    expect(row).to include("rate_source" => "regular", "wage_rate" => "30.0", "hours" => "3", "hours_mode" => "straight_time")
  end

  it "uses the rate in force on the period end date: a raise inside the period, not one after it" do
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 10))
    staff = create(:user, company: company, organization: company.organization, role: "admin")
    EmployeeCompensationChangeService.new(employee: no_job, actor: staff, source: "spec", effective_on: Date.new(2026, 12, 20), pay_rate: 20.00).call!
    EmployeeCompensationChangeService.new(employee: no_job, actor: staff, source: "spec", effective_on: Date.new(2027, 1, 3), pay_rate: 22.00).call!
    expect(normalize(regular_row(no_job.reload)).sole["wage_rate"]).to eq("20.0")
    expect(normalizer.normalize!(with_shown_rates([ regular_row(no_job) ], end_date: Date.new(2026, 12, 12)), company_id: company.id, rates_on: Date.new(2026, 12, 12),
      extra_hours_config: { mode: "split", workweeks: [] }).sole["wage_rate"]).to eq("18.0")
  end

  it "refuses two regular-rate rows for the same person and workweek" do
    expect { normalize(regular_row(no_job), regular_row(no_job)) }.to raise_error(normalizer::Invalid, /one extra-hours row per employee, job, and workweek/)
  end

  describe "every-period defaults" do
    # A default with no job is one whose job was deleted (the link is nulled),
    # so it never turns into the regular pay rate.
    it "still need a saved job, for someone without one too" do
      default = PayrollStandingChange.new(company: company, employee: no_job, kind: "extra_hours", required: true)
      expect(default.valid?).to be(false)
      expect(default.errors.full_messages.join).to include("Saved job and rate are missing")
    end

    it "ignore a regular pay rate sent on a default's row" do
      job = create(:employee_wage_rate, employee: no_job, label: "Kitchen", rate: 18.00, is_primary: true)
      default = PayrollStandingChange.create!(company: company, employee: no_job.reload, employee_wage_rate: job, kind: "extra_hours", required: true)
      row = normalize({ "kind" => "extra_hours", "standing_change_id" => default.id, "employee_id" => no_job.id, "employee_wage_rate_id" => job.id,
        "rate_source" => "regular", "regular_hours" => "2", "overtime_hours" => "0" }).sole
      expect(row).to include("employee_wage_rate_id" => job.id, "wage_rate_label" => "Kitchen")
      expect(row).not_to have_key("rate_source")
    end
  end
end
