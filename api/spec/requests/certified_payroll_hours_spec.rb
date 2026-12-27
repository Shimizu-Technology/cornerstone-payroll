# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.1: certified hours entry by weekly
# grid and by CSV. Dark: every endpoint answers 403 module_off until the
# demo-only payroll.certified_payroll switch is open. The J2 week (SPEC §8) is
# entered both ways and must save identical rows in the same order.
RSpec.describe "Certified payroll hours", type: :request do
  include EmployeeLinkHelpers

  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization) }
  let(:other_company) { create_live_demo_company(organization: organization, name: "Second Demo", fixture_key: "second-demo") }
  let(:real_company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "super_admin", clerk_id: "user_hours_admin") }
  let(:client_user) do
    DemoEmailApproval.create!(company: company, email: "carla.client@demo-clock.example", source: "admin_added", created_by: admin)
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
      email: "carla.client@demo-clock.example", clerk_id: "user_hours_client")
  end
  let(:base) { "/api/v1/admin/certified_payroll" }
  let(:hours_path) { "#{base}/time_entries" }

  # J2: GU20260010 Mod 1 (05/18/2026, NDAA Heavy) on Project A.
  let!(:project) { CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: admin) }
  let!(:layer) do
    CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: admin)
  end
  let!(:laborer) { CertifiedPayrollClassification.create!(company: company, code: "LAB", name: "Laborer: Common or General", created_by: admin) }
  let!(:carpenter) { CertifiedPayrollClassification.create!(company: company, code: "CARP", name: "Carpenter (Form Work Only)", created_by: admin) }
  let!(:wd) do
    CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "GU20260010", modification_number: "1",
      wd_source_type: "sam_dba", effective_on: Date.new(2026, 5, 18), created_by: admin)
  end
  let!(:rates) do
    [ CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: laborer, basic_hourly_rate: "11.45", created_by: admin),
      CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: carpenter, basic_hourly_rate: "17.48",
        fringe_hourly_rate: "1.25", created_by: admin) ]
  end
  let!(:worker) { create(:employee, company: company, first_name: "Joaquin", last_name: "Cruz", pay_rate: 15) }
  let!(:second_worker) { create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15) }
  # A weekly period, Sunday to Saturday.
  let!(:period) { create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19)) }

  # 20h Laborer, 16h Carpenter with a Wednesday split, 10h private: 46h. Listed out of order on purpose.
  let(:j2_lines) do
    [
      { work_date: "2026-06-12", sequence_in_day: 2, project_id: nil, classification_id: nil, hours_worked: "6" },
      { work_date: "2026-06-10", sequence_in_day: 2, start_time: "11:00", project_id: project.id, classification_id: carpenter.id, hours_worked: "4" },
      { work_date: "2026-06-08", project_id: project.id, classification_id: laborer.id, hours_worked: "8" },
      { work_date: "2026-06-10", sequence_in_day: 1, start_time: "07:00", project_id: project.id, classification_id: laborer.id, hours_worked: "4" },
      { work_date: "2026-06-09", project_id: project.id, classification_id: laborer.id, hours_worked: "8" },
      { work_date: "2026-06-11", project_id: project.id, classification_id: carpenter.id, hours_worked: "8" },
      { work_date: "2026-06-12", sequence_in_day: 1, project_id: project.id, classification_id: carpenter.id, hours_worked: "4" },
      { work_date: "2026-06-13", project_id: nil, classification_id: nil, hours_worked: "4" }
    ]
  end
  let(:j2_csv) do
    <<~CSV
      employee,work_date,project,classification,hours,sequence,start_time
      Joaquin Cruz,2026-06-12,,,6,2,
      #{worker.id},6/10/2026,PROJ-A,CARP,4,2,11:00
      "Cruz, Joaquin",2026-06-08,PROJ-A,Laborer: Common or General,8,,
      Joaquin Cruz,2026-06-10,proj-a,LAB,4,1,07:00
      Joaquin Cruz,2026-06-09,Project A,LAB,8,,
      Joaquin Cruz,2026-06-11,PROJ-A,Carpenter (Form Work Only),8,,
      Joaquin Cruz,2026-06-12,PROJ-A,CARP,4,1,
      Joaquin Cruz,2026-06-13,,,4,,
    CSV
  end

  def headers(user, target: company)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => target.id.to_s)
  end

  def open_switch!(target = company)
    CompanyModuleSwitch.create!(company: target, key: key, turned_on_at: Time.current, turned_on_by: admin)
  end

  def save_grid(lines, employee: worker, pay_period: period, user: admin)
    put "#{hours_path}/replace", params: { pay_period_id: pay_period.id, employee_id: employee.id, entries: lines }, headers: headers(user), as: :json
  end

  def import_csv(text, commit:, pay_period: period)
    post "#{hours_path}/import", params: { pay_period_id: pay_period.id, text: text, commit: commit }, headers: headers(admin), as: :json
  end

  # What the calculation will read, in the order rows were written (id order).
  def saved_rows(pay_period = period)
    CertifiedPayrollTimeEntry.where(pay_period: pay_period).order(:id).map do |entry|
      entry.attributes.slice("company_id", "pay_period_id", "employee_id", "work_date", "workweek_started_on", "started_at", "sequence_in_day",
        "project_id", "classification_id", "hours_worked", "source_reference_ids")
    end
  end

  describe "while the switch is off" do
    let!(:entry) do
      CertifiedPayrollTimeEntry.create!(company: company, pay_period: period, employee: worker, work_date: Date.new(2026, 6, 8),
        workweek_started_on: Date.new(2026, 6, 7), sequence_in_day: 1, hours_worked: 8, source_type: "manual_entry", entered_by: admin)
    end
    let(:every_endpoint) do
      [
        [ :get, hours_path, {} ], [ :get, hours_path, { pay_period_id: period.id } ],
        [ :put, "#{hours_path}/replace", { pay_period_id: period.id, employee_id: worker.id, entries: [] } ],
        [ :post, "#{hours_path}/import", { pay_period_id: period.id, text: j2_csv } ],
        [ :post, "#{hours_path}/import", { pay_period_id: period.id, text: j2_csv, commit: true } ]
      ]
    end

    def expect_every_endpoint_off(target, user: admin)
      get "#{base}/projects", headers: headers(user, target: target)
      setup_refusal = [ response.status, response.parsed_body ]
      expect(setup_refusal).to eq([ 403, { "code" => "module_off", "error" => "Certified payroll is turned off for this company." } ])
      every_endpoint.each do |verb, path, body|
        # A GET carries its parameters in the query string.
        format = verb == :get ? {} : { as: :json }
        send(verb, path, params: body, headers: headers(user, target: target), **format)
        # The same refusal as the other certified payroll endpoints, word for word.
        expect([ response.status, response.parsed_body ]).to eq(setup_refusal), -> { "#{verb} #{path}: #{response.status} #{response.body}" }
      end
    end

    it "answers the same 403 module_off as the setup endpoints on every endpoint and changes nothing" do
      expect { expect_every_endpoint_off(company) }.not_to change {
        [ CertifiedPayrollTimeEntry.pluck(:id, :hours_worked), AuditLog.where("action LIKE 'certified_payroll%'").count ]
      }
    end

    it "stays off after the switch is turned off, and for a real company even with a stray switch row" do
      activation = open_switch!
      ModuleSwitch.turn_off!(company, key, actor: admin, expected_id: activation.id, reason: "Rehearsal finished")
      expect_every_endpoint_off(company)

      CompanyModuleSwitch.create!(company: real_company, key: key, turned_on_at: Time.current, turned_on_by: admin)
      real_admin = create(:user, company: real_company, organization: organization, role: "super_admin", clerk_id: "user_hours_real")
      get hours_path, headers: headers(real_admin, target: real_company)
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ])
    end
  end

  describe "with the switch open on a demo company" do
    before do
      open_switch!
      load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    end

    it "enters the J2 week by grid and by CSV and saves identical rows in the same day order" do
      save_grid(j2_lines)
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body["warnings"]).to eq([])
      grid_rows = saved_rows
      expect(grid_rows.size).to eq(8)
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).pluck(:source_type).uniq).to eq([ "manual_entry" ])

      # Day order: (work_date, started_at NULLS LAST, sequence_in_day); the grid list came in shuffled.
      ordered = CertifiedPayrollTimeEntry.where(pay_period: period).in_day_order.pluck(:id)
      expect(ordered).to eq(CertifiedPayrollTimeEntry.where(pay_period: period).order(:id).pluck(:id))
      expect(response.parsed_body["entries"].pluck("id")).to eq(ordered)
      expect(response.parsed_body["entries"].map { |row| [ row["work_date"], row["sequence_in_day"], row["start_time"], row["hours_worked"] ] }).to eq([
        [ "2026-06-08", 1, nil, "8" ], [ "2026-06-09", 1, nil, "8" ], [ "2026-06-10", 1, "07:00", "4" ], [ "2026-06-10", 2, "11:00", "4" ],
        [ "2026-06-11", 1, nil, "8" ], [ "2026-06-12", 1, nil, "4" ], [ "2026-06-12", 2, nil, "6" ], [ "2026-06-13", 1, nil, "4" ]
      ])
      totals = CertifiedPayrollTimeEntry.where(pay_period: period).group(:classification_id).sum(:hours_worked)
      expect(totals).to eq(laborer.id => 20, carpenter.id => 16, nil => 10)
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).pluck(:workweek_started_on).uniq).to eq([ Date.new(2026, 6, 7) ])
      wednesday = CertifiedPayrollTimeEntry.where(pay_period: period, work_date: Date.new(2026, 6, 10)).order(:sequence_in_day).pluck(:started_at)
      expect(wednesday.map { |time| time.in_time_zone("Pacific/Guam").strftime("%H:%M") }).to eq(%w[07:00 11:00])

      # Clear the grid, then enter the same week from the CSV.
      save_grid([])
      expect(response).to have_http_status(:ok)
      expect(CertifiedPayrollTimeEntry.where(pay_period: period)).to be_empty

      import_csv(j2_csv, commit: false)
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body).to include("committed" => false)
      expect(response.parsed_body["import"]).to include("can_import" => true, "line_errors" => [], "warnings" => [])
      expect(CertifiedPayrollTimeEntry.where(pay_period: period)).to be_empty

      import_csv(j2_csv, commit: true)
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body).to include("committed" => true)
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).pluck(:source_type).uniq).to eq([ "csv_import" ])
      expect(saved_rows).to eq(grid_rows)
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).in_day_order.pluck(:id))
        .to eq(CertifiedPayrollTimeEntry.where(pay_period: period).order(:id).pluck(:id))
      expect(AuditLog.where(action: "certified_payroll_time_entries#replace").order(:id).pluck(Arel.sql("metadata->>'source_type'")))
        .to eq(%w[manual_entry manual_entry csv_import])
    end

    it "saves a line whose classification has no rate, with a warning, and refuses a covered line on a period that isn't weekly" do
      helper = CertifiedPayrollClassification.create!(company: company, code: "HELP", name: "Helper", created_by: admin)
      save_grid([ { work_date: "2026-06-08", project_id: project.id, classification_id: helper.id, hours_worked: "8" } ])
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(response.parsed_body["warnings"].sole["message"]).to match(/Helper on project PROJ-A has no usable rate on 2026-06-08.*before approval/)
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).count).to eq(1)

      biweekly = create(:pay_period, company: company, start_date: Date.new(2026, 6, 14), end_date: Date.new(2026, 6, 27), pay_date: Date.new(2026, 7, 2))
      save_grid([ { work_date: "2026-06-15", project_id: project.id, classification_id: laborer.id, hours_worked: "8" } ], pay_period: biweekly)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["line_errors"].sole["message"]).to match(/requires weekly pay, but this pay period runs 14 days/)
      # Private work has no weekly-pay rule.
      save_grid([ { work_date: "2026-06-15", hours_worked: "8" } ], pay_period: biweekly)
      expect(response).to have_http_status(:ok), -> { response.body }
    end

    it "refuses edits while the period is approved, by grid and by CSV, and allows them again after unapprove" do
      save_grid(j2_lines)
      before = saved_rows
      period.update_columns(status: "approved", approved_at: Time.current, approved_by_id: admin.id)

      save_grid(j2_lines.first(2))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(CertifiedPayroll::TimeEntries::LOCKED)
      import_csv(j2_csv, commit: true)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(CertifiedPayroll::TimeEntries::LOCKED)
      import_csv(j2_csv, commit: false)
      expect(response.parsed_body.dig("import", "can_import")).to be(false)
      get hours_path, params: { pay_period_id: period.id }, headers: headers(admin)
      expect(response.parsed_body["pay_period"]).to include("open" => false, "locked_message" => CertifiedPayroll::TimeEntries::LOCKED)
      expect(saved_rows).to eq(before)

      PayPeriodLifecycleService.new(pay_period: period, actor: admin).unapprove!(reason: "Correct the Friday private hours")
      save_grid(j2_lines.first(2))
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).count).to eq(2)

      period.update_columns(status: "committed", committed_at: Time.current)
      save_grid(j2_lines)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).count).to eq(2)
    end

    it "refuses a repeated sequence, and a day with several lines but no sequence, by grid and by CSV" do
      save_grid([
        { work_date: "2026-06-10", sequence_in_day: 1, project_id: project.id, classification_id: laborer.id, hours_worked: "4" },
        { work_date: "2026-06-10", sequence_in_day: 1, project_id: project.id, classification_id: carpenter.id, hours_worked: "4" }
      ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["line_errors"]).to eq([ { "line" => 2, "message" => "repeats sequence 1 for Joaquin Cruz on 2026-06-10, already on line 1." } ])

      import_csv(<<~CSV, commit: true)
        employee,work_date,project,classification,hours
        Joaquin Cruz,2026-06-10,PROJ-A,LAB,4
        Joaquin Cruz,2026-06-10,PROJ-A,CARP,4
      CSV
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("import", "line_errors").pluck("line")).to eq([ 2, 3 ])
      expect(response.parsed_body.dig("import", "line_errors").first["message"]).to match(/needs a sequence/)
      expect(CertifiedPayrollTimeEntry.count).to eq(0)
    end

    it "lets a void-and-replace correction run re-enter the same days with the same sequences" do
      save_grid(j2_lines)
      original = saved_rows
      period.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current)
      correction = create(:pay_period, company: company, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date,
        correction_status: "correction", source_pay_period: period)

      save_grid(j2_lines)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(CertifiedPayroll::TimeEntries::VOIDED)

      import_csv(j2_csv, commit: true, pay_period: correction)
      expect(response).to have_http_status(:ok), -> { response.body }
      keys = ->(rows) { rows.map { |row| row.except("pay_period_id") } }
      expect(keys.call(saved_rows(correction))).to eq(keys.call(original))
      expect(saved_rows).to eq(original)
    end

    it "imports all or none: one bad line saves nothing, and saving replaces only the employees the file names" do
      save_grid([ { work_date: "2026-06-08", hours_worked: "3" } ], employee: second_worker)
      import_csv(j2_csv + "Joaquin Cruz,2026-06-13,PROJ-A,Welder,2,2,\n", commit: true)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("import", "line_errors")).to eq([ { "line" => 10, "message" => "doesn't match any classification: “Welder”. Add it on the Classifications page first, or fix the spelling." } ])
      expect(CertifiedPayrollTimeEntry.where(employee: worker)).to be_empty

      import_csv(j2_csv, commit: false)
      expect(response.parsed_body.dig("import", "counts")).to eq("lines" => 8, "employees" => 1, "existing_entries" => 0)
      import_csv(j2_csv, commit: true)
      expect(CertifiedPayrollTimeEntry.where(employee: worker).count).to eq(8)
      expect(CertifiedPayrollTimeEntry.where(employee: second_worker).pluck(:hours_worked)).to eq([ 3 ])
    end

    it "refuses a project or classification name that fits more than one, and a header with two columns for one field" do
      CertifiedPayrollProject.create!(company: company, code: "PROJ-B", name: "Project A", contractor_role: "prime", created_by: admin)
      import_csv("employee,work_date,project,classification,hours\nJoaquin Cruz,2026-06-08,Project A,LAB,8\n", commit: true)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("import", "line_errors").sole["message"]).to eq("matches more than one project: “Project A”. Use the code of the one you mean.")
      import_csv("employee,work_date,project,classification,hours\nJoaquin Cruz,2026-06-08,PROJ-A,LAB,8\n", commit: true)
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(CertifiedPayrollTimeEntry.sole.project_id).to eq(project.id)

      import_csv("employee,work_date,hours,hours_worked\nJoaquin Cruz,2026-06-10,4,8\n", commit: false)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Line 1: the header has 2 hours columns (hours, hours_worked). Keep one.")
      expect(CertifiedPayrollTimeEntry.sole.hours_worked).to eq(8)
    end

    it "reads and shows each start time in the workweek timezone of its own work date, so an unchanged grid save keeps it" do
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 9), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday workweek")
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Asia/Tokyo",
        effective_on: Date.new(2026, 6, 10), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday workweek, new office")
      import_csv(j2_csv, commit: true)
      expect(response).to have_http_status(:ok), -> { response.body }
      wednesday = CertifiedPayrollTimeEntry.where(work_date: Date.new(2026, 6, 10)).order(:sequence_in_day)
      expect(wednesday.map { |entry| entry.started_at.in_time_zone("Asia/Tokyo").strftime("%H:%M") }).to eq(%w[07:00 11:00])
      stored = saved_rows

      get hours_path, params: { pay_period_id: period.id }, headers: headers(admin)
      shown = response.parsed_body["entries"]
      expect(shown.select { |row| row["work_date"] == "2026-06-10" }.pluck("start_time")).to eq(%w[07:00 11:00])
      save_grid(shown.map { |row| row.slice("work_date", "sequence_in_day", "start_time", "project_id", "classification_id", "hours_worked") })
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(saved_rows).to eq(stored)
    end

    it "keeps a CSV's own sequence numbers when the grid saves the day unchanged" do
      import_csv(<<~CSV, commit: true)
        employee,work_date,project,classification,hours,sequence
        Joaquin Cruz,2026-06-10,PROJ-A,LAB,4,10
        Joaquin Cruz,2026-06-10,PROJ-A,CARP,4,20
      CSV
      expect(response).to have_http_status(:ok), -> { response.body }
      stored = saved_rows
      expect(stored.pluck("sequence_in_day")).to eq([ 10, 20 ])
      shown = response.parsed_body["entries"]
      save_grid(shown.map { |row| row.slice("work_date", "sequence_in_day", "start_time", "project_id", "classification_id", "hours_worked") })
      expect(response).to have_http_status(:ok), -> { response.body }
      expect(CertifiedPayrollTimeEntry.where(pay_period: period).pluck(:source_type).uniq).to eq([ "manual_entry" ])
      expect(saved_rows).to eq(stored)
    end

    it "explains bad lines without saving: hours, dates outside the period, archived work and start times out of order" do
      project.update!(status: "archived", archived_at: Time.current, archived_by: admin)
      save_grid([
        { work_date: "2026-06-06", hours_worked: "8" },
        { work_date: "2026-06-08", hours_worked: "0" },
        { work_date: "2026-06-09", project_id: project.id, classification_id: laborer.id, hours_worked: "8" },
        { work_date: "2026-06-10", sequence_in_day: 1, start_time: "11:00", hours_worked: "4" },
        { work_date: "2026-06-10", sequence_in_day: 2, start_time: "07:00", hours_worked: "4" },
        { work_date: "2026-06-11", sequence_in_day: 1, start_time: "07:00", hours_worked: "4" },
        { work_date: "2026-06-11", sequence_in_day: 2, hours_worked: "4" }
      ])
      expect(response).to have_http_status(:unprocessable_entity)
      messages = response.parsed_body["line_errors"].to_h { |error| [ error["line"], error["message"] ] }
      expect(messages[1]).to match(/outside this pay period/)
      expect(messages[2]).to match(/0 or less/)
      expect(messages[3]).to match(/PROJ-A, which is archived/)
      expect(messages[5]).to match(/starts at 07:00, not after sequence 1 \(11:00\)/)
      expect(messages[7]).to match(/needs a start time/)
      expect(CertifiedPayrollTimeEntry.count).to eq(0)
    end

    it "never reads or writes another company's pay periods, employees, projects or entries" do
      theirs_period = create(:pay_period, company: other_company, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
      theirs_worker = create(:employee, company: other_company, first_name: "Other", last_name: "Worker")
      theirs_project = CertifiedPayrollProject.create!(company: other_company, code: "THEIRS", name: "Theirs", contractor_role: "prime", created_by: admin)
      theirs_class = CertifiedPayrollClassification.create!(company: other_company, code: "T", name: "Theirs", created_by: admin)
      theirs_entry = CertifiedPayrollTimeEntry.create!(company: other_company, pay_period: theirs_period, employee: theirs_worker,
        work_date: Date.new(2026, 6, 8), workweek_started_on: Date.new(2026, 6, 7), sequence_in_day: 1, hours_worked: 5,
        source_type: "manual_entry", entered_by: admin)

      get hours_path, params: { pay_period_id: theirs_period.id }, headers: headers(admin)
      expect(response).to have_http_status(:not_found)
      save_grid([ { work_date: "2026-06-08", hours_worked: "1" } ], pay_period: theirs_period)
      expect(response).to have_http_status(:not_found)
      save_grid([ { work_date: "2026-06-08", hours_worked: "1" } ], employee: theirs_worker)
      expect(response).to have_http_status(:not_found)
      import_csv("employee,work_date,hours\n#{theirs_worker.id},2026-06-08,1\n", commit: true, pay_period: theirs_period)
      expect(response).to have_http_status(:not_found)
      import_csv("employee,work_date,hours\n#{theirs_worker.id},2026-06-08,1\n", commit: true)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("import", "line_errors").sole["message"]).to match(/isn't one of this company's payroll employees/)
      save_grid([ { work_date: "2026-06-08", project_id: theirs_project.id, classification_id: theirs_class.id, hours_worked: "1" } ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["line_errors"].pluck("message").join).to match(/isn't one of this company's certified payroll projects/)

      get hours_path, params: { pay_period_id: period.id }, headers: headers(admin)
      expect(response.parsed_body["entries"]).to eq([])
      expect(response.parsed_body["employees"].pluck("id")).not_to include(theirs_worker.id)
      expect(response.parsed_body["pay_periods"].pluck("id")).not_to include(theirs_period.id)
      expect(theirs_entry.reload.hours_worked).to eq(5)
      expect(CertifiedPayrollTimeEntry.where(company: company)).to be_empty

      # Asking as the other company without access to it is refused before anything is read.
      get hours_path, params: { pay_period_id: theirs_period.id }, headers: headers(admin, target: create(:company))
      expect(response.status).to be_in([ 403, 404 ])
    end

    it "keeps clients out" do
      get hours_path, headers: headers(client_user)
      expect(response.status).to be_in([ 401, 403 ])
      save_grid(j2_lines, user: client_user)
      expect(response.status).to be_in([ 401, 403 ])
      expect(CertifiedPayrollTimeEntry.count).to eq(0)
    end

    it "lists the pay periods, the open one first, with the employees, projects and classifications to choose from" do
      create(:employee, company: company, first_name: "Casey", last_name: "Contractor", employment_type: "contractor")
      get hours_path, headers: headers(admin)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("can_manage" => true)
      expect(body["pay_period"]).to include("id" => period.id, "open" => true, "days" => 7)
      expect(body["workweek"]).to eq("starts_on_weekday" => 0, "timezone" => "Pacific/Guam")
      expect(body["employees"].pluck("name")).to eq([ "Joaquin Cruz", "Ana Reyes" ])
      expect(body["projects"].pluck("code")).to eq([ "PROJ-A" ])
      expect(body["classifications"].pluck("code")).to eq(%w[CARP LAB])
    end
  end

  describe "entitlement" do
    before do
      open_switch!
      load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    end

    it "blocks writes with module_not_entitled for an enforced company without the add-on, but still reads" do
      assigner = PlatformEntitlements::InitialAssigner.new(actor: admin, reason: "Assign the spec plan")
      assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])

      save_grid(j2_lines)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "module_not_entitled", "switch_key" => key)
      import_csv(j2_csv, commit: true)
      expect(response.parsed_body).to include("code" => "module_not_entitled")
      get hours_path, headers: headers(admin)
      expect(response).to have_http_status(:ok)
      expect(CertifiedPayrollTimeEntry.count).to eq(0)
    end
  end
end
