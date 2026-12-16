# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Hours source cutover", type: :request do
  let(:company) { create(:company, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:actor) { create(:user, role: "org_admin", company: company, organization: company.organization) }
  let(:period) { create(:pay_period, company: company) }
  let(:employee) { create(:employee, company: company) }

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(actor.id)
  end

  it "saves the primary for new runs while keeping the draft, committed run, hours, gross, and file rules byte-for-byte" do
    committed = create(:pay_period, :committed, company: company)
    draft_item = create(:payroll_item, pay_period: period, company: company, employee: employee, hours_worked: 18, gross_pay: 270)
    committed_item = create(:payroll_item, pay_period: committed, company: company, employee: employee, hours_worked: 16, gross_pay: 240)
    records = [ period, committed, draft_item, committed_item ]
    before = records.map(&:attributes)
    before_rules = PayrollIntake::EffectiveSettings.for(company: company, source_type: "mosa_revel", pay_period: period).to_evidence
    path = "/api/v1/admin/companies/#{company.id}/operating_profile"

    patch path, params: {
      primary_hours_source: "manual", expected_primary_hours_source: "mosa_revel", reason: "Synthetic payroll routing"
    }, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("hours_sources", "primary", "key")).to eq("manual")
    event = AuditLog.find_by!(action: "company.primary_hours_source", record_id: company.id)
    expect(event.user_id).to eq(actor.id)
    expect(event.metadata).to include("before" => "mosa_revel", "after" => "manual", "reason" => "Synthetic payroll routing")
    expect(create(:pay_period, company: company).resolved_primary_hours_source).to eq("manual")
    expect(period.reload.resolved_primary_hours_source).to eq("mosa_revel")
    expect(records.map { |record| record.reload.attributes }).to eq(before)
    expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "mosa_revel", pay_period: period).to_evidence).to eq(before_rules)
  end

  %w[manager accountant client].each do |role|
    it "refuses a primary change from a #{role}" do
      actor.update!(role: role)
      company.update_column(:primary_hours_source, nil)
      patch "/api/v1/admin/companies/#{company.id}/operating_profile", params: {
        primary_hours_source: "manual", expected_primary_hours_source: "mosa_revel", reason: "Synthetic permission test"
      }, as: :json

      expect(response).to have_http_status(:forbidden), response.body
      expect(company.reload.primary_hours_source).to be_nil
    end
  end

  it "stops a multi-employee CSV before writing either row and audits keeping the existing source" do
    item = create(:payroll_item, pay_period: period, company: company, employee: employee, hours_worked: 12, overtime_hours: 3)
    other = create(:employee, company: company)
    path = "/api/v1/admin/pay_periods/#{period.id}/apply_timecard_import"
    payload = { pay_period_id: period.id, mappings: [
      { employee_id: other.id, regular_hours: 9, overtime_hours: 0 },
      { employee_id: employee.id, regular_hours: 8, overtime_hours: 1 }
    ] }
    original = item.attributes

    post path, params: payload, as: :json
    expect(response).to have_http_status(:conflict), response.body
    conflict = response.parsed_body.fetch("hours_source_conflict")
    expect(conflict).to include("saved_source" => "Manual entry", "incoming_source" => "Timecard import")
    expect(period.payroll_items.pluck(:employee_id)).to eq([ employee.id ])
    expect(item.reload.attributes).to eq(original)

    choice = { employee.id.to_s => { token: conflict.fetch("token"), choice: "keep" } }
    post path, params: payload.merge(hours_source_choices: choice), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(item.reload.attributes).to eq(original)
    expect(period.payroll_items.find_by!(employee: other)).to have_attributes(hours_worked: 9, hours_source_key: "timecard_ocr")
    event = AuditLog.find_by!(action: "payroll_hours.choose_source", record_id: item.id)
    expect(event.user_id).to eq(actor.id)
    expect(event.metadata).to include("choice" => "keep", "saved_source" => "manual", "incoming_source" => "timecard_ocr")
  end

  it "makes AIRE and a saved file compete as separate hours sources" do
    source = create(:time_tracking_source, company: company, source_type: "aire_services")
    workweek = company.company_workweeks.create!(starts_on_weekday: 0, effective_on: period.start_date,
      starts_at_minutes: 0, source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
      notes: "Synthetic workweek")
    item = create(:payroll_item, pay_period: period, company: company, employee: employee, hours_worked: 20,
      overtime_hours: 4, import_source: "mosa_revel")
    import = create(:time_tracking_import, pay_period: period, time_tracking_source: source, processed_payload: {
      schema_version: "1.0", validation_version: "time_summary_v1",
      start_date: period.start_date.iso8601, end_date: period.end_date.iso8601, legal_workweek: {
        company_workweek_id: workweek.id, starts_on_weekday: workweek.starts_on_weekday,
        starts_at_minutes: workweek.starts_at_minutes, timezone: workweek.timezone
      },
      rows: [ { source_user_id: "source-1", source_display_name: "Synthetic Worker", employee_id: employee.id,
        regular_hours: 10, overtime_hours: 1 } ]
    })
    path = "/api/v1/admin/pay_periods/#{period.id}/apply_time_tracking_import"
    payload = { import_id: import.id, mappings: [ { source_user_id: "source-1", employee_id: employee.id, include: true } ] }

    post path, params: payload, as: :json
    expect(response).to have_http_status(:conflict), response.body
    conflict = response.parsed_body.fetch("hours_source_conflict")
    expect(conflict).to include("saved_source" => "Revel hours + change workbook", "incoming_source" => "Connected time tracking (AIRE)")
    expect(import.reload.status).to eq("previewed")
    expect(item.reload).to have_attributes(hours_worked: 20, overtime_hours: 4)
    expect(TimeTrackingEmployeeMapping.where(company: company)).to be_empty

    choices = { employee.id.to_s => { token: conflict.fetch("token"), choice: "replace" } }
    post path, params: payload.merge(hours_source_choices: choices), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(item.reload).to have_attributes(hours_worked: 10, overtime_hours: 1, hours_source_key: "time_tracking:aire_services:#{source.id}")
  end

  it "replaces instead of adding and asks again if the saved pay item changed after review" do
    item = create(:payroll_item, pay_period: period, company: company, employee: employee,
      hours_worked: 22, overtime_hours: 4, import_source: "mosa_revel")
    path = "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}"
    payload = { payroll_item: { hours_worked: 7, overtime_hours: 0 } }

    patch path, params: payload, as: :json
    expect(response).to have_http_status(:conflict), response.body
    first = response.parsed_body.dig("hours_source_conflict", "token")
    item.update!(hours_worked: 25)

    chosen = ->(token) { payload.merge(hours_source_choices: { employee.id.to_s => { token: token, choice: "replace" } }) }
    patch path, params: chosen.call(first), as: :json
    expect(response).to have_http_status(:conflict), response.body
    expect(item.reload).to have_attributes(hours_worked: 25, overtime_hours: 4)

    patch path, params: chosen.call(response.parsed_body.dig("hours_source_conflict", "token")), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(item.reload).to have_attributes(hours_worked: 7, overtime_hours: 0, hours_source_key: "manual")
    expect(response.parsed_body.dig("payroll_item", "hours_source_label")).to eq("Manual entry")
    expect(AuditLog.where(action: "payroll_hours.choose_source", record_id: item.id).sole.metadata).to include("choice" => "replace")
  end

  it "keeps omitted regular hours when staff explicitly replace only overtime" do
    item = create(:payroll_item, pay_period: period, company: company, employee: employee,
      hours_worked: 22, overtime_hours: 4, import_source: "mosa_revel")
    path = "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}"
    payload = { payroll_item: { overtime_hours: 3 } }
    patch path, params: payload, as: :json
    expect(response).to have_http_status(:conflict), response.body
    token = response.parsed_body.dig("hours_source_conflict", "token")
    patch path, params: payload.merge(hours_source_choices: { employee.id.to_s => { token: token, choice: "replace" } }), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(item.reload).to have_attributes(hours_worked: 22, overtime_hours: 3, hours_source_key: "manual")
  end

  it "requires an explanation before changing the next run's primary" do
    path = "/api/v1/admin/companies/#{company.id}/operating_profile"
    patch path, params: { primary_hours_source: "manual", expected_primary_hours_source: "mosa_revel", reason: "  " }, as: :json
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(company.reload.primary_hours_source).to eq("mosa_revel")
    expect(AuditLog.where(action: "company.primary_hours_source", record_id: company.id)).to be_empty
  end

  it "refuses resetting or adopting firm defaults in the same request as the primary hours source" do
    path = "/api/v1/admin/companies/#{company.id}/operating_profile"
    base = { primary_hours_source: "manual", expected_primary_hours_source: "mosa_revel", reason: "Synthetic payroll routing" }
    [ { reset_override_keys: %w[tips.default] }, { adopt_firm_defaults: true } ].each do |extra|
      patch path, params: base.merge(extra), as: :json
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["error"]).to include("separately")
    end
    expect(company.reload.primary_hours_source).to eq("mosa_revel")
  end

  it "sets and clears file rules independently of the saved primary and the salaried-only profile" do
    company.update!(primary_hours_source: "connected_app")
    today = PayrollBusinessClock.today
    profile = company.client_operating_profiles.create!(version: 1, effective_on: today - 1.day,
      offering: "payroll_service", hours_source: "salaried_only", reason: "Synthetic salary profile")
    path = "/api/v1/admin/companies/#{company.id}/operating_profile"
    previous = profile
    [ "mosa_revel", nil ].each_with_index do |format, index|
      date = today + (index * 14).days
      create(:pay_period, company: company, start_date: date, end_date: date + 13.days, pay_date: date + 18.days)
      patch path, params: { changes: { "intake_rules_format" => format }, effective_on: date.iso8601,
        lock_version: previous.lock_version, reason: "Synthetic file review rules" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      saved = ClientOperatingProfile.for_date(company.id, date)
      expect(saved).to have_attributes(hours_source: "salaried_only", intake_rules_format: format)
      expect(company.reload.primary_hours_source).to eq("connected_app")
      previous = saved
    end
  end

  context "with an assigned salary schedule" do
    include ActiveSupport::Testing::TimeHelpers

    let(:employee) { create(:employee, :salary, company: company, hire_date: period.start_date) }

    before do
      create(:tax_table)
      company.company_workweeks.create!(starts_on_weekday: 0, effective_on: period.start_date,
        starts_at_minutes: 0, source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor,
        confirmed_at: Time.current, notes: "Synthetic salary workweek")
      create(:employee_work_profile, employee: employee)
    end

    { "replace" => [ 30, "manual" ], "keep" => [ 20, "mosa_revel" ] }.each do |decision, (hours, source)|
      it "uses one #{decision} decision when Calculate carries a manual salary hours edit" do
        item = create(:payroll_item, :salary, pay_period: period, company: company, employee: employee,
          hours_worked: 20, import_source: "mosa_revel")
        path = "/api/v1/admin/pay_periods/#{period.id}/run_payroll"
        payload = { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 30 } } }

        post path, params: payload, as: :json
        expect(response).to have_http_status(:conflict), response.body
        conflict = response.parsed_body.fetch("hours_source_conflict")
        expect(conflict).to include("incoming_source" => "Manual entry")
        choices = { employee.id.to_s => { token: conflict.fetch("token"), choice: decision } }
        post path, params: payload.merge(hours_source_choices: choices), as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("results", "errors")).to be_empty
        expect(item.reload.hours_worked).to eq(hours)
        expect(item.custom_columns_data["kept_hours_instead_of_schedule"]).to eq(source)
        expect(AuditLog.where(action: "payroll_hours.choose_source", record_id: item.id).sole.metadata)
          .to include("incoming_source" => "manual", "choice" => decision)

        post path, params: { employee_ids: [ employee.id ] }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(item.reload.hours_worked).to eq(hours)
      end
    end

    it "accepts the schedule choice against the saved revision when a bonus PATCH recalculates" do
      item = create(:payroll_item, :salary, pay_period: period, company: company, employee: employee,
        hours_worked: 20, hours_source_key: "manual")
      before = item.attributes
      path = "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}"
      payload = { payroll_item: { bonus: 100 }, auto_calculate: true }

      patch path, params: payload, as: :json
      expect(response).to have_http_status(:conflict), response.body
      conflict = response.parsed_body.fetch("hours_source_conflict")
      expect(conflict).to include("incoming_source" => "Schedule allocation")
      expect(item.reload.attributes).to eq(before)

      travel 2.seconds do
        choices = { employee.id.to_s => { token: conflict.fetch("token"), choice: "replace" } }
        patch path, params: payload.merge(hours_source_choices: choices), as: :json
      end
      expect(response).to have_http_status(:ok), response.body
      expect(item.reload).to have_attributes(hours_worked: 80, bonus: 100, hours_source_key: "schedule_allocation")
      expect(AuditLog.where(action: "payroll_hours.choose_source", record_id: item.id).sole.metadata).to include("choice" => "replace")
    end
  end

  it "requires a new source choice if query parameters change the hours on retry" do
    item = create(:payroll_item, pay_period: period, company: company, employee: employee,
      hours_worked: 22, overtime_hours: 4, import_source: "mosa_revel")
    path = "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}"
    url = ->(overtime) { "#{path}?#{ { payroll_item: { overtime_hours: overtime } }.to_query }" }

    patch url.call(3), params: {}, as: :json
    expect(response).to have_http_status(:conflict), response.body
    token = response.parsed_body.dig("hours_source_conflict", "token")
    choices = { employee.id.to_s => { token: token, choice: "replace" } }

    patch url.call(9), params: { hours_source_choices: choices }, as: :json
    expect(response).to have_http_status(:conflict), response.body
    expect(item.reload.overtime_hours).to eq(4)
    expect(AuditLog.where(action: "payroll_hours.choose_source", record_id: item.id)).to be_empty

    patch url.call(3), params: { hours_source_choices: choices }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(item.reload).to have_attributes(hours_worked: 22, overtime_hours: 3)
  end
end
