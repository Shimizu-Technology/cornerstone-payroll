# frozen_string_literal: true

require "rails_helper"

# The practice payroll: 400 typed into Regular hours was cut to 200 on the
# screen and nearly paid. The server refuses hours no paycheck in the period
# could hold (PayrollHoursLimit), with the words the worksheet shows, even when
# a call skips the screen, and before it asks which hours to use.
RSpec.describe "Worksheet hours limit on Recalculate", type: :request do
  let(:company) { create(:company) }
  let(:actor) { create(:user, role: "org_admin", company: company, organization: company.organization) }
  # Two weeks: Dec 14-27. The most a paycheck can hold is 14 x 24 = 336 hours.
  let(:period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27), pay_date: Date.new(2026, 12, 31)) }
  let(:employee) { create(:employee, company: company, first_name: "Theo", last_name: "Sample", pay_rate: 15) }
  let(:path) { "/api/v1/admin/pay_periods/#{period.id}/run_payroll" }
  let(:too_many) { "hours is too many for one paycheck. Check the regular, overtime and holiday hours." }

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(actor.id)
  end

  def imported_item(**attributes)
    create(:payroll_item, pay_period: period, company: company, employee: employee,
      hours_worked: 80, overtime_hours: 6, import_source: "mosa_revel", **attributes)
  end

  # recalculate(regular: 80, overtime: 6), or recalculate({ ... }, confirmed: { ... }).
  def recalculate(hours = {}, confirmed: nil, **typed)
    hours = typed if typed.any?
    post path, params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => hours },
                         **(confirmed ? { high_hours_confirmations: { employee.id.to_s => confirmed } } : {}) }, as: :json
  end

  let(:reload_words) { "Reload this page, then check the hours. Nothing was calculated for this person." }

  def refusal
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("results", "errors").sole
  end

  it "refuses 400 regular hours over imported hours, before asking which hours to use, and keeps the saved row" do
    item = imported_item
    recalculate(regular: 400, overtime: 6)

    expect(refusal).to include("employee_id" => employee.id, "name" => "Theo Sample", "error" => "406 #{too_many}")
    expect(item.reload).to have_attributes(hours_worked: 80, overtime_hours: 6, import_source: "mosa_revel")
    expect(period.reload.status).to eq("draft")
    expect(AuditLog.where(action: "payroll_hours.choose_source")).to be_empty
  end

  it "refuses regular and overtime that are each possible but add up to too many" do
    imported_item
    recalculate(regular: 200, overtime: 140)

    expect(refusal).to include("error" => "340 #{too_many}")
  end

  it "refuses too many hours typed into one job's rate bucket" do
    item = imported_item
    rate = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 15, is_primary: true)
    recalculate(regular: 400, overtime: 0, wage_rates: [
      { employee_wage_rate_id: rate.id, label: "Kitchen", rate: 15, regular_hours: 400, overtime_hours: 0,
        holiday_hours: 0, pto_hours: 0, is_primary: true, active: true }
    ])

    expect(refusal).to include("error" => "400 #{too_many}")
    expect(item.reload.wage_rate_hours).to be_blank
  end

  it "shows the proposed hours beside the saved ones when it asks which hours to use" do
    imported_item
    recalculate(regular: 81, overtime: 6)

    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body.fetch("hours_source_conflict")).to include(
      "employee_name" => "Theo Sample", "incoming_source" => "Manual entry",
      "saved_regular_hours" => "80.0", "saved_overtime_hours" => "6.0",
      "incoming_regular_hours" => "81.0", "incoming_overtime_hours" => "6.0"
    )
  end

  it "adds up a person's job hours for the proposed hours" do
    imported_item
    kitchen = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 15, is_primary: true)
    bar = create(:employee_wage_rate, employee: employee, label: "Bar", rate: 17)
    recalculate(regular: 81, overtime: 6, wage_rates: [
      { employee_wage_rate_id: kitchen.id, label: "Kitchen", rate: 15, regular_hours: 60, overtime_hours: 6, holiday_hours: 0, pto_hours: 0, is_primary: true, active: true },
      { employee_wage_rate_id: bar.id, label: "Bar", rate: 17, regular_hours: 21, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: false, active: true }
    ])

    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body.fetch("hours_source_conflict"))
      .to include("incoming_regular_hours" => "81.0", "incoming_overtime_hours" => "6.0")
  end

  it "leaves hours a paycheck already has alone, even above the limit" do
    item = imported_item(hours_worked: 400, overtime_hours: 0)
    recalculate(regular: 400, overtime: 0)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "errors").to_json).not_to include("too many for one paycheck")
    expect(item.reload.hours_worked).to eq(400)
  end

  describe "high but possible hours need the person's confirmation, which the server checks" do
    it "refuses the exact request a page opened before this change sends: 400 cut to 200, beside 6 overtime" do
      item = imported_item
      post path, params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 200, overtime: 6 } } }, as: :json

      expect(refusal).to include("employee_id" => employee.id, "name" => "Theo Sample",
        "error" => "206 hours in 14 days is more than 12 hours a day. #{reload_words}")
      expect(item.reload).to have_attributes(hours_worked: 80, overtime_hours: 6, import_source: "mosa_revel")
      expect(period.reload.status).to eq("draft")
    end

    it "says plainly when the hours are more than the dates hold" do
      period.update!(start_date: Date.new(2026, 12, 21), end_date: Date.new(2026, 12, 27))
      recalculate(regular: 200, overtime: 0)

      expect(refusal).to include("error" => "200 hours is more than the 168 hours in these 7 days. " \
        "Only continue if this pays missed hours from before. #{reload_words}")
    end

    it "covers only the hours and split that were confirmed" do
      recalculate({ regular: 199, overtime: 7 }, confirmed: { regular: 200, overtime: 6 })
      expect(refusal).to include("error" => "206 hours in 14 days is more than 12 hours a day. #{reload_words}")
    end

    it "covers only the confirmed hours of each job" do
      kitchen = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 15, is_primary: true)
      bar = create(:employee_wage_rate, employee: employee, label: "Bar", rate: 17)
      job = ->(rate, regular) { { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate, regular_hours: regular, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: rate.is_primary, active: true } }
      sent = { regular: 200, overtime: 0, wage_rates: [ job.call(kitchen, 150), job.call(bar, 50) ] }

      recalculate(sent, confirmed: sent.merge(wage_rates: [ job.call(kitchen, 50), job.call(bar, 150) ]))
      expect(refusal).to include("error" => "200 hours in 14 days is more than 12 hours a day. #{reload_words}")

      recalculate(sent, confirmed: sent)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors").to_json).not_to include("12 hours a day")
    end

    it "asks about holiday hours added with regular and overtime unchanged, and pays them once confirmed" do
      create(:tax_table, tax_year: 2026)
      item = imported_item
      recalculate(regular: 80, overtime: 6, holiday: 120)

      expect(refusal).to include("name" => "Theo Sample", "error" => "206 hours in 14 days is more than 12 hours a day. #{reload_words}")
      expect(item.reload).to have_attributes(holiday_hours: 0, hours_worked: 80, overtime_hours: 6)

      recalculate({ regular: 80, overtime: 6, holiday: 120 }, confirmed: { regular: 80, overtime: 6, holiday: 120 })
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors").to_json).not_to include("12 hours a day")
      # 80 x $15 + 6 x $22.50 + 120 holiday hours x $15
      expect(item.reload).to have_attributes(holiday_hours: 120, gross_pay: BigDecimal("3135.00"))
    end

    it "covers the saved holiday hours paid beside the typed ones, so 200 confirmed never pays 300" do
      create(:tax_table, tax_year: 2026)
      item = imported_item(import_source: nil, holiday_hours: 100)
      recalculate({ regular: 200, overtime: 0 }, confirmed: { regular: 200, overtime: 0, holiday: 0 })
      expect(refusal).to include("error" => "300 hours in 14 days is more than 12 hours a day. #{reload_words}")
      expect(item.reload.hours_worked).to eq(80)

      recalculate({ regular: 200, overtime: 0 }, confirmed: { regular: 200, overtime: 0, holiday: 100 })
      expect(response.parsed_body.dig("results", "errors")).to be_empty, response.body
      expect(item.reload).to have_attributes(hours_worked: 200, holiday_hours: 100)
    end

    it "asks about holiday hours added to one job, with its regular and overtime unchanged" do
      kitchen = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 15, is_primary: true)
      job = ->(holiday) { { employee_wage_rate_id: kitchen.id, label: "Kitchen", rate: 15, regular_hours: 80, overtime_hours: 6, holiday_hours: holiday, pto_hours: 0, is_primary: true, active: true } }
      imported_item(wage_rate_hours: [ job.call(0).stringify_keys ])
      recalculate(regular: 80, overtime: 6, wage_rates: [ job.call(120) ])

      expect(refusal).to include("error" => "206 hours in 14 days is more than 12 hours a day. #{reload_words}")
    end

    it "never asks about a correction paycheck's hours" do
      original = create(:payroll_item, employee: employee, company: company, pay_period: create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 11, 30), end_date: Date.new(2026, 12, 13), pay_date: Date.new(2026, 12, 18)))
      imported_item(correction_for_payroll_item_id: original.id)
      recalculate(regular: 80, overtime: 6, holiday: 120)

      expect(response.body).not_to include("12 hours a day")
    end

    it "does not ask about hours a paycheck already has, or about imported hours sent back unchanged" do
      imported_item(hours_worked: 200, overtime_hours: 6, holiday_hours: 8)
      recalculate(regular: 200, overtime: 6, holiday: 8)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors").to_json).not_to include("12 hours a day")
    end
  end

  describe "hours typed as text" do
    let(:words) { "\u201C400 hours\u201D isn't a number of hours. Type only the number, like 40." }

    it "refuses text in a job's hours, which the calculator would have paid as 400" do
      item = imported_item
      rate = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 15, is_primary: true)
      recalculate(regular: 0, overtime: 0, wage_rates: [
        { employee_wage_rate_id: rate.id, label: "Kitchen", rate: 15, regular_hours: "400 hours", overtime_hours: 0,
          holiday_hours: 0, pto_hours: 0, is_primary: true, active: true }
      ])

      expect(refusal).to include("name" => "Theo Sample", "error" => words)
      expect(item.reload).to have_attributes(hours_worked: 80, overtime_hours: 6, wage_rate_hours: [])
    end

    it "refuses text in regular hours" do
      recalculate(regular: "400 hours", overtime: 6)
      expect(refusal).to include("error" => words)
    end
  end

  context "with real pay calculation" do
    before { create(:tax_table, tax_year: 2026) }

    it "pays possible hours exactly as typed, to the cent" do
      recalculate(regular: 80, overtime: 6)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      item = period.payroll_items.find_by!(employee_id: employee.id)
      # 80 x $15 + 6 x $22.50
      expect(item).to have_attributes(hours_worked: 80, overtime_hours: 6, gross_pay: BigDecimal("1335.00"))
    end

    it "pays high but possible hours once they are confirmed: 200 regular and 6 overtime in two weeks" do
      recalculate({ regular: 200, overtime: 6 }, confirmed: { regular: 200, overtime: 6 })

      expect(response.parsed_body.dig("results", "errors")).to be_empty
      expect(period.payroll_items.find_by!(employee_id: employee.id))
        .to have_attributes(hours_worked: 200, overtime_hours: 6, gross_pay: BigDecimal("3135.00"))
    end
  end
end
