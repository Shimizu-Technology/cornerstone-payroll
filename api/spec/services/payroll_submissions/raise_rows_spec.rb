# frozen_string_literal: true

require "rails_helper"

# The client's raises list, checked as it is sent. Every refusal sits on its
# own row ("changes.2"), so the form shows it beside that person.
RSpec.describe "Raises on the payroll files page" do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:client) { create(:user, company: company, organization: company.organization, role: "client", name: "Morgan Manager") }
  let(:start) { Date.new(2026, 12, 14) }
  let(:avery) { worker("Avery", 15) }
  let(:blake) { worker("Blake", 16) }

  before { travel_to Time.zone.parse("2026-12-28 02:00:00 UTC") }
  after { travel_back }

  def worker(name, pay, **attrs)
    create(:employee, company: company, first_name: name, last_name: "Sample", pay_rate: pay, hire_date: Date.new(2026, 1, 5), **attrs)
  end

  def raise_row(employee, pay, **attrs)
    { "kind" => "wage_change", "employee_id" => employee.id, "new_wage" => pay, "wage_unit" => "hourly" }.merge(attrs.stringify_keys)
  end

  def normalize(*rows, **options)
    PayrollSubmissions::ChangeRows.normalize!(rows, company_id: company.id, actor: client, period_start: start, rates_on: start + 13, **options)
  end

  def refusals(*rows, **options)
    normalize(*rows, **options)
    {}
  rescue PayrollSubmissions::ChangeRows::Invalid => error
    error.details
  end

  it "keeps each person as one wage_change row, as sent before" do
    expect(normalize(raise_row(avery, "17.5", effective_date: "2026-12-14"), raise_row(blake, "18"))).to eq([
      { "kind" => "wage_change", "employee_id" => avery.id, "new_wage" => "17.50", "wage_unit" => "hourly", "effective_date" => "2026-12-14" },
      { "kind" => "wage_change", "employee_id" => blake.id, "new_wage" => "18.00", "wage_unit" => "hourly" }
    ])
  end

  it "refuses the same person twice, no amount and the same pay, each on its own row" do
    casey = worker("Casey", 14)
    details = refusals(raise_row(avery, "15"), raise_row(blake, ""), raise_row(casey, "16"), raise_row(casey, "17"))
    expect(details.keys).to eq(%w[changes.2 changes.1 changes.4])
    expect(details["changes.1"]).to eq([ "That's what Avery is paid now." ])
    expect(details["changes.2"]).to eq([ "Raise: enter the new pay as a number, like 16.50" ])
    expect(details["changes.4"]).to eq([ "Casey Sample is already on the raises list. Keep one row for each person." ])
  end

  it "refuses what staff could never approve: their own record, pay set each payday, a date before they started" do
    own = create(:employee, company: company, first_name: "Morgan", last_name: "Manager", pay_rate: 20, hire_date: Date.new(2026, 1, 5))
    owner = create(:employee, :salary, company: company, salary_type: "variable")
    new_here = worker("Drew", 15)
    new_here.update_columns(hire_date: Date.new(2026, 12, 20))
    details = refusals(raise_row(own, "25"), raise_row(owner, "900", wage_unit: "salary"), raise_row(new_here, "17"))
    expect(details["changes.1"].sole).to include("your own record")
    expect(details["changes.2"].sole).to include("pay is set each payday")
    expect(details["changes.3"].sole).to include("on or after Drew's start date")
  end

  it "refuses a change from hourly to a salary, which isn't a raise" do
    expect(refusals(raise_row(avery, "40000", wage_unit: "salary"))["changes.1"].sole)
      .to eq("Avery Sample is paid by the hour. To change how someone is paid, write it in the notes instead.")
  end

  it "accepts a raise sent before, once it is what the person is paid, and checks it again when it changes" do
    before = [ raise_row(avery, "15.00") ]
    expect(refusals(raise_row(avery, "15", effective_date: "2026-12-14"), previous_rows: before)).to eq({})
    expect(refusals(raise_row(avery, "15", effective_date: "2026-12-15"), previous_rows: before)).to have_key("changes.1")
  end

  it "says what each person is paid now, and nothing for pay set each payday" do
    expect(PayrollSubmissions::RaisePay.now(avery)).to eq({ amount: "15.00", unit: "hourly", per: "hour" })
    salaried = create(:employee, :salary, company: company, pay_rate: 52_000, salary_type: "annual")
    expect(PayrollSubmissions::RaisePay.now(salaried)).to include(unit: "salary", per: "year")
    expect(PayrollSubmissions::RaisePay.now(create(:employee, :salary, company: company, salary_type: "variable"))).to be_nil
    expect(PayrollSubmissions::RaisePay.words("52000", "year")).to eq("$52,000.00 a year")
  end
end
