# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §5.6: the early, friendly
# refusals, through the real endpoints. FinalGate and the marker stay the
# safety net; these only make the message clear where the mistake happens.
RSpec.describe "Certified payroll early refusals (CP-1.3a §5.6)", type: :request do
  include EmployeeLinkHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin).tap { |user| user.update!(clerk_id: "user_certified_refusals") } }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }

  def headers = bearer(admin.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)

  before do
    open_certified_switch!(company, admin)
    certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] })
  end

  it "refuses a run date change that strands certified hours with 422 and the F2 message (D1)" do
    patch "/api/v1/admin/pay_periods/#{run.id}", params: { pay_period: { start_date: "2026-06-09", end_date: "2026-06-15" } }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Certified hours on June 8, 2026 fall outside the new dates. Keep the original dates or move those hours first.")
    expect(run.reload.start_date).to eq(Date.new(2026, 6, 7))
  end

  it "answers 422 with the message for resolver and calculation refusals on recalculate, and for changed marked hours on update (B3)" do
    item = certified_calculate!(run, worker)
    CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter)).destroy!
    post "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}/recalculate", headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["errors"].first).to start_with("Joaquin Cruz, June 8, 2026, Carpenter (Form Work Only): Missing rate")

    patch "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}", params: { payroll_item: { hours_worked: 38 } }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("come from certified hours")
    expect(item.reload.hours_worked.to_d).to eq(40)
  end

  it "reports a resolver refusal as that employee's error in run_payroll's results and invalidates the run" do
    CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter)).destroy!
    post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ] }, headers: headers, as: :json
    errors = response.parsed_body.dig("results", "errors")
    expect(errors.to_s).to include("Missing rate for CARP")
    expect(run.reload).to be_draft
  end

  describe "B3: each save path refuses changed marked hours" do
    let!(:item) { certified_calculate!(run, worker) }

    it "run_payroll refuses a different worksheet value on a marked paycheck, and refuses ordinary pay once entries are gone" do
      # Review round 1 (GPT 6): refused before calculating, never overwritten under the calculator's permission.
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ], hours: { worker.id.to_s => { regular: 30 } } },
        headers: headers, as: :json
      expect(response.parsed_body.dig("results", "errors").to_s).to include("Regular hours for Joaquin Cruz come from certified hours")
      expect(item.reload.hours_worked.to_d).to eq(40)
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ], hours: { worker.id.to_s => { regular: 40 } } },
        headers: headers, as: :json
      expect(response.parsed_body.dig("results", "errors")).to be_blank

      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: [ worker.id ], hours: { worker.id.to_s => { regular: 40 } } },
        headers: headers, as: :json
      expect(response.parsed_body.dig("results", "errors").to_s).to include("Reset certified pay for Joaquin Cruz")
      expect(item.reload.certified_calculated_at).to be_present
    end

    # Review round 2: each worksheet-style source, applied to a marked paycheck with different worked hours.
    it "timecard apply refuses different hours on a marked paycheck" do
      timecard = Timecard.create!(company: company, pay_period: run, employee_name: worker.full_name, ocr_status: "reviewed",
        reviewed_by_name: "Admin", reviewed_at: Time.current, period_start: run.start_date, period_end: run.end_date)
      PunchEntry.create!(timecard: timecard, card_day: 1, date: run.start_date, clock_in: "08:00", clock_out: "16:00",
        confidence: 0.95, review_state: "approved", reviewed_by_name: "Admin")
      path = "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll"
      post path, params: { pay_period_id: run.id, employee_id: worker.id }, headers: headers, as: :json
      expect(response).to have_http_status(:conflict) # Staff first choose to replace the saved hours.
      token = response.parsed_body.dig("hours_source_conflict", "token")
      post path, params: { pay_period_id: run.id, employee_id: worker.id,
                           hours_source_choices: { worker.id.to_s => { choice: "replace", token: token } } }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("come from certified hours")
      expect([ item.reload.hours_worked.to_d, timecard.reload.applied_payroll_item_id ]).to eq([ 40, nil ])
    end

    it "a payroll import refuses different hours on a marked paycheck" do
      result = PayrollImport::ImportService.new(run.reload, actor: admin)
        .apply!(matched: [ { employee_id: worker.id, regular_hours: 30, overtime_hours: 0, total_tips: 0 } ], force_overwrite: true)
      expect(result[:errors].to_s).to include("Regular hours for Joaquin Cruz come from certified hours")
      expect(item.reload.hours_worked.to_d).to eq(40)
    end

    it "a payroll intake apply refuses different hours on a marked paycheck" do
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday workweek")
      # Intake needs a 14-day run; private (non-covered) certified hours keep weekly pay out of it.
      biweekly = weekly_run!(company, "2026-06-14", "2026-06-27", "2026-07-03")
      certified_entries!(biweekly, worker, admin, (15..19).map { |day| [ format("2026-06-%02d", day), 8, nil, nil ] })
      marked = certified_calculate!(biweekly, worker)
      session = create(:payroll_intake_session, company: company, pay_period: biweekly, status: "previewed", source_type: "spike_email",
        evidence_snapshot: {
          "workweek" => PayrollIntake::WorkweekEvidence.new(pay_period: biweekly).capture!,
          "source_period" => { "start_date" => biweekly.start_date.iso8601, "end_date" => biweekly.end_date.iso8601 }
        })
      row = create(:payroll_intake_row, payroll_intake_session: session, employee: worker, regular_hours: 30,
        week1_hours: 30, week2_hours: 0, reported_tips: 0, tips_paid_out: 0, week1_tips: 0, week2_tips: 0)
      apply = lambda do |hours_write|
        PayrollIntake::ApplyService.new(session: session, actor: admin, force_overwrite: true, hours_write: hours_write,
          row_overrides: [ { id: row.id, employee_id: worker.id, disposition: "included" } ]).call
      end
      # Staff first choose to replace the saved hours.
      token = begin
        apply.call(HoursSources::Write.new(actor: admin))
      rescue HoursSources::Write::Conflict => conflict
        conflict.details.fetch(:token)
      end
      # The whole apply is refused; the intake controller answers 422 with this message.
      expect { apply.call(HoursSources::Write.new(actor: admin, choices: { worker.id.to_s => { "choice" => "replace", "token" => token } })) }
        .to raise_error(CertifiedPayroll::CalculationError, /Regular hours for Joaquin Cruz come from certified hours/)
      expect(marked.reload.hours_worked.to_d).to eq(40)
    end

    it "recalculate refuses ordinary pay on a marked paycheck with 422" do
      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}/recalculate", headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["errors"].first).to include("Reset certified pay for Joaquin Cruz")
    end

    it "create refuses a first certified paycheck whose worksheet hours disagree with the certified total" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      certified_entries!(run.reload, other, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items", params: { employee_id: other.id, auto_calculate: true, payroll_item: { hours_worked: 5 } },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("Certified hours (8.00) don't match the worksheet hours (5.00) for Ana Reyes")
    end
  end

  describe "staff Reset and discard endpoints" do
    let!(:item) { certified_calculate!(run, worker) }
    let(:client_user) do
      DemoEmailApproval.create!(company: company, email: "carla.client@demo-builders.example", source: "admin_added", created_by: admin)
      create(:user, role: :client, client_access_level: "manager", organization: company.organization, company: company,
        email: "carla.client@demo-builders.example", clerk_id: "user_certified_refusals_client")
    end

    def reset_path = "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item.id}/reset_certified_pay"
    def discard_path = "/api/v1/admin/pay_periods/#{run.id}/discard_certified_hours"

    it "resets certified pay with a reason, audited, with the switch off, and refuses without one" do
      close_certified_switch!(company, admin)
      post reset_path, params: { reason: " " }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["errors"]).to eq([ "Give a reason for resetting certified pay." ])

      post reset_path, params: { reason: "Hours moved to ordinary pay" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payroll_item", "certified_hours")).to be(false)
      expect(item.reload.certified_calculated_at).to be_nil
      audit = AuditLog.find_by!(action: "certified_payroll#reset_pay", record_id: item.id)
      expect(audit.metadata["reason"]).to eq("Hours moved to ordinary pay")
      expect(audit.user_id).to eq(admin.id)
    end

    it "discards a worker's certified hours with a reason, audited, with the switch off" do
      close_certified_switch!(company, admin)
      post discard_path, params: { employee_ids: [ worker.id ], reason: "" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      post discard_path, params: { employee_ids: [ worker.id ], reason: "Certified payroll is off for this client" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["removed"]).to eq(5)
      expect(CertifiedPayrollTimeEntry.where(pay_period: run)).to be_empty
      expect(AuditLog.find_by!(action: "certified_payroll_time_entries#discard", record_id: run.id).metadata["reason"])
        .to eq("Certified payroll is off for this client")
    end

    it "refuses malformed worker ids before removing anything, and a reason that isn't text (review round 2, GPT 2)" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(run, other, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      reason = "Certified payroll is off for this client"
      [ [ "#{worker.id}-invalid" ], [ other.id, "#{worker.id}-invalid" ], [ "0" ], [ "-#{worker.id}" ], [ worker.id.to_f ], "#{worker.id}" ].each do |ids|
        post discard_path, params: { employee_ids: ids, reason: reason }, headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_content), ids.inspect
      end
      expect(CertifiedPayrollTimeEntry.where(pay_period: run).count).to eq(6)

      post discard_path, params: { employee_ids: [ worker.id ], reason: [] }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      post reset_path, params: { reason: [ "Moved" ] }, headers: headers, as: :json
      expect(response.parsed_body["errors"]).to eq([ "Give a reason for resetting certified pay." ])

      post discard_path, params: { employee_ids: [ worker.id.to_s, other.id ], reason: reason }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["removed"]).to eq(6)
    end

    it "removes nothing unless every listed worker id is valid, listed once and has certified hours here (review round 3, GPT)" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(run, other, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      foreign_company = create_live_demo_company(organization: company.organization, name: "Other Demo", fixture_key: "other-demo")
      foreign = create(:employee, company: foreign_company, first_name: "Lee", last_name: "Santos")
      no_hours = create(:employee, company: company, first_name: "Mia", last_name: "Flores")
      reason = "Certified payroll is off for this client"
      audits = -> { AuditLog.where(action: "certified_payroll_time_entries#discard", record_id: run.id).count }
      {
        [ worker.id, nil ] => "each once", [ nil, worker.id ] => "each once", [ worker.id, worker.id ] => "each once",
        [ worker.id, 2**64 ] => "each once", [ worker.id, 999_999_999 ] => "worker 999999999",
        [ worker.id, foreign.id ] => "worker #{foreign.id}", [ worker.id, no_hours.id ] => "worker #{no_hours.id}"
      }.each do |ids, message|
        post discard_path, params: { employee_ids: ids, reason: reason }, headers: headers, as: :json
        expect(response).to have_http_status(:unprocessable_content), ids.inspect
        expect(response.parsed_body["error"]).to include(message), ids.inspect
        expect(CertifiedPayrollTimeEntry.where(pay_period: run).count).to eq(6), ids.inspect
      end
      expect(audits.call).to eq(0)

      post discard_path, params: { employee_ids: [ other.id ], reason: reason }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["removed"]).to eq(1)
      expect(CertifiedPayrollTimeEntry.where(pay_period: run).pluck(:employee_id).uniq).to eq([ worker.id ])
      expect(AuditLog.where(action: "certified_payroll_time_entries#discard", record_id: run.id).sole.metadata["employee_ids"]).to eq([ other.id ])
    end

    it "lists certified hours on open payrolls for recovery with the switch off, staff only (§5.6)" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(run, other, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      close_certified_switch!(company, admin)
      get "/api/v1/admin/certified_payroll/time_entries/recovery", headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      rows = response.parsed_body["rows"].map { |row| row.slice("name", "hours", "paycheck", "payroll_item_id") }
      expect(rows).to eq([ { "name" => "Ana Reyes", "hours" => "8.0", "paycheck" => "none", "payroll_item_id" => nil },
                           { "name" => "Joaquin Cruz", "hours" => "40.0", "paycheck" => "certified", "payroll_item_id" => item.id } ])
      expect(response.parsed_body["can_manage"]).to be(true)

      client_headers = bearer(client_user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
      get "/api/v1/admin/certified_payroll/time_entries/recovery", headers: client_headers, as: :json
      expect(response.status).to be_in([ 401, 403 ])
    end

    it "keeps both actions to the company's own pay runs and to staff" do
      other_company = create_live_demo_company(organization: company.organization, name: "Other Demo", fixture_key: "other-demo")
      post reset_path, params: { reason: "Wrong client" }, headers: headers.merge("X-Company-Id" => other_company.id.to_s), as: :json
      expect(response.status).to be_in([ 403, 404 ])
      post discard_path, params: { employee_ids: [ worker.id ], reason: "Wrong client" }, headers: headers.merge("X-Company-Id" => other_company.id.to_s), as: :json
      expect(response.status).to be_in([ 403, 404 ])

      client_headers = bearer(client_user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
      post reset_path, params: { reason: "Not staff" }, headers: client_headers, as: :json
      expect(response.status).to be_in([ 401, 403 ])
      expect(item.reload.certified_calculated_at).to be_present
      expect(CertifiedPayrollTimeEntry.where(pay_period: run).count).to eq(5)
    end
  end
end
