# frozen_string_literal: true

require "rails_helper"

RSpec.describe "B-06 pay run worksheet drafts", type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:anchor_date) { Date.new(2026, 6, 15) }
  let!(:organization) { create(:organization, name: "Worksheet Draft Firm") }
  let!(:company) { Company.create!(name: "Worksheet Draft Co", organization: organization) }
  let!(:department) { Department.create!(name: "Kitchen", company: company) }
  let!(:admin_user) do
    User.create!(company: company, organization: organization, email: "worksheet-admin-#{company.id}@example.com",
      name: "Worksheet Admin", role: "admin", active: true)
  end
  let!(:other_user) do
    User.create!(company: company, organization: organization, email: "worksheet-other-#{company.id}@example.com",
      name: "Second Operator", role: "admin", active: true)
  end
  let!(:employee) { hourly_employee("Ana", "Sample", "900-70-0101") }
  let!(:second) { hourly_employee("Ben", "Example", "900-70-0102") }
  let!(:third) { hourly_employee("Cora", "Fixture", "900-70-0103") }
  let!(:pay_period) do
    PayPeriod.create!(company: company, start_date: anchor_date - 14.days, end_date: anchor_date,
      pay_date: anchor_date + 3.days, status: "draft")
  end
  let(:acting_user) { admin_user }

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(ApplicationController).to receive(:current_user) { User.find(acting_user.id) }
    allow_any_instance_of(ApplicationController).to receive(:current_user_id) { acting_user.id }
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:require_recent_verification!)
    allow(MfaPolicy).to receive(:recently_step_up_verified?).and_return(true)
  end

  def hourly_employee(first_name, last_name, ssn)
    Employee.create!(company: company, department: department, first_name: first_name, last_name: last_name,
      email: "#{first_name.downcase}-#{company.id}@example.com", employment_type: "hourly", ssn_encrypted: ssn,
      pay_rate: 15.00, pay_frequency: "biweekly", filing_status: "single", allowances: 1,
      address_line1: "123 Payroll Way", city: "Hagatna", state: "GU", zip: "96910", status: "active",
      hire_date: anchor_date - 1.year)
  end

  def turn_on_firm_ops!
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
  end

  def path(period = pay_period, suffix = nil)
    [ "/api/v1/admin/pay_periods/#{period.id}", suffix ].compact.join("/")
  end

  def save_draft(payload, lock:, revision:, period: pay_period)
    patch path(period, "worksheet_draft"), params: { payload: payload, expected_lock_version: lock, expected_worksheet_revision: revision }, as: :json
  end

  def discard_draft(lock:, revision:, period: pay_period)
    delete path(period, "worksheet_draft"), params: { expected_lock_version: lock, expected_worksheet_revision: revision }, as: :json
  end

  def employees_payload(entries)
    { employees: entries.transform_keys(&:to_s), additional_employee_ids: [] }
  end

  # A draft left behind by a race or an earlier switch state, written directly.
  def leftover_draft!(period = pay_period, entries = { employee.id.to_s => { "bonus" => 25 } })
    PayPeriodWorksheetDraft.create!(pay_period: period, company: company, lock_version: 3, updated_by: other_user,
      payload: { "employees" => entries, "additional_employee_ids" => [] })
  end

  def calculate!(period = pay_period, extra = {})
    post path(period, "run_payroll"), params: { hours: { employee.id.to_s => { regular: 80, overtime: 0 } } }.merge(extra), as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  def approve!(period = pay_period)
    post path(period, "approve"), as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  def draft_for(period = pay_period)
    PayPeriodWorksheetDraft.find_by(pay_period_id: period.id)
  end

  def body = response.parsed_body

  context "when payroll.firm_ops is on" do
    before { turn_on_firm_ops! }

    it "autosaves a draft that survives reload and shows who saved it" do
      save_draft(employees_payload(employee.id => { hours: { regular: 32, overtime: 1 } }), lock: nil, revision: 0)
      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("worksheet_revision" => 0, "worksheet_draft_enabled" => true)
      expect(body.dig("worksheet_draft", "lock_version")).to eq(1)

      save_draft(employees_payload(employee.id => { hours: { regular: 30 } }, second.id => { bonus: "40.50" }), lock: 1, revision: 0)
      expect(response).to have_http_status(:ok), response.body

      get path
      detail = body.fetch("pay_period")
      expect(detail).to include("worksheet_revision" => 0, "worksheet_draft_enabled" => true)
      expect(detail.fetch("worksheet_draft")).to include("lock_version" => 2, "pending" => true, "updated_by_name" => "Worksheet Admin")
      expect(detail.dig("worksheet_draft", "payload", "employees")).to eq(
        employee.id.to_s => { "hours" => { "regular" => 30 } }, second.id.to_s => { "bonus" => "40.50" }
      )
      expect(detail.dig("worksheet_draft", "base_calculation_fingerprint")).to be_present
    end

    it "refuses a stale lock version with the other operator's saved values instead of overwriting them" do
      save_draft(employees_payload(employee.id => { hours: { regular: 10 } }), lock: nil, revision: 0)
      allow_any_instance_of(ApplicationController).to receive(:current_user) { User.find(other_user.id) }
      save_draft(employees_payload(employee.id => { hours: { regular: 12 } }), lock: 1, revision: 0)
      expect(response).to have_http_status(:ok)

      allow_any_instance_of(ApplicationController).to receive(:current_user) { User.find(admin_user.id) }
      save_draft(employees_payload(employee.id => { hours: { regular: 99 } }), lock: 1, revision: 0)
      expect(response).to have_http_status(:conflict)
      expect(body).to include("code" => "worksheet_draft_conflict", "current_lock_version" => 2,
        "current_worksheet_revision" => 0, "updated_by_name" => "Second Operator")
      expect(body.dig("server_payload", "employees", employee.id.to_s, "hours", "regular")).to eq(12)
      expect(body["updated_at"]).to be_present

      # Expecting no draft when one exists conflicts too.
      save_draft(employees_payload(employee.id => { hours: { regular: 99 } }), lock: nil, revision: 0)
      expect(response).to have_http_status(:conflict)
      expect(draft_for.payload.dig("employees", employee.id.to_s, "hours", "regular")).to eq(12)
    end

    it "never recreates a discarded or calculated draft from a late autosave" do
      save_draft(employees_payload(employee.id => { hours: { regular: 80 } }), lock: nil, revision: 0)
      discard_draft(lock: 1, revision: 0)
      expect(response).to have_http_status(:ok), response.body
      expect(body).to include("worksheet_revision" => 1, "worksheet_draft" => nil)

      save_draft(employees_payload(employee.id => { hours: { regular: 81 } }), lock: 1, revision: 0)
      expect(response).to have_http_status(:conflict)
      save_draft(employees_payload(employee.id => { hours: { regular: 81 } }), lock: nil, revision: 0)
      expect(response).to have_http_status(:conflict)
      expect(body).to include("current_lock_version" => nil, "current_worksheet_revision" => 1)
      expect(draft_for).to be_nil

      save_draft(employees_payload(employee.id => { hours: { regular: 80 } }), lock: nil, revision: 1)
      calculate!(pay_period, expected_draft_lock_version: 1, expected_worksheet_revision: 1)
      expect(pay_period.reload.worksheet_revision).to eq(2)
      expect(draft_for).to be_nil
      save_draft(employees_payload(employee.id => { hours: { regular: 70 } }), lock: 1, revision: 1)
      expect(response).to have_http_status(:conflict)
      expect(draft_for).to be_nil
    end

    it "refuses Discard when another operator saved newer edits" do
      save_draft(employees_payload(employee.id => { bonus: 10 }), lock: nil, revision: 0)
      save_draft(employees_payload(employee.id => { bonus: 20 }), lock: 1, revision: 0)

      discard_draft(lock: 1, revision: 0)
      expect(response).to have_http_status(:conflict)
      expect(body).to include("code" => "worksheet_draft_conflict", "current_lock_version" => 2)
      discard_draft(lock: 2, revision: 7)
      expect(response).to have_http_status(:conflict)
      expect(draft_for.lock_version).to eq(2)
      expect(pay_period.reload.worksheet_revision).to eq(0)
    end

    it "answers non-editable runs with a conflict and rejects malformed drafts" do
      committed = create(:pay_period, :committed, company: company)
      save_draft(employees_payload(employee.id => { bonus: 10 }), lock: nil, revision: 0, period: committed)
      expect(response).to have_http_status(:conflict)
      expect(body).to include("code" => "worksheet_draft_conflict", "reason" => "not_editable")
      discard_draft(lock: nil, revision: 0, period: committed)
      expect(response).to have_http_status(:conflict)

      outsider = create(:employee, company: create(:company))
      [
        employees_payload(employee.id => { gross_pay: 10 }),
        employees_payload(outsider.id => { bonus: 10 }),
        employees_payload(employee.id => { hours: 8 }),
        { employees: {}, notes: "x" }
      ].each do |payload|
        save_draft(payload, lock: nil, revision: 0)
        expect(response).to have_http_status(:unprocessable_entity), payload.inspect
        expect(body["code"]).to eq("invalid_worksheet_draft")
      end
      patch path(pay_period, "worksheet_draft"), params: { payload: employees_payload(employee.id => { bonus: 1 }), expected_lock_version: nil }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(draft_for).to be_nil
    end

    describe "payload limits" do
      it "keeps per-job hours but drops read-only source lines" do
        rate = { employee_wage_rate_id: 4, label: "Kitchen", rate: 15, regular_hours: 6, overtime_hours: 0,
          source_lines: [ { line_key: "a", regular_hours: 6 } ] }
        save_draft(employees_payload(employee.id => { hours: { regular: 6, overtime: 0, wage_rates: [ rate ] } }), lock: nil, revision: 0)
        expect(response).to have_http_status(:ok), response.body
        saved = draft_for.payload.dig("employees", employee.id.to_s, "hours", "wage_rates")
        expect(saved).to eq([ rate.except(:source_lines).deep_stringify_keys ])
      end

      it "rejects nesting deeper than six levels, malformed numbers, too many added employees and oversized drafts" do
        nested = { "a" => { "b" => { "c" => { "d" => { "e" => { "f" => { "g" => 1 } } } } } } }
        cases = [
          employees_payload(employee.id => { hours: nested }),
          *[ "", "-", ".", "-.", "1.2.3", "12abc" ].map { |value| employees_payload(employee.id => { bonus: value }) },
          { employees: {}, additional_employee_ids: Array.new(PayPeriodWorksheetDrafts::MAX_EMPLOYEES + 1) { |index| index + 1 } },
          employees_payload([ employee, second, third ].to_h do |worker|
            [ worker.id, { hours: { regular: 1, wage_rates: Array.new(200) { { label: "x" * 490, regular_hours: 1 } } } } ]
          end)
        ]
        cases.each do |payload|
          save_draft(payload, lock: nil, revision: 0)
          expect(response).to have_http_status(:unprocessable_entity), payload.to_json[0, 120]
          expect(body["code"]).to eq("invalid_worksheet_draft")
        end
        expect(draft_for).to be_nil

        [ "-12.5", ".75", "40" ].each_with_index do |value, index|
          save_draft(employees_payload(employee.id => { bonus: value }), lock: index.zero? ? nil : index, revision: 0)
          expect(response).to have_http_status(:ok), value
        end
      end
    end

    describe "Calculate" do
      it "refuses stale tabs and callers that cannot see pending draft edits" do
        post path(pay_period, "run_payroll"), params: { hours: { employee.id.to_s => { regular: 80 } },
          expected_draft_lock_version: nil, expected_worksheet_revision: 4 }, as: :json
        expect(response).to have_http_status(:conflict)
        expect(body).to include("code" => "worksheet_draft_conflict", "current_worksheet_revision" => 0)
        expect(pay_period.reload).to have_attributes(status: "draft", worksheet_revision: 0)
        expect(pay_period.payroll_items).to be_empty

        save_draft(employees_payload(employee.id => { hours: { regular: 80 } }), lock: nil, revision: 0)
        post path(pay_period, "run_payroll"), params: { hours: { employee.id.to_s => { regular: 80 } } }, as: :json
        expect(response).to have_http_status(:conflict)
        expect(body).to include("code" => "worksheet_draft_pending", "current_lock_version" => 1)
        post path(pay_period, "run_payroll"), params: { hours: { employee.id.to_s => { regular: 80 } },
          expected_draft_lock_version: 0, expected_worksheet_revision: 0 }, as: :json
        expect(response).to have_http_status(:conflict)
        expect(pay_period.payroll_items).to be_empty
      end

      it "calculates autosaved manual hours through the hours source writer and clears the draft" do
        save_draft(employees_payload(employee.id => { hours: { regular: 72, overtime: 2 } }), lock: nil, revision: 0)
        expect(HoursSources::Write).to receive(:manual_change?).and_call_original.at_least(:once)
        calculate!(pay_period, hours: { employee.id.to_s => { regular: 72, overtime: 2 } },
          expected_draft_lock_version: 1, expected_worksheet_revision: 0)

        expect(pay_period.reload).to have_attributes(status: "calculated", worksheet_revision: 1)
        expect(pay_period.payroll_items.sole).to have_attributes(hours_worked: 72, overtime_hours: 2)
        expect(draft_for).to be_nil
        expect(body.dig("pay_period", "worksheet_draft")).to be_nil
      end

      it "keeps only failed rows' draft edits after a partial calculation failure" do
        variable = Employee.create!(company: company, department: department, first_name: "Dee", last_name: "Variable",
          email: "dee-#{company.id}@example.com", employment_type: "salary", salary_type: "variable", ssn_encrypted: "900-70-0104",
          pay_rate: 0, pay_frequency: "biweekly", filing_status: "single", allowances: 1, address_line1: "123 Payroll Way",
          city: "Hagatna", state: "GU", zip: "96910", status: "active", hire_date: anchor_date - 1.year)
        save_draft(employees_payload(employee.id => { hours: { regular: 80 } }, variable.id => { bonus: 15 }), lock: nil, revision: 0)
        draft_for.update_columns(payload: draft_for.payload.merge("additional_employee_ids" => [ variable.id ]))

        post path(pay_period, "run_payroll"), params: { hours: { employee.id.to_s => { regular: 80 } },
          employee_ids: [ employee.id, variable.id ], expected_draft_lock_version: 1, expected_worksheet_revision: 0 }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(body.dig("results", "errors").map { |error| error["employee_id"] }).to eq([ variable.id ])
        expect(body.dig("results", "success").map { |row| row["employee_id"] }).to eq([ employee.id ])

        draft = draft_for
        expect(draft.payload).to eq("employees" => { variable.id.to_s => { "bonus" => 15 } }, "additional_employee_ids" => [ variable.id ])
        expect(draft.lock_version).to eq(2)
        expect(pay_period.reload.worksheet_revision).to eq(1)
      end

      it "keeps the hours typed for an employee refused for impossible hours, and saves the other employee" do
        save_draft(employees_payload(employee.id => { hours: { regular: 9080 } }, second.id => { hours: { regular: 38 } }),
          lock: nil, revision: 0)
        expect(response).to have_http_status(:ok), response.body

        post path(pay_period, "run_payroll"), params: { employee_ids: [ employee.id, second.id ],
          hours: { employee.id.to_s => { regular: 9080 }, second.id.to_s => { regular: 38 } },
          expected_draft_lock_version: 1, expected_worksheet_revision: 0 }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(body.dig("results", "errors").sole).to include("employee_id" => employee.id,
          "error" => "9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours.")
        expect(body.dig("results", "success").map { |row| row["employee_id"] }).to eq([ second.id ])

        expect(pay_period.payroll_items.sole).to have_attributes(employee_id: second.id, hours_worked: 38)
        expect(draft_for.payload["employees"]).to eq(employee.id.to_s => { "hours" => { "regular" => 9080 } })
      end
    end

    describe "pending-draft guards" do
      it "blocks refresh setup and approval until the draft is calculated or discarded" do
        calculate!
        save_draft(employees_payload(second.id => { tips: { amount: 30, pool: "" } }), lock: nil, revision: 1)

        post path(pay_period, "refresh_setup"), as: :json
        expect(response).to have_http_status(:conflict)
        expect(body).to include("code" => "worksheet_draft_pending", "current_lock_version" => 1)
        post path(pay_period, "approve"), as: :json
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("worksheet_draft_pending")
        expect(pay_period.reload).to have_attributes(status: "calculated", worksheet_revision: 1)
        expect(draft_for.lock_version).to eq(1)

        discard_draft(lock: 1, revision: 1)
        approve!
        expect(pay_period.reload).to have_attributes(status: "approved", worksheet_revision: 3)
      end

      it "blocks commit while a draft is pending" do
        calculate!
        approve!
        leftover_draft!

        post path(pay_period, "commit"), as: :json
        expect(response).to have_http_status(:conflict)
        expect(body).to include("code" => "worksheet_draft_pending", "current_lock_version" => 3, "updated_by_name" => "Second Operator")
        expect(pay_period.reload.status).to eq("approved")
      end

      it "blocks deleting a regular run unless the operator confirms the current draft version" do
        save_draft(employees_payload(employee.id => { hours: { regular: 5 } }), lock: nil, revision: 0)

        delete path, as: :json
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("worksheet_draft_pending")
        delete path, params: { expected_lock_version: 0, expected_worksheet_revision: 0 }, as: :json
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("worksheet_draft_conflict")
        expect(PayPeriod.exists?(pay_period.id)).to be(true)

        delete path, params: { expected_lock_version: 1, expected_worksheet_revision: 0 }, as: :json
        expect(response).to have_http_status(:no_content), response.body
        expect(PayPeriod.exists?(pay_period.id)).to be(false)
        expect(PayPeriodWorksheetDraft.where(pay_period_id: pay_period.id)).to be_empty
      end

      it "blocks deleting a draft correction run the same way" do
        source = create(:pay_period, :voided, company: company, start_date: anchor_date - 42.days,
          end_date: anchor_date - 29.days, pay_date: anchor_date - 26.days)
        correction = PayPeriod.create!(company: company, start_date: source.start_date, end_date: source.end_date,
          pay_date: source.pay_date, status: "draft", correction_status: "correction", source_pay_period: source)
        source.update_columns(superseded_by_id: correction.id)
        leftover_draft!(correction)

        delete path(correction), params: { reason: "Started over" }, as: :json
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("worksheet_draft_pending")
        delete path(correction), params: { reason: "Started over", expected_lock_version: 3, expected_worksheet_revision: 0 }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(PayPeriod.exists?(correction.id)).to be(false)
        expect(PayPeriodWorksheetDraft.count).to eq(0)
      end
    end

    describe "imports, single-item edits and unapprove" do
      def apply_timecards(mappings, extra = {})
        post path(pay_period, "apply_timecard_import"), params: { pay_period_id: pay_period.id, mappings: mappings }.merge(extra), as: :json
      end

      it "keeps unrelated draft edits through an hours import and prompts before clearing overlapping ones" do
        save_draft(employees_payload(employee.id => { hours: { regular: 50 }, bonus: 5 }, second.id => { bonus: 40 }), lock: nil, revision: 0)

        apply_timecards([ { employee_id: third.id, regular_hours: 20, overtime_hours: 0 } ])
        expect(response).to have_http_status(:ok), response.body
        expect(draft_for.lock_version).to eq(1)
        expect(pay_period.reload.worksheet_revision).to eq(1)

        mapping = [ { employee_id: employee.id, regular_hours: 64, overtime_hours: 0 } ]
        apply_timecards(mapping)
        expect(response).to have_http_status(:conflict)
        expect(body).to include("code" => "worksheet_draft_overlap", "current_lock_version" => 1, "current_worksheet_revision" => 1)
        expect(body["overlapping"]).to eq([ { "employee_id" => employee.id, "fields" => [ "hours" ], "employee_name" => employee.full_name } ])
        expect(pay_period.payroll_items.find_by(employee_id: employee.id)).to be_nil

        apply_timecards(mapping, confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 0, expected_worksheet_revision: 1)
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("worksheet_draft_conflict")

        apply_timecards(mapping, confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 1, expected_worksheet_revision: 1)
        expect(response).to have_http_status(:ok), response.body
        expect(pay_period.payroll_items.find_by(employee_id: employee.id).hours_worked).to eq(64)
        expect(draft_for.payload["employees"]).to eq(employee.id.to_s => { "bonus" => 5 }, second.id.to_s => { "bonus" => 40 })
        expect(draft_for.lock_version).to eq(2)
        expect(pay_period.reload.worksheet_revision).to eq(2)
      end

      it "never names an employee the import skips in its overlap prompt" do
        PayPeriodExcludedEmployee.create!(pay_period: pay_period, employee: second, excluded_by: admin_user, reason: "Removed from pay period")
        save_draft(employees_payload(second.id => { hours: { regular: 12 } }), lock: nil, revision: 0)

        apply_timecards([ { employee_id: second.id, regular_hours: 30, overtime_hours: 0 }, { employee_id: third.id, regular_hours: 20, overtime_hours: 0 } ])
        expect(response).to have_http_status(:ok), response.body
        expect(body["skipped"].map { |row| row["employee_id"] }).to eq([ second.id ])
        expect(draft_for.payload["employees"]).to eq(second.id.to_s => { "hours" => { "regular" => 12 } })
      end

      it "still applies hours source ownership checks to imports" do
        create(:payroll_item, pay_period: pay_period, company: company, employee: employee, hours_worked: 12, overtime_hours: 0)
        save_draft(employees_payload(second.id => { bonus: 40 }), lock: nil, revision: 0)

        apply_timecards([ { employee_id: employee.id, regular_hours: 8, overtime_hours: 0 } ])
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("hours_source_conflict")
        expect(pay_period.payroll_items.find_by(employee_id: employee.id).hours_worked).to eq(12)
        expect(pay_period.reload.worksheet_revision).to eq(0)
        expect(draft_for.lock_version).to eq(1)
      end

      it "keeps unrelated draft edits through single-item edits and prompts on overlap" do
        item = create(:payroll_item, pay_period: pay_period, company: company, employee: employee, hours_worked: 10)
        save_draft(employees_payload(employee.id => { hours: { regular: 40 } }, second.id => { tips: { amount: 9, pool: "" } }), lock: nil, revision: 0)

        patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}", params: { payroll_item: { bonus: 50 } }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(item.reload.bonus).to eq(50)
        expect(draft_for.lock_version).to eq(1)
        expect(pay_period.reload.worksheet_revision).to eq(1)

        patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}", params: { payroll_item: { hours_worked: 30 } }, as: :json
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("worksheet_draft_overlap")
        expect(item.reload.hours_worked).to eq(10)

        patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}", params: { payroll_item: { hours_worked: 30 },
          confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 1, expected_worksheet_revision: 1 }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(item.reload.hours_worked).to eq(30)
        expect(draft_for.payload["employees"]).to eq(second.id.to_s => { "tips" => { "amount" => 9, "pool" => "" } })
        expect(pay_period.reload.worksheet_revision).to eq(2)
      end

      it "treats an added employee as overlapping when their row is removed, and drops them on confirmation" do
        item = create(:payroll_item, pay_period: pay_period, company: company, employee: employee, hours_worked: 10)
        save_draft({ employees: { second.id.to_s => { bonus: 4 } }, additional_employee_ids: [ employee.id ] }, lock: nil, revision: 0)

        delete "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}", as: :json
        expect(response).to have_http_status(:conflict)
        expect(body["overlapping"]).to eq([ { "employee_id" => employee.id, "fields" => [ "added_to_run" ], "employee_name" => employee.full_name } ])
        expect(PayrollItem.exists?(item.id)).to be(true)

        delete "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}",
          params: { confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 1, expected_worksheet_revision: 0 }, as: :json
        expect(response).to have_http_status(:no_content), response.body
        expect(draft_for.payload).to eq("employees" => { second.id.to_s => { "bonus" => 4 } }, "additional_employee_ids" => [])
      end

      it "keeps saved draft edits through unapprove" do
        calculate!
        approve!
        leftover_draft!
        revision = pay_period.reload.worksheet_revision

        post path(pay_period, "unapprove"), params: { reason: "Hours need another look" }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(pay_period.reload).to have_attributes(status: "calculated", worksheet_revision: revision + 1)
        expect(draft_for).to have_attributes(lock_version: 3, payload: hash_including("employees" => { employee.id.to_s => { "bonus" => 25 } }))
      end

      it "retains draft edits for employees outside an explicit calculation roster" do
        save_draft(employees_payload(employee.id => { bonus: 10 }, second.id => { bonus: 55 }), lock: nil, revision: 0)
        post path(pay_period, "run_payroll"), params: {
          hours: { employee.id.to_s => { regular: 80, overtime: 0 } },
          bonuses: { employee.id.to_s => 10 },
          employee_ids: [ employee.id ],
          expected_draft_lock_version: 1,
          expected_worksheet_revision: 0
        }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(draft_for.payload["employees"]).to eq(second.id.to_s => { "bonus" => 55 })
      end

      it "requires expected_worksheet_revision when Calculate supplies expected_draft_lock_version" do
        save_draft(employees_payload(employee.id => { bonus: 10 }), lock: nil, revision: 0)
        post path(pay_period, "run_payroll"), params: {
          hours: { employee.id.to_s => { regular: 80, overtime: 0 } },
          expected_draft_lock_version: 1
        }, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(body["code"]).to eq("invalid_worksheet_draft")
      end

      it "rejects malformed nested payroll_field_inputs and named_loan_payments entries" do
        save_draft(employees_payload(employee.id => { payroll_field_inputs: { "1" => nil } }), lock: nil, revision: 0)
        expect(response).to have_http_status(:unprocessable_content)
        expect(body["code"]).to eq("invalid_worksheet_draft")

        save_draft(employees_payload(employee.id => { named_loan_payments: { "1" => { mode: "bogus" } } }), lock: nil, revision: 0)
        expect(response).to have_http_status(:unprocessable_content)
        expect(body["code"]).to eq("invalid_worksheet_draft")
      end

      it "preserves draft hours when a PayrollItemEditModal update keeps saved hours with unchanged holiday and PTO fields" do
        item = create(:payroll_item, pay_period: pay_period, company: company, employee: employee,
          hours_worked: 10, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, hours_source_key: "timecard_ocr")
        save_draft(employees_payload(employee.id => { hours: { regular: 40, overtime: 0 } }), lock: nil, revision: 0)

        modal_attrs = { hours_worked: 30, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, bonus: 25 }
        patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}",
          params: { payroll_item: modal_attrs }, as: :json
        expect(response).to have_http_status(:conflict)
        expect(body["code"]).to eq("hours_source_conflict")
        token = body.fetch("hours_source_conflict").fetch("token")

        patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}",
          params: {
            payroll_item: modal_attrs,
            hours_source_choices: { employee.id.to_s => { choice: "keep", token: token } }
          }, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(item.reload).to have_attributes(hours_worked: 10, bonus: 25)
        expect(draft_for.payload["employees"]).to eq(employee.id.to_s => { "hours" => { "regular" => 40, "overtime" => 0 } })
      end
    end
  end

  context "when payroll.firm_ops is off" do
    it "hides drafts and refuses the draft endpoints" do
      leftover_draft!
      get path
      expect(body.fetch("pay_period")).to include("worksheet_draft_enabled" => false, "worksheet_draft" => nil, "worksheet_revision" => 0)

      save_draft(employees_payload(employee.id => { bonus: 1 }), lock: 3, revision: 0)
      expect(response).to have_http_status(:forbidden)
      discard_draft(lock: 3, revision: 0)
      expect(response).to have_http_status(:forbidden)
      expect(draft_for.lock_version).to eq(3)
    end

    it "never returns draft conflicts or pending blocks, clears stale drafts on every flow, and nothing replays after switching on" do
      revision = -> { pay_period.reload.worksheet_revision }

      # Calculate with stale expectations.
      leftover_draft!
      calculate!(pay_period, expected_draft_lock_version: 99, expected_worksheet_revision: 99)
      expect(draft_for).to be_nil
      expect(revision.call).to eq(1)

      # Hours import over the draft's fields.
      leftover_draft!(pay_period, employee.id.to_s => { "hours" => { "regular" => 1 } })
      post path(pay_period, "apply_timecard_import"), params: { pay_period_id: pay_period.id,
        mappings: [ { employee_id: second.id, regular_hours: 16, overtime_hours: 0 } ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft_for).to be_nil
      expect(revision.call).to eq(2)

      # Single-item edit.
      leftover_draft!(pay_period, second.id.to_s => { "hours" => { "regular" => 3 } })
      item = pay_period.payroll_items.find_by!(employee_id: second.id)
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}", params: { payroll_item: { bonus: 7 } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft_for).to be_nil
      expect(revision.call).to eq(3)

      # Refresh setup.
      leftover_draft!
      post path(pay_period, "refresh_setup"), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft_for).to be_nil
      expect(revision.call).to be > 3

      # Approve, unapprove, approve again, commit.
      leftover_draft!
      approve!
      expect(draft_for).to be_nil
      leftover_draft!
      post path(pay_period, "unapprove"), params: { reason: "Recheck the entered hours" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft_for).to be_nil
      approve!
      leftover_draft!
      before_commit = revision.call
      post path(pay_period, "commit"), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft_for).to be_nil
      expect(revision.call).to eq(before_commit + 1)

      # Void.
      leftover_draft!
      post path(pay_period, "void"), params: { confirmation: AdminOverrideService.payroll_confirmation(pay_period.reload),
        unpaid_acknowledgement: true, reason: "Synthetic void" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft_for).to be_nil
      expect(revision.call).to eq(before_commit + 2)

      # Uncommitted deletion with a stale draft and no confirmation.
      fresh = PayPeriod.create!(company: company, start_date: anchor_date + 1.day, end_date: anchor_date + 14.days,
        pay_date: anchor_date + 17.days, status: "draft")
      leftover_draft!(fresh)
      delete path(fresh), as: :json
      expect(response).to have_http_status(:no_content), response.body
      expect(PayPeriodWorksheetDraft.count).to eq(0)

      turn_on_firm_ops!
      get path
      expect(body.dig("pay_period", "worksheet_draft")).to be_nil
      expect(body.dig("pay_period", "worksheet_draft_enabled")).to be(true)
    end
  end
end
