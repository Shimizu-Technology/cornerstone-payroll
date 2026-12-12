# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe Timekeeping::HoursReport do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) do
    create(:company, organization: create(:organization), name: "Hours Builder Co", payroll_environment: "live", demo: true,
      subdomain_slug: "hours-builder-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "hours-builder" })
  end
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:contributor) do
    create(:user, role: :portal_employee, organization: company.organization, company: company, name: "Tess Contributor", email: "tess@demo-hours.example")
  end
  let(:period) { Timekeeping::WorkSummary::Period.new(start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 7), source: "custom") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "tess@demo-hours.example"
    example.run
  ensure
    saved.nil? ? ENV.delete(DemoOutbound::ENV_KEY) : ENV[DemoOutbound::ENV_KEY] = saved
  end

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  def employee!(first_name)
    employee = in_company { create(:employee, company: company, first_name: first_name, last_name: "Test") }
    # Assigned well before the period, so sessions in it resolve to the group.
    travel_to(Time.utc(2026, 11, 20)) { assign_review_group!(company, employee, admin) }
    employee
  end

  def guam
    Time.find_zone!("Pacific/Guam")
  end

  def activation
    @activation ||= begin
      enable_phone_clock!(company)
      in_company { CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY) }
    end
  end

  # A completed session as recorded (raw sessions can't overlap in the database).
  def shift!(employee, in_at, out_at)
    in_company do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      date = in_at.in_time_zone(guam).to_date
      TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "phone",
        clocked_in_at: in_at.utc, clocked_out_at: out_at.utc, clock_in_work_date: date, clock_out_work_date: out_at.in_time_zone(guam).to_date,
        workweek_started_on: date - date.wday, timezone: "Pacific/Guam", worked_seconds: (out_at - in_at).to_i
      )
    end
  end

  # A later clock-time correction written directly, the way an older
  # correction can leave sessions overlapping (the service refuses new ones).
  def move_shift!(shift, in_at, out_at)
    in_company do
      date = in_at.in_time_zone(guam).to_date
      TimekeepingShiftCorrection.create!(
        company: company, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id, shift: shift,
        module_switch: activation, review_group_id: group_id(shift.clock_subject.employee), actor_user: admin, revision_number: 1,
        corrected_clocked_in_at: in_at.utc, corrected_clocked_out_at: out_at.utc, corrected_clock_in_work_date: date,
        corrected_clock_out_work_date: out_at.in_time_zone(guam).to_date, corrected_workweek_started_on: date - date.wday,
        timezone: "Pacific/Guam", corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: (out_at - in_at).to_i,
        reason: "Moved", action_key: "move-#{SecureRandom.hex(4)}", request_fingerprint: SecureRandom.hex(64)[0, 64], recorded_at: Time.current
      )
    end
  end

  # An approval that covers the session's current evidence.
  def approve!(shift, number: 1)
    in_company do
      snapshot = Timekeeping::ShiftReview.new.effective_review_snapshot_for_shift(company: company, shift: shift, now: Time.current.floor(6))
      TimekeepingShiftReviewDecision.create!(
        company: company, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id, shift: shift, module_switch: activation,
        review_group_id: group_id(shift.clock_subject.employee), actor_user: admin, decision_number: number, review_status: "approved",
        compensable_worked_seconds: shift.worked_seconds, reason: "Checked", action_key: "approve-#{SecureRandom.hex(4)}",
        request_fingerprint: SecureRandom.hex(32), decided_at: Time.current, metadata: { "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint] }
      )
    end
  end

  def clock_rows(payload)
    payload["rows"].select { |row| row["source"] == "clock" }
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

  it "names the firm in the No client note only for the practice company" do
    ana = employee!("Ana")
    note = ->(payload) { payload["flags"].find { |flag| flag["key"] == "client_less" }["note"] }

    expect(note.call(build(group_ids: [ group_id(ana) ]))).to eq("Clock or Log my day time with no client.")

    allow(Timekeeping::PracticeChoices).to receive(:practice_company?).and_call_original
    allow(Timekeeping::PracticeChoices).to receive(:practice_company?).with(company).and_return(true)
    expect(note.call(build(group_ids: [ group_id(ana) ]))).to include("Internal – Cornerstone counts as a client")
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

  describe "clock overlaps" do
    let(:ana) { employee!("Ana") }
    let(:scope_ids) { [ group_id(ana) ] }

    def overlaps(payload)
      clock_rows(payload).to_h { |row| [ row["shift_id"], row["overlap_reasons"] ] }
    end

    it "flags sessions that overlap on the same day, and not sessions that only touch" do
      first = shift!(ana, guam.local(2026, 12, 2, 8), guam.local(2026, 12, 2, 9))
      second = shift!(ana, guam.local(2026, 12, 2, 13), guam.local(2026, 12, 2, 14))
      touching_a = shift!(ana, guam.local(2026, 12, 4, 8), guam.local(2026, 12, 4, 12))
      touching_b = shift!(ana, guam.local(2026, 12, 4, 12), guam.local(2026, 12, 4, 16))
      move_shift!(second, guam.local(2026, 12, 2, 8, 30), guam.local(2026, 12, 2, 12))

      reasons = overlaps(build(group_ids: scope_ids))
      expect(reasons[first.id.to_s]).to eq([ "clock_overlap" ])
      expect(reasons[second.id.to_s]).to eq([ "clock_overlap" ])
      expect(reasons[touching_a.id.to_s]).to eq([])
      expect(reasons[touching_b.id.to_s]).to eq([])
    end

    it "flags an overnight session that overlaps the next day's session" do
      overnight = shift!(ana, guam.local(2026, 12, 2, 22), guam.local(2026, 12, 3, 6))
      morning = shift!(ana, guam.local(2026, 12, 3, 8), guam.local(2026, 12, 3, 12))
      move_shift!(morning, guam.local(2026, 12, 3, 4), guam.local(2026, 12, 3, 12))
      later = shift!(ana, guam.local(2026, 12, 3, 13), guam.local(2026, 12, 3, 17))

      reasons = overlaps(build(group_ids: scope_ids))
      expect(reasons[overnight.id.to_s]).to eq([ "clock_overlap" ])
      expect(reasons[morning.id.to_s]).to eq([ "clock_overlap" ])
      expect(reasons[later.id.to_s]).to eq([])
    end

    it "flags overlap with a session that began the day before the period, without counting its minutes" do
      spill = shift!(ana, guam.local(2026, 11, 30, 22), guam.local(2026, 12, 1, 6))
      early = shift!(ana, guam.local(2026, 12, 1, 8), guam.local(2026, 12, 1, 12))
      move_shift!(early, guam.local(2026, 12, 1, 4), guam.local(2026, 12, 1, 12))
      clear = shift!(ana, guam.local(2026, 12, 3, 8), guam.local(2026, 12, 3, 9))

      payload = build(group_ids: scope_ids)
      expect(overlaps(payload)).to eq(early.id.to_s => [ "clock_overlap" ], clear.id.to_s => [])
      expect(payload.dig("totals", "minutes")).to eq(8 * 60 + 60)
      expect(clock_rows(payload).map { |row| row["shift_id"] }).not_to include(spill.id.to_s)
    end

    it "flags a Log my day on a day an overnight session from the day before runs into, and not one it only reaches at midnight" do
      overnight = shift!(ana, guam.local(2026, 12, 2, 22), guam.local(2026, 12, 3, 6))
      ends_at_midnight = shift!(ana, guam.local(2026, 12, 4, 20), guam.local(2026, 12, 5, 0))
      touched_log = day_log!(ana, Date.new(2026, 12, 3), [ 30 ])
      clear_log = day_log!(ana, Date.new(2026, 12, 5), [ 30 ])

      payload = build(group_ids: scope_ids)
      rows = payload["rows"]
      expect(rows.find { |row| row["work_log_id"] == touched_log.id.to_s }["overlap_reasons"]).to eq([ "day_log_and_clock" ])
      expect(rows.find { |row| row["shift_id"] == overnight.id.to_s }["overlap_reasons"]).to eq([ "day_log_and_clock" ])
      expect(rows.find { |row| row["work_log_id"] == clear_log.id.to_s }["overlap_reasons"]).to eq([])
      expect(rows.find { |row| row["shift_id"] == ends_at_midnight.id.to_s }["overlap_reasons"]).to eq([])
    end

    it "changes the fingerprint when only a session's clock times change" do
      session = shift!(ana, guam.local(2026, 12, 2, 8), guam.local(2026, 12, 2, 10))
      before = build(group_ids: scope_ids)["fingerprint"]
      move_shift!(session, guam.local(2026, 12, 2, 9), guam.local(2026, 12, 2, 11))
      expect(build(group_ids: scope_ids)["fingerprint"]).not_to eq(before)
    end

    it "counts a person with only an open session in the people total" do
      in_company do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id)
        TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation, status: "working", entry_source: "phone",
          clocked_in_at: guam.local(2026, 12, 2, 8).utc, clock_in_work_date: Date.new(2026, 12, 2), workweek_started_on: Date.new(2026, 11, 29),
          timezone: "Pacific/Guam"
        )
      end
      payload = build(group_ids: scope_ids)
      expect(payload["people"].map { |row| row["key"] }).to eq([ "employee:#{ana.id}" ])
      expect(payload.dig("totals", "people_count")).to eq(1)
    end
  end

  it "reads decided sessions in a fixed number of queries however many there are, and keeps a current approval until the evidence changes" do
    ana = employee!("Ana")
    ben = employee!("Ben")
    ids = [ group_id(ana), group_id(ben) ]
    mornings = [ ana, ben ].flat_map { |worker| [ 2, 3 ].map { |day| shift!(worker, guam.local(2026, 12, day, 8), guam.local(2026, 12, day, 12)) } }
    afternoons = [ ana, ben ].flat_map { |worker| [ 2, 3 ].map { |day| shift!(worker, guam.local(2026, 12, day, 13), guam.local(2026, 12, day, 17)) } }
    count_queries = lambda do
      count = 0
      callback = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:sql].start_with?("SET ", "RESET ", "SAVEPOINT", "RELEASE") }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { build(group_ids: ids) }
      count
    end

    mornings.each { |shift| approve!(shift) }
    baseline = count_queries.call
    expect(clock_rows(build(group_ids: ids)).map { |row| row["status"] }.tally).to eq("approved" => 4, "pending" => 4)

    afternoons.each { |shift| approve!(shift) }
    expect(clock_rows(build(group_ids: ids)).map { |row| row["status"] }.uniq).to eq([ "approved" ])
    expect(count_queries.call).to eq(baseline)

    # An ordinary session later the same week changes nothing the approvals were made on.
    shift!(ana, guam.local(2026, 12, 5, 8), guam.local(2026, 12, 5, 9))
    by_shift = clock_rows(build(group_ids: ids)).to_h { |row| [ row["shift_id"], row["status"] ] }
    expect(by_shift[mornings.first.id.to_s]).to eq("approved")

    # An evening session the same day pushes it past the 8-hour line, so that day's approvals wait again.
    shift!(ana, guam.local(2026, 12, 2, 18), guam.local(2026, 12, 2, 19))
    by_shift = clock_rows(build(group_ids: ids)).to_h { |row| [ row["shift_id"], row["status"] ] }
    expect(by_shift[mornings.first.id.to_s]).to eq("pending")
    expect(by_shift[mornings[2].id.to_s]).to eq("approved")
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

    it "neutralizes formulas hidden behind no-break spaces and zero-width characters" do
      hidden = [ "\u00A0=1+1", "\u200B+SUM(A1)", "\u200C-2", "\u200D@x", "\uFEFF=cmd", " \u200B\u00A0=1" ]
      expect(hidden.map { |value| described_class.text(value) }).to eq(hidden.map { |value| "'#{value}" })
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

  describe Timekeeping::HoursReport::Pdf do
    it "keeps a timesheet file name inside the database limit however long the person's name is" do
      payload = { "period" => { "start_date" => "2026-12-01", "end_date" => "2026-12-07" }, "person" => { "name" => "Maria de la Concepción #{'Ñ' * 300} Cruz" } }
      name = described_class.new(payload, kind: "timesheet_pdf", reference: "HR-T").filename
      expect(name.length).to be <= 200
      expect(name).to start_with("timesheet-maria-de-la-concepcion").and end_with("-2026-12-01-to-2026-12-07.pdf")
    end
  end

  it "lets the browser read the saved export's checksum and reference headers" do
    expect(PayrollCors::EXPOSED_HEADERS).to include("X-Content-SHA256", "X-Export-Reference")
  end
end
