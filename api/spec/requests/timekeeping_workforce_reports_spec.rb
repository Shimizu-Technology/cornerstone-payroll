# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"

# p3.10 (#883): workforce hours exports (four agreeing downloads) and the
# searchable timekeeping activity history, for staff reviewers and
# company-scoped time supervisors, dark behind the company phone clock.
RSpec.describe "Timekeeping workforce hours exports and activity history", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:home_company) { create(:company, organization: organization, name: "Home Live Co", payroll_environment: "live") }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Workforce Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-workforce-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-workforce-demo" })
  end
  let(:other_demo_company) do
    create(:company,
      organization: other_organization,
      name: "Other Workforce Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-workforce-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-workforce-demo" })
  end

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_p310_org_admin")
  end
  let(:manager_north) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Marco North", clerk_id: "user_p310_mgr_north")
  end
  let(:unassigned_manager) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true,
      name: "Uma Unassigned", clerk_id: "user_p310_mgr_unassigned")
  end
  let(:cross_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_demo_company, name: "Cross Org", clerk_id: "user_p310_cross_org")
  end
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.p310@demo-clock.example", clerk_id: "user_p310_supervisor")
  end

  let(:employee_a) do
    create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly", pay_rate: 27.35)
  end
  let(:employee_b) do
    create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly", pay_rate: 31.40)
  end
  let(:employee_m) do
    create(:employee, company: company, department: nil, first_name: "Mina", last_name: "Reyes", employment_type: "salary", pay_rate: 98_765.00)
  end

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:from_date) { "2026-12-06" }
  let(:to_date) { "2026-12-19" }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "sam.p310@demo-clock.example"
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 19, 18, 0))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!

    CompanyAssignment.create!(user: manager_north, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: unassigned_manager, company: company, granted_by: org_admin)

    TenantScope.with_company(company.id) do
      @activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
      { employee_a => %w[hourly nonexempt], employee_b => %w[hourly nonexempt], employee_m => %w[salary exempt] }.each do |emp, (basis, ot)|
        exempt = ot == "exempt"
        EmployeeWorkProfile.create!(
          company: company, employee: emp, effective_on: Date.new(2026, 1, 1), pay_basis: basis, overtime_status: ot,
          timekeeping_mode: "manual", source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current,
          exemption_reason: exempt ? "Executive duties test" : nil, standard_weekly_hours: exempt ? 40 : nil
        )
      end

      @north = TimekeepingReviewGroup.create!(company: company, name: "North Group", code: "NORTH", status: "active", created_by_user: org_admin)
      @south = TimekeepingReviewGroup.create!(company: company, name: "South Group", code: "SOUTH", status: "active", created_by_user: org_admin)
      [ [ @north, org_admin ], [ @south, org_admin ], [ @north, manager_north ], [ @north, supervisor ] ].each do |group, user|
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: user, assigned_by_user: org_admin,
          assigned_at: guam.local(2026, 12, 1, 9, 0), status: "active")
      end

      @subject_a = TimekeepingClockSubject.create!(company: company, employee: employee_a)
      @subject_b = TimekeepingClockSubject.create!(company: company, employee: employee_b)
      @subject_m = TimekeepingClockSubject.create!(company: company, employee: employee_m)
      { @subject_a => @north, @subject_b => @south, @subject_m => @north }.each do |subject, group|
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: subject, employee: subject.employee, review_group: group, version: 1,
          assigned_at: guam.local(2026, 12, 1, 0, 0), assigned_by_user: org_admin, status: "active"
        )
      end
    end

    TenantScope.with_company(other_demo_company.id) do
      ModuleSwitch.turn_on_for_demo!(other_demo_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: cross_org_admin, expected_id: nil)
    end
  end

  def headers_for(user, target_company: company, extra: {})
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id)).merge(extra)
  end

  def ts(date, time)
    guam.parse("#{date} #{time}").utc
  end

  def week_start(date)
    date - date.wday.days
  end

  def create_shift!(subject:, in_at:, out_at:, breaks: [])
    TenantScope.with_company(company.id) do
      in_date = PayrollBusinessClock.date_for(in_at)
      out_date = out_at && PayrollBusinessClock.date_for(out_at)
      paid = breaks.select { |b| b[:paid] }.sum { |b| (b[:ended_at] - b[:started_at]).to_i }
      unpaid = breaks.reject { |b| b[:paid] }.sum { |b| (b[:ended_at] - b[:started_at]).to_i }
      shift = TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: @activation, status: out_at ? "completed" : "working",
        entry_source: "phone", timezone: "Pacific/Guam", clocked_in_at: in_at, clocked_out_at: out_at,
        clock_in_work_date: in_date, clock_out_work_date: out_date, workweek_started_on: week_start(in_date),
        paid_break_seconds: out_at ? paid : 0, unpaid_break_seconds: out_at ? unpaid : 0,
        worked_seconds: out_at ? (out_at - in_at).to_i - unpaid : nil
      )
      [ [ "clock_in", in_at ], [ "clock_out", out_at ] ].each do |type, at|
        next unless at

        date = PayrollBusinessClock.date_for(at)
        TimekeepingPunch.create!(
          company: company, clock_subject: subject, shift: shift, module_switch: @activation, actor_user: org_admin,
          punch_type: type, capture_channel: "manual_recovery", occurred_at: at, work_date: date,
          workweek_started_on: week_start(date), timezone: "Pacific/Guam", client_action_key: "p310-#{type}-#{SecureRandom.hex(6)}"
        )
      end
      breaks.each do |b|
        date = PayrollBusinessClock.date_for(b[:started_at])
        TimekeepingBreak.create!(
          company: company, clock_subject: subject, employee_id: subject.employee_id, shift: shift, module_switch: @activation,
          actor_user: org_admin, capture_channel: "manual_recovery", break_type: b[:break_type], status: "completed",
          paid: b[:paid], qualifying_unpaid_meal: !b[:paid], fully_relieved: !b[:paid], started_at: b[:started_at],
          ended_at: b[:ended_at], start_work_date: date, end_work_date: date, workweek_started_on: week_start(date),
          timezone: "Pacific/Guam", start_action_key: "p310-bs-#{SecureRandom.hex(6)}", end_action_key: "p310-be-#{SecureRandom.hex(6)}",
          duration_seconds: (b[:ended_at] - b[:started_at]).to_i, notes: b[:notes]
        )
      end
      shift
    end
  end

  def meal(date, from = "12:00", to = "12:30")
    { break_type: "unpaid_meal", paid: false, started_at: ts(date, from), ended_at: ts(date, to) }
  end

  def review_token(shift, actor)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}", headers: headers_for(actor)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("shift", "source_revision")
  end

  def decide!(shift, status, actor: org_admin, reason: "Checked against the schedule")
    rev = review_token(shift, actor)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}/decisions",
      params: { review_status: status, reason: reason, expected_correction_revision: rev["correction_revision"],
                expected_decision_number: rev["decision_number"], expected_revision_token: rev["revision_token"],
                action_key: "p310-decide-#{shift.id}-#{SecureRandom.hex(4)}" }.to_json,
      headers: headers_for(actor)
    expect(response).to have_http_status(:created), response.body
  end

  def correct!(shift, in_at:, out_at:, reason:, actor: org_admin)
    rev = review_token(shift, actor)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift.id}/corrections",
      params: { corrected_clocked_in_at: in_at.iso8601, corrected_clocked_out_at: out_at.iso8601, corrected_paid_break_seconds: 0,
                corrected_unpaid_break_seconds: 0, reason: reason, expected_correction_revision: rev["correction_revision"],
                expected_decision_number: rev["decision_number"], expected_revision_token: rev["revision_token"],
                action_key: "p310-correct-#{shift.id}-#{SecureRandom.hex(4)}" }.to_json,
      headers: headers_for(actor)
    expect(response).to have_http_status(:created), response.body
  end

  # Ana (North): Mon-Fri of the first week, 8.5 hours each, then an overnight
  # Saturday shift into the second week (46.5 hours in week one, so 6.5
  # overtime). Week two: a corrected shift, a denied one, one needing a
  # correction, an approved one with a paid rest, a pending one and an open
  # one. Mina (North) is a confirmed exempt worker with 45 hours. Ben is in
  # South.
  def build_team!
    shifts = {}
    (7..11).each do |day|
      date = "2026-12-#{format('%02d', day)}"
      shifts[:"a_#{day}"] = create_shift!(subject: @subject_a, in_at: ts(date, "08:00"), out_at: ts(date, "17:00"), breaks: [ meal(date) ])
    end
    shifts[:a_overnight] = create_shift!(subject: @subject_a, in_at: ts("2026-12-12", "20:00"), out_at: ts("2026-12-13", "02:00"))
    shifts[:a_corrected] = create_shift!(subject: @subject_a, in_at: ts("2026-12-14", "08:00"), out_at: ts("2026-12-14", "12:00"))
    shifts[:a_denied] = create_shift!(subject: @subject_a, in_at: ts("2026-12-15", "08:00"), out_at: ts("2026-12-15", "11:00"))
    shifts[:a_fix] = create_shift!(subject: @subject_a, in_at: ts("2026-12-16", "08:00"), out_at: ts("2026-12-16", "12:15"))
    shifts[:a_approved] = create_shift!(subject: @subject_a, in_at: ts("2026-12-17", "08:00"), out_at: ts("2026-12-17", "14:07:31"),
      breaks: [ { break_type: "paid_rest", paid: true, started_at: ts("2026-12-17", "10:00"), ended_at: ts("2026-12-17", "10:10"),
                  notes: "=HYPERLINK(\"http://x.test\")" } ])
    shifts[:a_pending] = create_shift!(subject: @subject_a, in_at: ts("2026-12-18", "09:00"), out_at: ts("2026-12-18", "13:20"))
    shifts[:a_open] = create_shift!(subject: @subject_a, in_at: ts("2026-12-19", "17:00"), out_at: nil)
    (7..11).each do |day|
      date = "2026-12-#{format('%02d', day)}"
      shifts[:"m_#{day}"] = create_shift!(subject: @subject_m, in_at: ts(date, "07:00"), out_at: ts(date, "16:00"))
    end
    shifts[:b_7] = create_shift!(subject: @subject_b, in_at: ts("2026-12-07", "06:00"), out_at: ts("2026-12-07", "15:00"), breaks: [ meal("2026-12-07") ])
    shifts[:b_8] = create_shift!(subject: @subject_b, in_at: ts("2026-12-08", "06:00"), out_at: ts("2026-12-08", "10:00"))

    TenantScope.with_company(company.id) do
      TimekeepingShiftException.create!(
        company: company, clock_subject: @subject_a, employee_id: employee_a.id, shift: shifts[:a_pending], module_switch: @activation,
        actor_user: org_admin, exception_type: "meal_waiver", authority_kind: "worker_report", capture_channel: "manual_recovery",
        work_date: Date.new(2026, 12, 18), workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam", worker_consented: true,
        reason: "​=cmd|' /C calc'!A0", evidence_summary: "Worker asked to skip the meal", recorded_at: ts("2026-12-18", "13:20"),
        client_action_key: "p310-exc-#{SecureRandom.hex(4)}"
      )
      TimekeepingRecoveryEvent.create!(
        company: company, clock_subject: @subject_b, shift: shifts[:b_8], module_switch: @activation, actor_user: org_admin,
        recovery_kind: "missed_clock_out", recovery_source: "missed_punch", reason: "South forgot to clock out",
        occurred_at: ts("2026-12-08", "18:00"), work_date: Date.new(2026, 12, 8), workweek_started_on: Date.new(2026, 12, 6),
        timezone: "Pacific/Guam", client_action_key: "p310-rec-#{SecureRandom.hex(4)}"
      )
      TimekeepingKioskLockEvent.create!(company: company, kind: "unlock", scope: "company", actor_user: org_admin,
        occurred_at: ts("2026-12-10", "09:00"))
    end

    correct!(shifts[:a_corrected], in_at: ts("2026-12-14", "08:00"), out_at: ts("2026-12-14", "12:45"), reason: "＝SUM(1,1) forgot to clock out")
    decide!(shifts[:a_corrected], "approved")
    decide!(shifts[:a_denied], "denied", reason: "Not scheduled that day")
    decide!(shifts[:a_fix], "needs_correction", actor: manager_north, reason: "+Check the end time")
    decide!(shifts[:a_approved], "approved")
    [ :a_7, :a_8, :a_9, :a_10, :a_11, :a_overnight, :m_7, :m_8, :m_9, :m_10, :m_11 ].each { |key| decide!(shifts[key], "approved") }
    decide!(shifts[:b_7], "approved")
    shifts
  end

  def export_path(prefix = "admin")
    "/api/v1/#{prefix}/timekeeping_workforce_exports"
  end

  def download(kind, user: org_admin, prefix: "admin", **params)
    get "#{export_path(prefix)}/download", params: { kind: kind, from_date: from_date, to_date: to_date }.merge(params), headers: headers_for(user)
    expect(response).to have_http_status(:ok), response.body
    response.body
  end

  def csv_table(body, first_header)
    rows = CSV.parse(body)
    start = rows.index { |row| row[0] == first_header }
    header = rows[start]
    data = rows[(start + 1)..].take_while { |row| row.any? }
    [ header, data ]
  end

  def pdf_text(body)
    PDF::Reader.new(StringIO.new(body)).pages.map(&:text).join("\n")
  end

  def hours(seconds)
    format("%.2f", (seconds.to_d / 3600).round(2))
  end

  describe "four agreeing downloads" do
    it "gives the same totals in the summary PDF, timesheets PDF, summary CSV and the sum of the detailed CSV" do
      shifts = build_team!

      get export_path, params: { from_date: from_date, to_date: to_date }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      preview = response.parsed_body
      totals = preview["totals"]
      workers = preview["workers"].index_by { |worker| worker["name"] }
      ana = workers.fetch("Ana Cruz")["totals"]
      mina = workers.fetch("Mina Reyes")["totals"]

      # Week one for Ana: 5 x 8.5h + 4h of the overnight shift = 46.5h -> 6.5h overtime.
      overnight = preview["rows"].find { |row| row["shift_id"] == shifts[:a_overnight].id }
      expect(overnight).to include("worked_seconds" => 6 * 3600, "regular_seconds" => 2 * 3600, "overtime_seconds" => 4 * 3600)
      friday = preview["rows"].find { |row| row["shift_id"] == shifts[:a_11].id }
      expect(friday).to include("worked_seconds" => 30_600, "regular_seconds" => 30_600 - 9000, "overtime_seconds" => 9000)
      # Exempt Mina: 45h, all regular.
      expect(mina).to include("worked_seconds" => 45 * 3600, "overtime_seconds" => 0, "regular_seconds" => 45 * 3600)

      statuses = preview["rows"].to_h { |row| [ row["shift_id"], row["review_status"] ] }
      expect(statuses).to include(shifts[:a_corrected].id => "approved", shifts[:a_denied].id => "denied",
        shifts[:a_fix].id => "needs_correction", shifts[:a_pending].id => "pending")
      corrected = preview["rows"].find { |row| row["shift_id"] == shifts[:a_corrected].id }
      expect(corrected).to include("corrected" => true, "worked_seconds" => 4 * 3600 + 45 * 60)
      denied = preview["rows"].find { |row| row["shift_id"] == shifts[:a_denied].id }
      expect(denied).to include("counted" => false, "regular_seconds" => 0, "overtime_seconds" => 0)
      expect(preview["open_shifts"].map { |row| row["shift_id"] }).to eq([ shifts[:a_open].id ])
      expect(totals["denied_shift_count"]).to eq(1)
      expect(totals["worked_seconds"]).to eq(totals["regular_seconds"] + totals["overtime_seconds"])
      expect(totals["worked_seconds"]).to eq(totals["approved_seconds"] + totals["pending_seconds"] + totals["needs_correction_seconds"])
      expect(preview["workers"].sum { |worker| worker["totals"]["worked_seconds"] }).to eq(totals["worked_seconds"])

      # Detailed CSV: the counted rows add up to the totals, to the second and the hundredth-hour.
      header, data = csv_table(download("detailed_csv"), "Worker")
      col = header.each_with_index.to_h
      total_row = data.find { |row| row[0] == "Total counted" }
      shift_rows = data.reject { |row| row[0] == "Total counted" }
      counted = shift_rows.select { |row| row[col.fetch("Counted")] == "Yes" }
      expect(shift_rows.size).to eq(preview["rows"].size)
      %w[Worked Regular Overtime].each do |name|
        sum = counted.sum { |row| row[col.fetch("#{name} seconds")].to_i }
        expect(sum).to eq(totals["#{name.downcase}_seconds"])
        expect(total_row[col.fetch("#{name} seconds")].to_i).to eq(sum)
        expect(hours(sum)).to eq(totals["#{name.downcase}_hours"])
        expect(total_row[col.fetch("#{name} hours")]).to eq(totals["#{name.downcase}_hours"])
      end
      %w[Paid Unpaid].each do |name|
        expect(counted.sum { |row| row[col.fetch("#{name} break seconds")].to_i }).to eq(totals["#{name.downcase}_break_seconds"])
      end

      # Summary CSV: the same worker and grand totals.
      s_header, s_data = csv_table(download("summary_csv"), "Worker")
      s_col = s_header.each_with_index.to_h
      s_total = s_data.find { |row| row[0] == "Total" }
      s_workers = s_data.reject { |row| row[0] == "Total" }.index_by(&:first)
      expect(s_total[s_col.fetch("Worked hours")]).to eq(totals["worked_hours"])
      expect(s_total[s_col.fetch("Regular hours")]).to eq(totals["regular_hours"])
      expect(s_total[s_col.fetch("Overtime hours")]).to eq(totals["overtime_hours"])
      expect(s_total[s_col.fetch("Worked seconds")].to_i).to eq(totals["worked_seconds"])
      expect(s_workers.values.sum { |row| row[s_col.fetch("Worked seconds")].to_i }).to eq(totals["worked_seconds"])
      expect(s_workers.fetch("Ana Cruz")[s_col.fetch("Overtime hours")]).to eq(ana["overtime_hours"])
      expect(s_workers.fetch("Ana Cruz")[s_col.fetch("Denied shifts")]).to eq("1")
      expect(s_workers.fetch("Ana Cruz")[s_col.fetch("Open shifts")]).to eq("1")

      # Hours summary PDF: the grand total row and each worker's row.
      summary_pdf = pdf_text(download("hours_summary_pdf"))
      expect(summary_pdf).to include("Hours summary", "Harbor Workforce Demo Co", "Reference #{preview['reference']}")
      expect(summary_pdf).to match(/Total\s+#{totals['shift_count']}\s+#{Regexp.escape(totals['regular_hours'])}\s+#{Regexp.escape(totals['overtime_hours'])}\s+#{Regexp.escape(totals['worked_hours'])}/)
      preview["workers"].each do |worker|
        t = worker["totals"]
        expect(summary_pdf).to match(/#{worker['name']}\s+#{t['shift_count']}\s+#{t['regular_hours']}\s+#{t['overtime_hours']}\s+#{t['worked_hours']}/)
      end

      # Signable timesheets: one per worker, totals matching, with signature lines.
      timesheets = pdf_text(download("timesheet_pdf"))
      worker_totals = timesheets.scan(/Total\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+(\d+) counted/)
      expect(worker_totals.size).to eq(preview["workers"].size)
      preview["workers"].each_with_index do |worker, index|
        t = worker["totals"]
        expect(worker_totals[index]).to eq([ t["paid_break_hours"], t["unpaid_break_hours"], t["regular_hours"], t["overtime_hours"],
                                             t["worked_hours"], t["shift_count"].to_s ])
      end
      expect(timesheets.scan("Worker signature").size).to eq(preview["workers"].size)
      expect(timesheets.scan("Supervisor signature").size).to eq(preview["workers"].size)

      # Every file carries the same scope reference.
      expect(download("detailed_csv")).to include(preview["reference"])
      expect(download("summary_csv")).to include(preview["reference"])
    end

    it "counts the workweek's earlier days when the range starts mid-week" do
      shifts = build_team!

      get export_path, params: { from_date: "2026-12-10", to_date: to_date }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      rows = response.parsed_body["rows"]
      expect(rows.map { |row| row["shift_id"] }).not_to include(shifts[:a_7].id, shifts[:a_9].id)
      thursday = rows.find { |row| row["shift_id"] == shifts[:a_10].id }
      friday = rows.find { |row| row["shift_id"] == shifts[:a_11].id }
      expect(thursday["overtime_seconds"]).to eq(0)
      expect(friday["overtime_seconds"]).to eq(9000)
    end

    it "neutralizes formulas in CSV text and keeps numbers as numbers" do
      build_team!
      csv = download("detailed_csv")
      expect(csv).not_to match(/^=|,=|,\+|,-[A-Za-z]/)
      expect(Timekeeping::WorkforceAccess.csv_text("=SUM(A1)")).to eq("'=SUM(A1)")
      expect(Timekeeping::WorkforceAccess.csv_text("​=1+1")).to eq("'​=1+1")
      expect(Timekeeping::WorkforceAccess.csv_text("＝SUM(1)")).to eq("'＝SUM(1)")
      expect(Timekeeping::WorkforceAccess.csv_text("  @cmd")).to eq("'  @cmd")
      expect(Timekeeping::WorkforceAccess.csv_text(" +1")).to eq("' +1")
      expect(Timekeeping::WorkforceAccess.csv_text("Ana Cruz")).to eq("Ana Cruz")
    end

    it "records each download in the activity history" do
      build_team!
      download("summary_csv")
      log = AuditLog.where(company_id: company.id, action: "timekeeping_workforce_exports#download").sole
      expect(log.user_id).to eq(org_admin.id)
      expect(log.metadata).to include("kind" => "summary_csv", "from_date" => from_date, "audience" => "staff")
    end
  end

  describe "role scoping and confidentiality" do
    it "limits a time supervisor to its review groups and never exposes pay data" do
      shifts = build_team!

      get export_path("supervisor"), params: { from_date: from_date, to_date: to_date }, headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body["audience"]).to eq("supervisor")
      expect(body["pay_periods"]).to eq([])
      expect(body["scope"]["review_groups"].map { |group| group["id"] }).to eq([ @north.id ])
      expect(body["rows"].map { |row| row["shift_id"] }).not_to include(shifts[:b_7].id, shifts[:b_8].id)
      expect(body["workers"].map { |worker| worker["name"] }).to contain_exactly("Ana Cruz", "Mina Reyes")

      # Same scope, same numbers: the staff export of North agrees with the supervisor's.
      get export_path, params: { from_date: from_date, to_date: to_date, review_group_id: @north.id }, headers: headers_for(org_admin)
      expect(response.parsed_body["totals"]).to eq(body["totals"])
      expect(response.parsed_body["reference"]).to eq(body["reference"])

      forbidden = /27\.35|31\.40|98,?765|pay_?rate|pay basis|pay_basis|salary|hourly|exempt|wage|ssn|\$/i
      expect(response.body).not_to match(forbidden)
      %w[detailed_csv summary_csv].each do |kind|
        expect(download(kind, user: supervisor, prefix: "supervisor")).not_to match(forbidden)
      end
      %w[hours_summary_pdf timesheet_pdf].each do |kind|
        text = pdf_text(download(kind, user: supervisor, prefix: "supervisor"))
        expect(text).not_to match(forbidden)
        expect(text).not_to include("Ben Santos")
      end

      get "#{export_path('supervisor')}/download", params: { kind: "summary_csv", from_date: from_date, to_date: to_date, review_group_id: @south.id },
        headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

      get export_path("supervisor"), params: { from_date: from_date, to_date: to_date, employee_id: employee_b.id }, headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["rows"]).to eq([])

      # A supervisor cannot use the staff routes, nor pick a pay period there.
      get export_path, params: { from_date: from_date, to_date: to_date }, headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/timekeeping_activity_history", params: { from_date: from_date, to_date: to_date }, headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses staff with no review group, other tenants, support view sessions and bad input" do
      build_team!

      get export_path, params: { from_date: from_date, to_date: to_date }, headers: headers_for(unassigned_manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("reviewer_scope_required")

      get export_path, params: { from_date: from_date, to_date: to_date }, headers: headers_for(cross_org_admin)
      expect(response.status).to be_in([ 403, 404 ])
      get export_path, params: { from_date: from_date, to_date: to_date }, headers: headers_for(org_admin, target_company: other_demo_company)
      expect(response.status).to be_in([ 403, 404 ])
      get export_path("supervisor"), params: { from_date: from_date, to_date: to_date },
        headers: headers_for(supervisor, target_company: other_demo_company)
      expect(response).to have_http_status(:forbidden)

      allow(Current).to receive(:view_as_grant).and_return(double("ViewAsGrant", present?: true, company_id: company.id))
      get "#{export_path}/download", params: { kind: "summary_csv", from_date: from_date, to_date: to_date }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/timekeeping_activity_history/export", params: { from_date: from_date, to_date: to_date }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:forbidden)
      allow(Current).to receive(:view_as_grant).and_call_original

      get "#{export_path}/download", params: { kind: "payroll_register", from_date: from_date, to_date: to_date }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:unprocessable_content)
      get export_path, params: { from_date: "2026-10-01", to_date: to_date }, headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("date_range_too_long")
      get export_path, params: { from_date: "12/06/2026", to_date: to_date }, headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("invalid_from_date")
      expect(AuditLog.where(action: "timekeeping_workforce_exports#download")).to be_empty
    end

    it "stays dark when the phone clock is off and for companies that cannot turn it on" do
      build_team!
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: @activation.id, reason: "Pause the demo")
      end

      [ export_path, "#{export_path}/download?kind=summary_csv", "/api/v1/admin/timekeeping_activity_history",
        "/api/v1/admin/timekeeping_activity_history/export" ].each do |path|
        get path, params: { from_date: from_date, to_date: to_date }, headers: headers_for(org_admin)
        expect(response).to have_http_status(:not_found), "#{path}: #{response.status}"
        expect(response.parsed_body["code"]).to eq("module_switched_off")
      end
      %w[timekeeping_workforce_exports timekeeping_activity_history].each do |path|
        get "/api/v1/supervisor/#{path}", params: { from_date: from_date, to_date: to_date }, headers: headers_for(supervisor)
        expect(response).to have_http_status(:not_found)
      end

      live = create(:company, organization: organization, name: "Live Workforce Co", payroll_environment: "live")
      CompanyAssignment.create!(user: manager_north, company: live, granted_by: org_admin)
      expect(ModuleSwitch.key_allowed_for_company?(live, Timekeeping::PhoneClock::SWITCH_KEY)).to be(false)
      get export_path, params: { from_date: from_date, to_date: to_date }, headers: headers_for(org_admin, target_company: live)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "activity history" do
    let(:history_path) { "/api/v1/admin/timekeeping_activity_history" }

    def history(user: org_admin, prefix: "admin", **params)
      get "/api/v1/#{prefix}/timekeeping_activity_history", params: { from_date: from_date, to_date: to_date }.merge(params), headers: headers_for(user)
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body
    end

    it "shows timekeeping changes and who made them, for staff" do
      shifts = build_team!
      stub_const("Timekeeping::ActivityHistory::PAGE_SIZE", 10_000)
      body = history
      expect(response.headers["Cache-Control"]).to include("no-store")
      actions = body["events"].map { |event| event["action"] }
      expect(actions).to include("clock_in", "clock_out", "break_started", "break_ended", "shift_corrected", "review_approved",
        "review_denied", "review_needs_correction", "meal_waiver:worker_report", "missed_clock_out", "kiosk_unlock")
      correction = body["events"].find { |event| event["action"] == "shift_corrected" }
      expect(correction).to include("shift_id" => shifts[:a_corrected].id, "category" => "correction")
      expect(correction["actor"]).to eq("id" => org_admin.id, "name" => "Rosa Admin")
      expect(correction["worker"]).to eq("id" => employee_a.id, "name" => "Ana Cruz")
      expect(correction["review_group"]["name"]).to eq("North Group")
      needs = body["events"].find { |event| event["action"] == "review_needs_correction" }
      expect(needs["actor"]["name"]).to eq("Marco North")
      expect(body["filters"]["categories"].map { |c| c["key"] }).to include("kiosk", "access")

      # Pages are ordered newest first and never repeat or skip an event.
      stub_const("Timekeeping::ActivityHistory::PAGE_SIZE", 7)
      seen = []
      cursor = nil
      loop do
        page = history(cursor: cursor)
        seen.concat(page["events"].map { |event| event["id"] })
        cursor = page.dig("pagination", "next_cursor")
        break unless cursor
      end
      stub_const("Timekeeping::ActivityHistory::PAGE_SIZE", 10_000)
      all = history["events"]
      expect(seen).to eq(all.map { |event| event["id"] })
      expect(seen.uniq.size).to eq(seen.size)
      times = all.map { |event| Time.iso8601(event["occurred_at"]) }
      expect(times).to eq(times.sort.reverse)
    end

    it "filters by category, actor, worker, review group, text and dates, and downloads the same view as CSV" do
      shifts = build_team!

      reviews = history(category: "review")["events"]
      expect(reviews).to all(include("category" => "review"))
      expect(reviews.size).to eq(TimekeepingShiftReviewDecision.where(company_id: company.id).count)

      by_marco = history(actor_user_id: manager_north.id)["events"]
      expect(by_marco.map { |event| event["action"] }).to eq([ "review_needs_correction" ])

      ben = history(employee_id: employee_b.id)["events"]
      expect(ben).not_to be_empty
      expect(ben).to all(satisfy { |event| event.dig("worker", "id") == employee_b.id })

      south = history(review_group_id: @south.id)["events"]
      expect(south).to all(satisfy { |event| event.dig("review_group", "id") == @south.id })
      expect(south.map { |event| event["action"] }).to include("missed_clock_out")

      expect(history(q: "forgot to clock out")["events"].map { |event| event["action"] }).to contain_exactly("shift_corrected", "missed_clock_out")
      expect(history(q: "ana cruz")["events"]).to all(satisfy { |event| event.dig("worker", "name") == "Ana Cruz" })
      expect(history(q: "correction requested")["events"].map { |event| event["action"] }).to eq([ "review_needs_correction" ])
      expect(history(q: "100%_")["events"]).to eq([])

      one_day = history(from_date: "2026-12-14", to_date: "2026-12-14")["events"]
      expect(one_day).not_to be_empty
      expect(one_day.map { |event| event["occurred_at"][0, 10] }.uniq).to eq([ "2026-12-14" ])

      get "#{history_path}/export", params: { from_date: from_date, to_date: to_date, category: "review" }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Content-Disposition"]).to include("attachment", "timekeeping-activity-2026-12-06-to-2026-12-19.csv")
      header, rows = csv_table(response.body, "When")
      expect(header).to eq([ "When", "Category", "Action", "Actor", "Worker", "Review group", "Details", "Channel", "Shift reference", "Event reference" ])
      expect(rows.map(&:last)).to eq(reviews.map { |event| event["id"] })
      expect(rows.find { |row| row[2] == "Correction requested" }[6]).to eq("'+Check the end time")

      get "#{history_path}/export", params: { from_date: from_date, to_date: to_date }, headers: headers_for(org_admin)
      all_csv = CSV.parse(response.body)
      details = all_csv.map { |row| row[6] }.compact
      expect(details).to include("Revision 1: ＝SUM(1,1) forgot to clock out")
      expect(details).to include("'​=cmd|' /C calc'!A0")
      expect(details).to include("paid rest (paid) =HYPERLINK(\"http://x.test\")")
      expect(all_csv.flatten.compact).to all(satisfy { |cell| !cell.match?(/\A[=+\-@]/) || cell.match?(/\A-?\d/) })

      # Downloads show up in the history, with who downloaded and what.
      download("summary_csv")
      downloads = history(category: "export", to_date: "2026-12-19")["events"]
      expect(downloads.map { |event| event["action"] }).to include("timekeeping_workforce_exports#download", "timekeeping_activity_history#export")
      expect(downloads.first["actor"]["name"]).to eq("Rosa Admin")
      expect(downloads.find { |event| event["action"] == "timekeeping_workforce_exports#download" }["detail"]).to include("Summary by worker (CSV)")

      access = history(category: "access", from_date: "2026-11-30")["events"]
      expect(access.map { |event| event["action"] }).to include("reviewer_assigned", "worker_assigned", "review_group_created")
      expect(access.find { |event| event["action"] == "reviewer_assigned" && event["detail"] == "Reviewer: Sam Supervisor" }).to be_present
    end

    it "shows a time supervisor only its review groups' shift events and its own downloads" do
      shifts = build_team!
      download("summary_csv") # a staff download the supervisor must not see

      get "/api/v1/supervisor/timekeeping_workforce_exports/download", params: { kind: "detailed_csv", from_date: from_date, to_date: to_date },
        headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)

      body = history(user: supervisor, prefix: "supervisor")
      expect(body["audience"]).to eq("supervisor")
      expect(body["filters"]["categories"].map { |c| c["key"] }).not_to include("kiosk", "access")
      expect(body["filters"]["review_groups"].map { |g| g["id"] }).to eq([ @north.id ])
      events = body["events"]
      expect(events.map { |event| event.dig("review_group", "id") }.compact.uniq).to eq([ @north.id ])
      expect(events.map { |event| event["shift_id"] }).not_to include(shifts[:b_7].id, shifts[:b_8].id)
      expect(events.map { |event| event["action"] }).not_to include("kiosk_unlock", "missed_clock_out", "reviewer_assigned")
      downloads = events.select { |event| event["category"] == "export" }
      expect(downloads.map { |event| event["actor"]["id"] }).to eq([ supervisor.id ])
      expect(body["filters"]["workers"].map { |w| w["name"] }).to contain_exactly("Ana Cruz", "Mina Reyes")

      get "/api/v1/supervisor/timekeeping_activity_history", params: { from_date: from_date, to_date: to_date, category: "kiosk" },
        headers: headers_for(supervisor)
      expect(response).to have_http_status(:unprocessable_content)
      get "/api/v1/supervisor/timekeeping_activity_history", params: { from_date: from_date, to_date: to_date, review_group_id: @south.id },
        headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/supervisor/timekeeping_activity_history/export", params: { from_date: from_date, to_date: to_date }, headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("Ben Santos", "South Group", "Rosa Admin downloaded")
      expect(AuditLog.where(action: "timekeeping_activity_history#export", user_id: supervisor.id).sole.metadata["audience"]).to eq("supervisor")
    end

    it "rejects malformed cursors and over-long searches" do
      build_team!
      get history_path, params: { from_date: from_date, to_date: to_date, cursor: "not-a-cursor" }, headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("invalid_cursor")
      get history_path, params: { from_date: from_date, to_date: to_date, q: "x" * 101 }, headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("invalid_query")
      get history_path, params: { from_date: "2026-01-01", to_date: to_date }, headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("date_range_too_long")
    end
  end
end
