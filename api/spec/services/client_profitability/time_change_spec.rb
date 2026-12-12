# frozen_string_literal: true

require "rails_helper"

# p2.07: profitability across the move from Tax's hours to Payroll's own time.
RSpec.describe ClientProfitability::Report, "across the time change" do
  include PracticeChoicesHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:practice) { demo_company_for(organization, "p207-practice") }
  let(:acme) { create(:company, organization: organization, name: "Acme Bakery") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: practice) }
  let(:mark) { create(:employee, company: practice, first_name: "Mark", last_name: "Santos") }
  let(:benjo) { create(:employee, company: practice, first_name: "Benjo", last_name: "Cruz") }
  let(:nina) { create(:employee, company: practice, first_name: "Nina", last_name: "Flores") } # no Tax identity
  let(:import) do
    WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 11, 1), range_end: Date.new(2026, 12, 31),
                           status: "succeeded", finished_at: Time.current)
  end
  let(:settings) { ClientProfitabilitySetting.for(organization) }

  def tax_hours(tax_user_id, hours, work_date:, client_id: 2, approval_state: "approved", period_type: nil, period_start: nil, period_label: nil)
    WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: tax_user_id, email: "user#{tax_user_id}@example.com",
                        work_date: work_date, tax_client_id: client_id, client_name: client_id ? "Alpha Co" : "Unassigned", unassigned: client_id.nil?,
                        category: "Bookkeeping", hours: hours, approval_state: approval_state, period_type: period_type,
                        period_start: period_start, period_label: period_label)
  end

  # A Log my day submission as p2.03 stores it: the log, its first revision
  # and one line per entry.
  def day_log(employee, work_date:, lines:, approved: false)
    TenantScope.with_company(practice.id) do
      subject = TimekeepingClockSubject.find_or_create_by!(company: practice, employee: employee)
      total = lines.sum { |line| line[:minutes] }
      log = TimekeepingWorkLog.create!(company: practice, clock_subject: subject, employee: employee, kind: "day_log", work_date: work_date,
                                       created_by_user: admin, total_minutes: total, review_status: approved ? "approved" : "pending",
                                       reviewed_by_user: approved ? admin : nil, reviewed_at: approved ? Time.current : nil)
      revision = TimekeepingWorkLogRevision.create!(company: practice, work_log: log, revision_number: 1, author_user: admin, author_kind: "worker",
                                                    total_minutes: total, action_key: "log-#{SecureRandom.hex(6)}", request_fingerprint: SecureRandom.hex(32))
      lines.each.with_index(1) do |line, position|
        client = line[:client] && practice_choice(practice, "client", line[:client])
        TimekeepingWorkLine.create!(company: practice, work_log: log, revision: revision, position: position, minutes: line[:minutes],
                                    work_date: work_date, client_choice: client, client_name_snapshot: client&.name, client_source_id: client&.source_id,
                                    internal_client: client&.internal || false, catalog_revision: client && "rev-1",
                                    period_type: line[:period_type], period_start: line[:period_start])
      end
      log
    end
  end


  def guam
    Time.find_zone!("Pacific/Guam")
  end

  def review_group
    @review_group ||= TenantScope.with_company(practice.id) do
      TimekeepingReviewGroup.create!(company: practice, name: "Practice", status: "active", created_by_user: admin)
    end
  end

  def activation
    CompanyModuleSwitch.open.find_by!(company_id: practice.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
  end

  # A completed phone-clock session of `minutes` starting at 09:00 Guam on
  # work_date, optionally clocked in under a practice client.
  def clock_shift(employee, work_date, minutes:, client: nil)
    TenantScope.with_company(practice.id) do
      subject = TimekeepingClockSubject.find_or_create_by!(company: practice, employee: employee)
      started = guam.local(work_date.year, work_date.month, work_date.day, 9, 0).utc
      shift = TimekeepingShift.create!(company: practice, clock_subject: subject, module_switch: activation, status: "completed",
                                       entry_source: "manual_recovery", clocked_in_at: started, clocked_out_at: started + minutes.minutes,
                                       clock_in_work_date: work_date, clock_out_work_date: work_date, workweek_started_on: work_date - work_date.wday,
                                       timezone: "Pacific/Guam", worked_seconds: minutes * 60)
      if client
        punch = TimekeepingPunch.create!(company: practice, clock_subject: subject, employee: employee, shift: shift, module_switch: activation,
                                         actor_user: admin, punch_type: "clock_in", capture_channel: "manual_recovery", occurred_at: started,
                                         work_date: work_date, workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
                                         client_action_key: "punch-#{SecureRandom.hex(4)}")
        choice = practice_choice(practice, "client", client)
        TimekeepingWorkAttribution.create!(company: practice, clock_subject: subject, employee: employee, shift: shift, punch: punch,
                                           client_choice: choice, client_name_snapshot: choice.name, internal_client: choice.internal || false,
                                           client_source_id: choice.source_id, catalog_revision: "rev-1", recorded_at: started, work_date: work_date)
      end
      shift
    end
  end

  # The worker's split of a session across clients (a shift_split work log).
  def split_shift(shift, lines)
    TenantScope.with_company(practice.id) do
      total = lines.sum { |line| line[:minutes] }
      log = TimekeepingWorkLog.create!(company: practice, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id,
                                       kind: "shift_split", shift: shift, work_date: shift.clock_in_work_date, created_by_user: admin,
                                       total_minutes: total, review_status: "not_required")
      revision = TimekeepingWorkLogRevision.create!(company: practice, work_log: log, revision_number: 1, author_user: admin, author_kind: "worker",
                                                    total_minutes: total, action_key: "split-#{SecureRandom.hex(6)}", request_fingerprint: SecureRandom.hex(32))
      lines.each.with_index(1) do |line, position|
        client = practice_choice(practice, "client", line[:client])
        TimekeepingWorkLine.create!(company: practice, work_log: log, revision: revision, position: position, minutes: line[:minutes],
                                    work_date: shift.clock_in_work_date, client_choice: client, client_name_snapshot: client.name,
                                    client_source_id: client.source_id, internal_client: client.internal || false, catalog_revision: "rev-1")
      end
      log
    end
  end

  def decide_shift(shift, status)
    TenantScope.with_company(practice.id) do
      prior = shift.review_decisions.order(:decision_number).last
      correction = shift.corrections.order(:revision_number).last
      TimekeepingShiftReviewDecision.create!(
        company: practice, clock_subject: shift.clock_subject, shift: shift, module_switch: activation, review_group: review_group,
        actor_user: admin, decision_number: (prior&.decision_number || 0) + 1, supersedes_decision: prior, shift_correction: correction,
        target_source_revision: correction&.revision_number || 0, review_status: status, compensable_worked_seconds: shift.worked_seconds,
        reason: "Checked", action_key: "decide-#{SecureRandom.hex(4)}", request_fingerprint: "a" * 64, decided_at: Time.current
      )
    end
  end

  # A manager's clock correction, setting the session's worked time.
  def correct_shift(shift, minutes:)
    TenantScope.with_company(practice.id) do
      prior = shift.corrections.order(:revision_number).last
      TimekeepingShiftCorrection.create!(
        company: practice, clock_subject: shift.clock_subject, shift: shift, module_switch: activation, review_group: review_group,
        actor_user: admin, revision_number: (prior&.revision_number || 0) + 1, supersedes_correction: prior,
        corrected_clocked_in_at: shift.clocked_in_at, corrected_clocked_out_at: shift.clocked_in_at + minutes.minutes,
        corrected_clock_in_work_date: shift.clock_in_work_date, corrected_clock_out_work_date: shift.clock_in_work_date,
        corrected_workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam", corrected_worked_seconds: minutes * 60,
        reason: "Left early", action_key: "correct-#{SecureRandom.hex(4)}", request_fingerprint: "b" * 64, recorded_at: Time.current
      )
    end
  end

  def unresolved_items(result)
    result.dig(:time_sources, :unresolved, :items).map { |item| item.slice(:reason, :name, :source, :hours) }
  end

  def switch_date!(effective_on, subject_kind: "company", tax_user_id: nil, user_id: nil)
    ClientProfitability::SwitchDates.new(organization: organization, actor: admin, settings: settings.reload)
                                    .set!(subject_kind: subject_kind, effective_on: effective_on, reason: "Moving to the Payroll clock",
                                          tax_user_id: tax_user_id, user_id: user_id)
  end

  def report(from: "2026-12", through: "2026-12", **options)
    TenantScope.as_system(reason: "Profitability spec") do
      described_class.new(organization: organization, settings: settings.reload, period: ClientProfitability::Period.parse(from, through),
                          **options).call
    end
  end

  def line(result, name)
    (result[:clients] + result[:unassigned] + [ result[:overhead] ].compact).find { |entry| entry[:name] == name }
  end

  before do
    FinanceBook.default_for!(organization)
    refresh_practice_choices!(practice)
    WorkHourClientLink.create!(organization: organization, tax_client_id: 2, disposition: "company", company: acme)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 12, disposition: "employee", employee: mark)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 13, disposition: "employee", employee: benjo)
  end

  context "before the practice company uses Payroll's own time" do
    it "is exactly the report it was: no new keys, the same lines and totals" do
      allow(ModuleSwitch).to receive(:on?).and_call_original
      allow(ModuleSwitch).to receive(:on?).with(practice, Timekeeping::PhoneClock::SWITCH_KEY).and_return(false)
      tax_hours(12, 3, work_date: Date.new(2026, 12, 2))
      tax_hours(13, 1, work_date: Date.new(2026, 12, 2), client_id: nil)

      result = report
      expect(result).not_to have_key(:time_sources)
      expect(result[:coverage]).not_to have_key(:months)
      expect(result[:totals]).not_to have_key(:unresolved_hours)
      expect(result[:clients].first).not_to have_key(:service_periods)
      expect(result[:clients].first[:people].first).not_to have_key(:person_key)
      expect(result[:unassigned].map { |entry| entry.slice(:kind, :name, :hours) }).to eq([ { kind: "no_client", name: "No client chosen in Tax", hours: "1.00" } ])
      expect(result[:totals]).to include(hours: "4.00", pending_hours: "0.00")
    end
  end

  context "with switch dates" do
    before do
      tax_hours(12, 3, work_date: Date.new(2026, 12, 2), period_type: "month", period_start: Date.new(2026, 11, 1), period_label: "November 2026")
      tax_hours(12, 5, work_date: Date.new(2026, 12, 9)) # after Mark's switch: Payroll time counts instead
      tax_hours(13, 4, work_date: Date.new(2026, 12, 9)) # Benjo hasn't moved: same day, still counts
      tax_hours(13, 1, work_date: Date.new(2026, 12, 10), approval_state: "pending")

      day_log(mark, work_date: Date.new(2026, 12, 3), lines: [ { minutes: 120, client: 2 } ]) # before his switch: not counted
      day_log(mark, work_date: Date.new(2026, 12, 9), approved: true,
                    lines: [ { minutes: 90, client: 2, period_type: "quarter", period_start: Date.new(2026, 10, 1) }, { minutes: 30, client: 1 } ])
      day_log(mark, work_date: Date.new(2026, 12, 10), lines: [ { minutes: 60, client: nil } ]) # pending, no client
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)
    end

    it "counts each person and day from one source and lists the rest as unresolved" do
      result = report

      expect(line(result, "Acme Bakery")).to include(hours: "8.50", pending_hours: "1.00") # Tax 3 + Tax 4 (Benjo) + Payroll 1.5
      expect(result[:overhead]).to include(hours: "0.50")
      expect(line(result, "No client chosen")).to include(hours: "0.00", pending_hours: "1.00")
      expect(result[:totals]).to include(hours: "9.00", pending_hours: "2.00", unresolved_hours: "7.00")

      sources = result.dig(:time_sources, :sources).to_h { |source| [ source[:source], source.slice(:hours, :pending_hours) ] }
      expect(sources).to eq("legacy" => { hours: "7.00", pending_hours: "1.00" }, "native" => { hours: "2.00", pending_hours: "1.00" },
                            "time_only" => { hours: "0.00", pending_hours: "0.00" })

      unresolved = result.dig(:time_sources, :unresolved, :items).map { |item| item.slice(:reason, :name, :source, :hours, :from, :through) }
      expect(unresolved).to eq([
        { reason: "tax_after_switch", name: "Mark Santos", source: "legacy", hours: "5.00", from: "2026-12-09", through: "2026-12-09" },
        { reason: "payroll_before_switch", name: "Mark Santos", source: "native", hours: "2.00", from: "2026-12-03", through: "2026-12-03" }
      ])
    end

    it "pools a person's Tax and Payroll hours and costs them once" do
      mark_on_acme = line(report, "Acme Bakery")[:people].find { |person| person[:name] == "Mark Santos" }
      expect(mark_on_acme).to include(tax_user_id: 12, person_key: "12", hours: "4.50")
      expect(mark_on_acme[:sources]).to eq([ { source: "legacy", hours: "3.00", pending_hours: "0.00" },
                                             { source: "native", hours: "1.50", pending_hours: "0.00" } ])
    end

    it "keeps each line's service periods from Tax and Payroll" do
      expect(line(report, "Acme Bakery")[:service_periods]).to eq([
        { period_type: "quarter", period_start: "2026-10-01", label: "Q4 2026", hours: "1.50", pending_hours: "0.00" },
        { period_type: "month", period_start: "2026-11-01", label: "November 2026", hours: "3.00", pending_hours: "0.00" },
        { period_type: nil, period_start: nil, label: "No service period", hours: "4.00", pending_hours: "1.00" }
      ])
    end

    it "classifies months as confirmed Tax, changing over or Payroll time" do
      switch_date!(Date.new(2027, 1, 1))
      WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 11, 1), range_end: Date.new(2026, 12, 31),
                             status: "succeeded", finished_at: Time.current)
      result = report(from: "2026-11", through: "2027-01")

      expect(result.dig(:coverage, :months).map { |month| month.slice(:month, :classification) }).to eq([
        { month: "2026-11", classification: "confirmed_legacy" },
        { month: "2026-12", classification: "transition" },
        { month: "2027-01", classification: "native" }
      ])
      expect(result.dig(:coverage, :missing_months)).to eq([])
    end

    it "costs Payroll-only staff from their own pay, and time-only contributors at no cost" do
      period = create(:pay_period, :committed, company: practice, start_date: Date.new(2026, 11, 20), end_date: Date.new(2026, 12, 4),
                                               pay_date: Date.new(2026, 12, 10))
      create(:payroll_item, company: practice, employee: nina, pay_period: period, gross_pay: 1000, employer_social_security_tax: 62,
                            employer_medicare_tax: 14.5)
      contributor = create(:user, role: :org_admin, organization: organization, company: practice, name: "Dafne Shimizu")
      TenantScope.with_company(practice.id) do
        grant = TimekeepingTimeOnlyGrant.create!(company: practice, user: contributor, grant_reason: "Owner", granted_by_user: admin,
                                                 granted_at: Time.current)
        TimekeepingTimeOnlyEntry.create!(company: practice, grant: grant, user: contributor, work_date: Date.new(2026, 12, 11), minutes: 150,
                                         description: "Client review", action_key: "to-1", request_fingerprint: SecureRandom.hex(32),
                                         submitted_at: Time.current)
      end
      day_log(nina, work_date: Date.new(2026, 12, 11), approved: true, lines: [ { minutes: 240, client: 2 } ])
      switch_date!(Date.new(2026, 12, 1))

      result = report
      nina_row = result[:staff].find { |person| person[:name] == "Nina Flores" }
      expect(nina_row).to include(status: "employee", hours: "4.00", cost: "1076.50", tax_user_ids: [])
      expect(line(result, "Acme Bakery")[:people].find { |person| person[:name] == "Nina Flores" })
        .to include(tax_user_id: nil, person_key: "employee:#{nina.id}", linked: true, cost: "1076.50")
      expect(line(result, "Time-only contributions (no client)")).to include(kind: "time_only", hours: "2.50", cost: "0.00")
      expect(result[:staff].find { |person| person[:name] == "Dafne Shimizu" }).to include(status: "time_only", cost: nil, hours: "2.50")
      expect(result.dig(:time_sources, :sources).find { |source| source[:source] == "time_only" }).to include(hours: "2.50")
      expect(result[:unallocated_costs]).to eq([])
    end

    it "uses the latest revision of a corrected work log and says so" do
      log = TimekeepingWorkLog.find_by!(employee_id: mark.id, work_date: Date.new(2026, 12, 9))
      TenantScope.with_company(practice.id) do
        revision = TimekeepingWorkLogRevision.create!(company: practice, work_log: log, revision_number: 2, author_user: admin, author_kind: "reviewer",
                                                      reason: "Split was wrong", total_minutes: 180, action_key: "fix-1", request_fingerprint: SecureRandom.hex(32))
        alpha = practice_choice(practice, "client", 2)
        TimekeepingWorkLine.create!(company: practice, work_log: log, revision: revision, position: 1, minutes: 180, work_date: log.work_date,
                                    client_choice: alpha, client_name_snapshot: alpha.name, client_source_id: 2, catalog_revision: "rev-1")
        log.update!(current_revision_number: 2, total_minutes: 180, version: log.version + 1)
      end

      result = report
      expect(line(result, "Acme Bakery")).to include(hours: "10.00")
      expect(result[:overhead]).to be_nil
      expect(result.dig(:time_sources, :corrections)).to include(payroll_count: 1)
      expect(result.dig(:time_sources, :corrections, :payroll).first).to include(work_log_id: log.id, revision_number: 2)
    end
  end


  context "with phone-clock sessions" do
    before { switch_date!(Date.new(2026, 12, 1)) }

    it "keeps a denied clock session out of every total and lists it as not counted" do
      approved = clock_shift(mark, Date.new(2026, 12, 9), minutes: 60)
      split_shift(approved, [ { minutes: 60, client: 2 } ])
      decide_shift(approved, "approved")
      denied = clock_shift(mark, Date.new(2026, 12, 10), minutes: 120)
      split_shift(denied, [ { minutes: 120, client: 2 } ])
      decide_shift(denied, "denied")
      needs_correction = clock_shift(mark, Date.new(2026, 12, 11), minutes: 30)
      split_shift(needs_correction, [ { minutes: 30, client: 2 } ])
      decide_shift(needs_correction, "needs_correction")

      result = report
      expect(line(result, "Acme Bakery")).to include(hours: "1.00", pending_hours: "0.00")
      expect(result[:totals]).to include(hours: "1.00", unresolved_hours: "2.50")
      expect(unresolved_items(result)).to eq([ { reason: "review_not_approved", name: "Mark Santos", source: "native", hours: "2.50" } ])
    end

    it "counts an approval as pending again once a correction changed the session, and never costs it" do
      shift = clock_shift(mark, Date.new(2026, 12, 9), minutes: 180)
      split_shift(shift, [ { minutes: 180, client: 2 } ])
      decide_shift(shift, "approved")
      expect(line(report, "Acme Bakery")).to include(hours: "3.00", pending_hours: "0.00")

      correct_shift(shift, minutes: 180) # same worked time, but the approval was of the session before it
      result = report
      expect(line(result, "Acme Bakery")).to include(hours: "0.00", pending_hours: "3.00")
      expect(result[:totals]).to include(hours: "0.00", pending_hours: "3.00")
      expect(report(cost_pending: true)[:totals]).to include(hours: "3.00", pending_hours: "3.00")
    end

    it "falls back to pending, not denied, once a denied session has been corrected" do
      shift = clock_shift(mark, Date.new(2026, 12, 9), minutes: 60)
      split_shift(shift, [ { minutes: 60, client: 2 } ])
      decide_shift(shift, "denied")
      expect(unresolved_items(report)).to eq([ { reason: "review_not_approved", name: "Mark Santos", source: "native", hours: "1.00" } ])

      correct_shift(shift, minutes: 60)
      result = report
      expect(line(result, "Acme Bakery")).to include(hours: "0.00", pending_hours: "1.00")
      expect(result.dig(:time_sources, :unresolved, :items)).to eq([])
    end

    it "follows the latest decision when it covers the latest correction" do
      shift = clock_shift(mark, Date.new(2026, 12, 9), minutes: 60)
      split_shift(shift, [ { minutes: 60, client: 2 } ])
      decide_shift(shift, "denied")
      correct_shift(shift, minutes: 60)
      decide_shift(shift, "approved")

      expect(line(report, "Acme Bakery")).to include(hours: "1.00", pending_hours: "0.00")
    end

    it "counts a completed clock session that was never split under its clock-in client" do
      shift = clock_shift(mark, Date.new(2026, 12, 9), minutes: 90, client: 2)
      decide_shift(shift, "approved")
      pending = clock_shift(mark, Date.new(2026, 12, 10), minutes: 30, client: 2)
      expect(pending).to be_present

      result = report
      expect(line(result, "Acme Bakery")).to include(hours: "1.50", pending_hours: "0.50")
      expect(result.dig(:time_sources, :sources).find { |source| source[:source] == "native" }).to include(hours: "1.50", pending_hours: "0.50")
    end

    it "lists a never-split session with no client under No client chosen, and follows a correction to its length" do
      shift = clock_shift(mark, Date.new(2026, 12, 9), minutes: 120)
      correct_shift(shift, minutes: 90)
      decide_shift(shift, "approved")

      result = report
      expect(line(result, "No client chosen")).to include(hours: "1.50", pending_hours: "0.00")
      expect(result[:totals]).to include(hours: "1.50")
    end

    it "treats a split whose session was later corrected to another length as unresolved, never the stale split" do
      shift = clock_shift(mark, Date.new(2026, 12, 9), minutes: 120)
      split_shift(shift, [ { minutes: 120, client: 2 } ])
      decide_shift(shift, "approved")
      correct_shift(shift, minutes: 90)
      decide_shift(shift, "approved")

      result = report
      expect(result[:clients]).to eq([])
      expect(result[:totals]).to include(hours: "0.00", unresolved_hours: "1.50")
      expect(unresolved_items(result)).to eq([ { reason: "split_total_changed", name: "Mark Santos", source: "native", hours: "1.50" } ])
    end

    it "notices clock sessions alone: Payroll's own time is in use even with the Phone clock off" do
      allow(ModuleSwitch).to receive(:on?).and_call_original
      allow(ModuleSwitch).to receive(:on?).with(practice, Timekeeping::PhoneClock::SWITCH_KEY).and_return(false)
      TimekeepingTimeAuthorityBoundary.update_all(status: "retired", retired_at: Time.current, retired_by_user_id: admin.id, retire_reason: "Undo")
      expect(ClientProfitability::TimeAuthority.new(practice)).not_to be_active

      clock_shift(mark, Date.new(2026, 12, 9), minutes: 60)
      authority = ClientProfitability::TimeAuthority.new(practice)
      expect(authority).to be_active
      expect(authority).to be_native_time
    end

    it "traces corrections only for work that counted, with who made them and why" do
      counted = clock_shift(mark, Date.new(2026, 12, 9), minutes: 60)
      split_shift(counted, [ { minutes: 60, client: 2 } ])
      correct_shift(counted, minutes: 60)
      decide_shift(counted, "approved")
      excluded = clock_shift(mark, Date.new(2026, 12, 10), minutes: 60)
      split_shift(excluded, [ { minutes: 60, client: 2 } ])
      correct_shift(excluded, minutes: 60)
      decide_shift(excluded, "denied")

      trace = report.dig(:time_sources, :corrections)
      expect(trace[:payroll_count]).to eq(1)
      expect(trace[:payroll].first).to include(kind: "clock_session", shift_id: counted.id, revision_number: 1, work_date: "2026-12-09",
                                               reason: "Left early", name: "Mark Santos", actor: admin.name.presence || admin.email)
    end
  end

  context "when an employee has more than one Tax user" do
    before do
      WorkHourStaffLink.create!(organization: organization, tax_user_id: 14, disposition: "employee", employee: mark)
      tax_hours(12, 2, work_date: Date.new(2026, 12, 10))
      tax_hours(14, 3, work_date: Date.new(2026, 12, 10))
    end

    it "keeps counting Tax hours until every one of their identities has switched" do
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)
      day_log(mark, work_date: Date.new(2026, 12, 10), approved: true, lines: [ { minutes: 60, client: 2 } ])

      result = report
      # Identity 14 hasn't switched, so Mark is still on Tax and his Payroll hour waits.
      expect(line(result, "Acme Bakery")).to include(hours: "5.00")
      expect(unresolved_items(result)).to eq([ { reason: "payroll_before_switch", name: "Mark Santos", source: "native", hours: "1.00" } ])

      switch_date!(Date.new(2026, 12, 12), subject_kind: "tax_user", tax_user_id: 14)
      authority = ClientProfitability::TimeAuthority.new(practice)
      expect([ authority.date_for_tax_user(12), authority.date_for_tax_user(14) ]).to all(eq(Date.new(2026, 12, 12)))
      expect(line(report, "Acme Bakery")).to include(hours: "5.00")
    end

    it "hands over on one day: Tax rows and Payroll time never both drop out" do
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)
      switch_date!(Date.new(2026, 12, 12), subject_kind: "tax_user", tax_user_id: 14)
      day_log(mark, work_date: Date.new(2026, 12, 11), approved: true, lines: [ { minutes: 60, client: 2 } ])
      day_log(mark, work_date: Date.new(2026, 12, 12), approved: true, lines: [ { minutes: 30, client: 2 } ])

      result = report
      expect(line(result, "Acme Bakery")).to include(hours: "5.50") # Tax 2 + 3 on Dec 10, Payroll 0.5 from Dec 12
      expect(unresolved_items(result)).to eq([ { reason: "payroll_before_switch", name: "Mark Santos", source: "native", hours: "1.00" } ])
    end
  end

  describe "month coverage across the change" do
    before { travel_to(guam.local(2026, 12, 20, 9, 0)) }

    def succeeded_import(first, last, reconciliation: {})
      WorkHourImport.create!(organization: organization, range_start: first, range_end: last, status: "succeeded", finished_at: Time.current,
                             reconciliation: reconciliation)
    end

    it "flags a month changing over whose Tax part was never refreshed" do
      switch_date!(Date.new(2026, 12, 15))
      succeeded_import(Date.new(2026, 12, 1), Date.new(2026, 12, 5))

      coverage = report[:coverage]
      expect(coverage[:months].map { |month| month.slice(:month, :classification) }).to eq([ { month: "2026-12", classification: "transition" } ])
      expect(coverage[:missing_months]).to eq([ "2026-12" ])
    end

    it "does not flag a changing month once Tax's feed covers every date before the switch" do
      switch_date!(Date.new(2026, 12, 15))
      succeeded_import(Date.new(2026, 12, 1), Date.new(2026, 12, 14))

      expect(report[:coverage][:missing_months]).to eq([])
    end

    it "needs the whole month while only some people have switched" do
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)
      succeeded_import(Date.new(2026, 12, 1), Date.new(2026, 12, 10))

      expect(report[:coverage][:missing_months]).to eq([ "2026-12" ])
    end

    it "does not count dates a refresh held back for a switch date that was later retired" do
      boundary = switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)
      succeeded_import(Date.new(2026, 12, 1), Date.new(2026, 12, 31),
        reconciliation: { "held_after_switch" => [ { "tax_user_id" => 12, "rows" => 3, "hours" => "9.0", "from" => "2026-12-09", "through" => "2026-12-12" } ] })
      expect(report[:coverage][:missing_months]).to eq([])

      ClientProfitability::SwitchDates.new(organization: organization, actor: admin, settings: settings.reload)
                                      .retire!(boundary_id: boundary.id, reason: "Staying on Tax a while longer")
      coverage = report[:coverage]
      expect(coverage[:months].map { |month| month[:classification] }).to eq([ "missing" ])
      expect(coverage[:missing_months]).to eq([ "2026-12" ])
    end

    it "covers those dates again once a later refresh saved them" do
      boundary = switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)
      succeeded_import(Date.new(2026, 12, 1), Date.new(2026, 12, 31),
        reconciliation: { "held_after_switch" => [ { "tax_user_id" => 12, "rows" => 3, "hours" => "9.0", "from" => "2026-12-09", "through" => "2026-12-12" } ] })
      ClientProfitability::SwitchDates.new(organization: organization, actor: admin, settings: settings.reload)
                                      .retire!(boundary_id: boundary.id, reason: "Staying on Tax a while longer")
      succeeded_import(Date.new(2026, 12, 1), Date.new(2026, 12, 31))

      expect(report[:coverage][:missing_months]).to eq([])
    end
  end

  describe "imported Tax staff time beside the feed" do
    let(:history_users) do
      [ { "id" => 12, "role" => "employee", "email" => "mark@example.com" }, { "id" => 13, "role" => "employee", "email" => "benjo@example.com" } ]
    end

    def import_entries!(*entries)
      export_id = "export-#{SecureRandom.hex(3)}"
      manifest, chunks = history_export([ history_chunk(export_id, 0, entries: entries) ], export_id: export_id, users: history_users)
      import_history!(practice, admin, manifest, chunks)
    end

    def history_for(result)
      result.dig(:time_sources, :history, :months).find { |month| month[:month] == "2026-11" }
    end

    it "compares the months, leaving out denied entries, running entries and time that follows a switch date" do
      switch_date!(Date.new(2026, 11, 20))
      tax_hours(12, 2, work_date: Date.new(2026, 11, 2))
      import_entries!(
        history_entry(1, "user_id" => 12, "work_date" => "2026-11-02", "clock_in_at" => "2026-11-02T08:00:00+10:00", "clock_out_at" => "2026-11-02T10:30:00+10:00", "hours" => 2.5),
        history_entry(2, "user_id" => 12, "work_date" => "2026-11-03", "approval_status" => "denied", "hours" => 4,
                         "clock_in_at" => "2026-11-03T08:00:00+10:00", "clock_out_at" => "2026-11-03T12:00:00+10:00"),
        history_entry(3, "user_id" => 12, "work_date" => "2026-11-04", "status" => "open", "hours" => 1,
                         "clock_in_at" => "2026-11-04T08:00:00+10:00", "clock_out_at" => nil),
        history_entry(4, "user_id" => 12, "work_date" => "2026-11-25", "hours" => 3,
                         "clock_in_at" => "2026-11-25T08:00:00+10:00", "clock_out_at" => "2026-11-25T11:00:00+10:00")
      )

      expect(history_for(report(from: "2026-11", through: "2026-11"))).to include(history_hours: "2.50", feed_hours: "2.00", difference: "-0.50")
    end

    it "applies the company-wide switch date to time with no Tax user" do
      switch_date!(Date.new(2026, 11, 20))
      import_entries!(
        history_entry(5, "user_id" => nil, "work_date" => "2026-11-02", "hours" => 1.5, "clock_in_at" => "2026-11-02T08:00:00+10:00",
                         "clock_out_at" => "2026-11-02T09:30:00+10:00"),
        history_entry(6, "user_id" => nil, "work_date" => "2026-11-25", "hours" => 2, "clock_in_at" => "2026-11-25T08:00:00+10:00",
                         "clock_out_at" => "2026-11-25T10:00:00+10:00")
      )

      expect(history_for(report(from: "2026-11", through: "2026-11"))).to include(history_hours: "1.50")
    end

    it "is absent until there are imported entries, even once an import was started" do
      switch_date!(Date.new(2026, 11, 20))
      TenantScope.with_company(practice.id) do
        manifest, = history_export([ history_chunk("empty-export", 0) ], export_id: "empty-export", users: history_users)
        history_importer(practice, admin).start!(manifest: manifest)
      end

      result = report(from: "2026-11", through: "2026-11")
      expect(result[:time_sources]).to include(history: nil)
    end
  end

  describe "a Tax refresh before the cutover" do
    it "keeps replacing everything while only imported staff time exists" do
      TenantScope.with_company(practice.id) do
        manifest, chunks = history_export([ history_chunk("pre-cutover", 0, entries: [ history_entry(1, "user_id" => 12) ]) ], export_id: "pre-cutover",
          users: [ { "id" => 12, "role" => "employee", "email" => "mark@example.com" } ])
        import_history!(practice, admin, manifest, chunks)
      end
      allow(ModuleSwitch).to receive(:on?).and_call_original
      allow(ModuleSwitch).to receive(:on?).with(practice, Timekeeping::PhoneClock::SWITCH_KEY).and_return(false)

      authority = ClientProfitability::TimeAuthority.new(practice)
      expect(authority).to be_active
      expect(authority).not_to be_native_time
    end
  end

  describe "CSV" do
    it "neutralizes formulas behind leading spaces and control characters, and lists what wasn't counted" do
      tax_hours(13, 2, work_date: Date.new(2026, 12, 2))
      tax_hours(14, 1, work_date: Date.new(2026, 12, 2))
      WorkHourRow.where(tax_user_id: 14).update_all(email: " \x01=HYPERLINK(\"http://x\")")
      tax_hours(12, 5, work_date: Date.new(2026, 12, 9))
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)

      rows = CSV.parse(ClientProfitability::CsvExport.new(report).generate)
      person = rows.find { |row| row[0] == "Person" && row[2].to_s.include?("HYPERLINK") }
      expect(person[2]).to start_with("'")
      expect(rows).to include([ "Coverage", "December 2026: Changing over" ])
      expect(rows.find { |row| row[0] == "Not counted" }).to include("Tax hours dated on or after this person's switch to Payroll time", "5.00")
    end

    it "neutralizes formulas hidden behind Unicode spaces, invisible characters and C1 controls" do
      export = ClientProfitability::CsvExport.new({})
      hidden = [ "\u00A0=1+1", "\u200B=HYPERLINK(\"x\")", "\uFEFF+SUM(A1)", "\u2028-2", "\u0085@cmd", "\u007F=1", "\u200E \u00A0=1", "\t=1", "=1" ]
      hidden.each do |value|
        expect(export.send(:text, value)).to start_with("'"), value.inspect
      end
      [ "Mark Santos", "R&D = 2", "1=1", "\u200B", "Zoë", "  " ].each do |value|
        expect(export.send(:text, value)).to eq(value)
      end
    end

    it "keeps every Not counted row as wide as the header" do
      tax_hours(12, 5, work_date: Date.new(2026, 12, 9))
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)

      rows = CSV.parse(ClientProfitability::CsvExport.new(report).generate)
      header = rows.find { |row| row[0] == "Section" }
      not_counted = rows.find { |row| row[0] == "Not counted" }
      expect(not_counted.length).to eq(header.length)
      expect(header.last).to eq("Dates")
      expect(not_counted.last).to eq("2026-12-09 to 2026-12-09")
    end
  end

  context "with the Tax Practice timekeeping master on (p4.05)" do
    let(:beta) { create(:company, organization: organization, name: "Beta Builders") }

    # A Log my day line recorded against a native Tax Practice choice: its
    # client's legacy ID column holds the native ID, stamped as native too.
    def native_day_log(employee, work_date:, native_client_id:, minutes:)
      TenantScope.with_company(practice.id) do
        choice = TimekeepingPracticeChoice.find_or_create_by!(company: practice, source_instance: TaxPracticeNativeMaster::CHOICE_SOURCE,
                                                              kind: "client", source_id: native_client_id) do |row|
          row.name = "Native client #{native_client_id}"
          row.first_seen_revision = row.last_seen_revision = "native-1"
          row.last_synced_at = Time.current
        end
        subject = TimekeepingClockSubject.find_or_create_by!(company: practice, employee: employee)
        log = TimekeepingWorkLog.create!(company: practice, clock_subject: subject, employee: employee, kind: "day_log", work_date: work_date,
                                         created_by_user: admin, total_minutes: minutes, review_status: "approved", reviewed_by_user: admin,
                                         reviewed_at: Time.current)
        revision = TimekeepingWorkLogRevision.create!(company: practice, work_log: log, revision_number: 1, author_user: admin,
                                                      author_kind: "worker", total_minutes: minutes, action_key: "native-#{SecureRandom.hex(6)}",
                                                      request_fingerprint: SecureRandom.hex(32))
        TimekeepingWorkLine.create!(company: practice, work_log: log, revision: revision, position: 1, minutes: minutes, work_date: work_date,
                                    client_choice: choice, client_name_snapshot: choice.name, client_source_id: native_client_id,
                                    native_tax_client_id: native_client_id, catalog_revision: "native-1")
      end
    end

    before do
      # Legacy client 2 (Acme) became native 9002; legacy 9100 is another
      # client entirely, linked to Beta.
      WorkHourClientLink.where(tax_client_id: 2).update_all(native_tax_client_id: 9002)
      WorkHourClientLink.create!(organization: organization, tax_client_id: 9100, disposition: "company", company: beta)
      switch_date!(Date.new(2026, 12, 1))
      day_log(mark, work_date: Date.new(2026, 12, 3), approved: true, lines: [ { minutes: 60, client: 2 } ])
      native_day_log(mark, work_date: Date.new(2026, 12, 4), native_client_id: 9002, minutes: 120)
      native_day_log(benjo, work_date: Date.new(2026, 12, 4), native_client_id: 9100, minutes: 30)
    end

    it "counts native-choice work under the link for its native client, never a legacy link with the same number" do
      native_clock_master_on!(organization)
      result = report

      expect(line(result, "Acme Bakery")[:hours]).to eq("3.00")
      expect(line(result, "Beta Builders")).to be_nil
      unlinked = result[:unassigned].find { |entry| entry[:key] == "native_tax_client:9100" }
      expect(unlinked).to include(kind: "unlinked_client", tax_client_id: nil, native_tax_client_id: 9100, hours: "0.50")
    end

    it "still never reads a native-choice line as a legacy client after the switch is turned back off" do
      native_clock_master_on!(organization)
      native_clock_master_off!(organization, actor: admin)
      result = report

      expect(line(result, "Beta Builders")).to be_nil
      expect(result[:unassigned].find { |entry| entry[:key] == "native_tax_client:9100" }).to include(hours: "0.50")
      expect(result[:unassigned].find { |entry| entry[:key] == "native_tax_client:9002" }).to include(hours: "2.00")
      expect(line(result, "Acme Bakery")[:hours]).to eq("1.00")
    end
  end
end
