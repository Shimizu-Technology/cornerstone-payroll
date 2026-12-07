# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe Timekeeping::HoursReport do
  let(:company) { create(:company, name: "Hours Builder Co") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:contributor) { create(:user, role: :portal_employee, organization: company.organization, company: company, name: "Tess Contributor") }
  let(:period) { Timekeeping::WorkSummary::Period.new(start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 7), source: "custom") }

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  def employee!(first_name)
    employee = in_company { create(:employee, company: company, first_name: first_name, last_name: "Test") }
    assign_review_group!(company, employee, admin)
    employee
  end

  def group_id(employee)
    in_company { TimekeepingWorkerAssignment.active.joins(:clock_subject).find_by!(timekeeping_clock_subjects: { employee_id: employee.id }).review_group_id }
  end

  def day_log!(employee, date, minutes)
    in_company do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      log = TimekeepingWorkLog.create!(company: company, clock_subject: subject, employee: employee, kind: "day_log", work_date: date,
        created_by_user: admin, current_revision_number: 1, total_minutes: minutes.sum, review_status: "pending", version: 1)
      revision = TimekeepingWorkLogRevision.create!(company: company, work_log: log, revision_number: 1, author_user: admin, author_kind: "worker",
        total_minutes: minutes.sum, action_key: "k-#{SecureRandom.hex(4)}", request_fingerprint: SecureRandom.hex(32), created_at: Time.current)
      minutes.each_with_index do |value, index|
        TimekeepingWorkLine.create!(company: company, work_log: log, revision: revision, position: index + 1, minutes: value, work_date: date,
          created_at: Time.current)
      end
      log
    end
  end

  def time_only!(date, minutes, description = "Owner review")
    in_company do
      grant = TimekeepingTimeOnlyGrant.find_or_create_by!(company: company, user: contributor, status: "active") do |row|
        row.grant_reason = "Owner costing"
        row.granted_by_user = admin
        row.granted_at = Time.current
      end
      TimekeepingTimeOnlyEntry.create!(company: company, grant: grant, user: contributor, work_date: date, minutes: minutes, description: description,
        action_key: "to-#{SecureRandom.hex(4)}", request_fingerprint: SecureRandom.hex(32), submitted_at: Time.current)
    end
  end

  def build(group_ids:, include_time_only: false)
    scope = Timekeeping::HoursReport::Scope.new(group_ids: group_ids, include_time_only: include_time_only)
    in_company { Timekeeping::HoursReport.new(company: company, period: period, scope: scope).payload }
  end

  it "flags repeated Log my day and more than 24 hours, leaves time for costing unflagged, and keeps to the scope" do
    ana = employee!("Ana")
    ben = employee!("Ben")
    day_log!(ana, Date.new(2026, 12, 2), [ 600, 300 ])
    day_log!(ana, Date.new(2026, 12, 2), [ 600 ])
    day_log!(ben, Date.new(2026, 12, 3), [ 60 ])
    time_only!(Date.new(2026, 12, 3), 1000)
    time_only!(Date.new(2026, 12, 3), 500)

    payload = build(group_ids: [ group_id(ana) ], include_time_only: true)
    ana_rows = payload["rows"].select { |row| row["source"] == "day_log" }
    expect(ana_rows.map { |row| row.dig("person", "name") }.uniq).to eq([ "Ana Test" ])
    expect(ana_rows.map { |row| row["overlap_reasons"] }).to all(eq(%w[repeated_day_log over_24_hours]))
    expect(ana_rows.map { |row| row["flags"] }).to all(eq(%w[uncategorized client_less overlapping unresolved]))
    contributor_rows = payload["rows"].select { |row| row["source"] == "time_only" }
    expect(contributor_rows.map { |row| row["flags"] }).to all(eq([ "overlapping" ]))
    expect(contributor_rows.map { |row| row["overlap_reasons"] }).to all(eq([ "over_24_hours" ]))
    expect(payload.dig("totals", "minutes")).to eq(3000)
    expect(payload.dig("totals", "by_source")).to include("day_log" => { "minutes" => 1500, "hours" => "25.00" },
      "time_only" => { "minutes" => 1500, "hours" => "25.00" })
    expect(payload["people"].map { |row| row["name"] }).to eq([ "Ana Test", "Tess Contributor" ])

    without_contributors = build(group_ids: [ group_id(ana) ])
    expect(without_contributors["rows"].map { |row| row["source"] }.uniq).to eq([ "day_log" ])
    expect(build(group_ids: [])["rows"]).to eq([])
  end

  it "gives one person's part of the report with the same totals as their row, and changes the fingerprint only with the time" do
    ana = employee!("Ana")
    ben = employee!("Ben")
    day_log!(ana, Date.new(2026, 12, 2), [ 90 ])
    day_log!(ben, Date.new(2026, 12, 2), [ 30 ])
    scope = described_class::Scope.new(group_ids: [ group_id(ana), group_id(ben) ], include_time_only: false)
    report = in_company { described_class.new(company: company, period: period, scope: scope) }

    full = in_company { report.payload }
    person = in_company { report.payload(person_key: "employee:#{ana.id}") }
    expect(person.dig("totals", "minutes")).to eq(full["people"].find { |row| row["key"] == "employee:#{ana.id}" }["minutes"])
    expect(person["rows"].map { |row| row.dig("person", "key") }.uniq).to eq([ "employee:#{ana.id}" ])
    expect { in_company { report.payload(person_key: "employee:0") } }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("person_not_found") }

    again = in_company { described_class.new(company: company, period: period, scope: scope).payload }
    expect(again["fingerprint"]).to eq(full["fingerprint"])
    day_log!(ben, Date.new(2026, 12, 4), [ 15 ])
    changed = in_company { described_class.new(company: company, period: period, scope: scope).payload }
    expect(changed["fingerprint"]).not_to eq(full["fingerprint"])
  end

  it "reads Log my day and time for costing in a fixed number of queries however many there are" do
    ana = employee!("Ana")
    scope_ids = [ group_id(ana) ]
    count_queries = lambda do
      count = 0
      callback = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:sql].start_with?("SET ", "RESET ", "SAVEPOINT", "RELEASE") }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { build(group_ids: scope_ids, include_time_only: true) }
      count
    end

    day_log!(ana, Date.new(2026, 12, 2), [ 30 ])
    time_only!(Date.new(2026, 12, 2), 30)
    baseline = count_queries.call
    5.times { |index| day_log!(ana, Date.new(2026, 12, 3 + (index % 3)), [ 30, 15 ]) }
    4.times { |index| time_only!(Date.new(2026, 12, 4 + index), 20) }
    expect(count_queries.call).to eq(baseline)
  end

  it "refuses a period with more entries than it can show instead of cutting totals short" do
    stub_const("#{described_class}::ROW_LIMIT", 2)
    3.times { time_only!(Date.new(2026, 12, 2), 10) }
    expect { build(group_ids: [], include_time_only: true) }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("report_too_large") }
  end

  describe Timekeeping::HoursReport::CsvExport do
    it "neutralizes formulas behind leading whitespace and control characters, and leaves ordinary text and numbers alone" do
      dangerous = [ "=1+1", " =HYPERLINK(\"x\")", "\n+1", "\t=1", "\r@SUM(1)", "\v-2", "\u0000=1", "  \t @x", "-1", "@me" ]
      expect(dangerous.map { |value| described_class.text(value) }).to eq(dangerous.map { |value| "'#{value}" })
      expect([ "Alpha Co", "Ana Cruz", "1.50", "" ].map { |value| described_class.text(value) }).to eq([ "Alpha Co", "Ana Cruz", "1.50", "" ])
    end

    it "neutralizes a time-only description and a person name in the detailed and summary files" do
      contributor.update!(name: "=cmd|' /C calc'!A0")
      time_only!(Date.new(2026, 12, 2), 30, " +SUM(A1:A9)")
      payload = build(group_ids: [], include_time_only: true)
      detail = CSV.parse(described_class.new(payload, kind: "detail_csv", reference: "HR-T").generate)
      row = detail.find { |cells| cells[3] == "Time for costing" }
      expect(row[0]).to eq("'=cmd|' /C calc'!A0")
      expect(row[8]).to eq("' +SUM(A1:A9)")
      expect(row[9..10]).to eq([ "30", "0.50" ])
      summary = CSV.parse(described_class.new(payload, kind: "summary_csv", reference: "HR-T").generate)
      expect(summary.find { |cells| cells[0]&.include?("cmd") }[0]).to eq("'=cmd|' /C calc'!A0")
      expect(summary.find { |cells| cells[0] == "Total" }[3..4]).to eq([ "30", "0.50" ])
    end
  end
end
