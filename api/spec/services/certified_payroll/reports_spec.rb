# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.5: numbering in week order, No
# Work and Final reports, draft rebuilds, ready and reopen, revisions, and a
# paycheck that spans two workweeks. Synthetic data only.
RSpec.describe CertifiedPayroll::Reports do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:worker) { joaquin!(company) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:week1) { Date.new(2026, 6, 7) }
  let(:week2) { Date.new(2026, 6, 14) }
  let(:week3) { Date.new(2026, 6, 21) }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) { example.run } }

  before { open_certified_switch!(company, admin) }

  def covered_run!(start, hours: 8, days: 1..4, commit: true, classification: j2.fetch(:carpenter))
    run = weekly_run!(company, start.iso8601, (start + 6).iso8601, (start + 12).iso8601)
    certified_entries!(run, worker, admin, days.map { |offset| [ (start + offset).iso8601, hours, project, classification ] })
    certified_calculate!(run, worker)
    commit ? certified_commit!(run, admin) : run
  end

  def build!(week, **options)
    described_class.build!(project: project.reload, week_starting_on: week.iso8601, actor: admin, **options)
  end

  def states
    described_class.weeks(project.reload).to_h { |week| [ week.week_starting_on, week.state ] }
  end

  it "numbers reports from the project's next number, in week order" do
    project.update!(next_payroll_sequence_number: 41)
    covered_run!(week1)
    covered_run!(week2)

    expect { build!(week2) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Report the week of June 7, 2026 first/)
    first = build!(week1)
    second = build!(week2)
    expect([ first.payroll_sequence_number, second.payroll_sequence_number ]).to eq([ 41, 42 ])
    expect(project.reload.next_payroll_sequence_number).to eq(43)
    expect { build!(week1) }.to raise_error(CertifiedPayroll::Setup::Conflict, /already covers this week/)
    expect(AuditLog.where(action: "certified_payroll_report#create").count).to eq(2)
  end

  it "refuses a far-future week at once, before taking any lock" do
    scans = week_scans do
      expect { build!(Date.new(9999, 12, 26)) }.to raise_error(CertifiedPayroll::Setup::Invalid, /hasn't started yet, and it has no certified work/)
    end
    expect(scans).to be < week_scan_budget
    expect(CertifiedPayrollReport.count).to eq(0)
  end

  describe "a far-future week with certified work" do
    # An uncommitted entry is enough to make the week known (covered_weeks), so build! lets it past the plausibility check.
    def far_work!(date)
      far = date - date.wday
      run = weekly_run!(company, far.iso8601, (far + 6).iso8601, (far + 11).iso8601)
      certified_entries!(run, worker, admin, [ [ (far + 1).iso8601, 8, project, j2.fetch(:carpenter) ] ])
      far
    end

    {
      "no start date" => [ {}, [ CertifiedPayroll::ReportBuilder::NotReady, /Commit the .* payroll first/ ] ],
      "a future start" => [ { starts_on: Date.new(2027, 1, 3) },
        [ CertifiedPayroll::Setup::Conflict, /The week of January 3, 2027 comes first and hasn't ended yet/ ] ],
      "a completion in the past" => [ { starts_on: Date.new(2026, 6, 7), prime_contract_completed_on: Date.new(2026, 6, 27) },
        [ CertifiedPayroll::Setup::Conflict, /Report the week of June 7, 2026 first/ ] ]
    }.each do |setting, (attrs, (error, message))|
      { "500 years ahead" => Date.new(2526, 6, 1), "in 9999" => Date.new(9999, 6, 1) }.each do |label, date|
        it "lists and refuses a week #{label} at once, with #{setting}" do
          project.update!({ requires_no_work_reports: true, starts_on: nil, prime_contract_completed_on: nil }.merge(attrs))
          far = far_work!(date)

          scans = week_scans do
            weeks = described_class.weeks(project.reload)
            expect(weeks.find { |week| week.week_starting_on == far }.state).to eq("waiting")
            expect { build!(far) }.to raise_error(error, message)
          end
          expect(scans).to be < week_scan_budget
        end
      end
    end

    # A run in a year without verified IRS tables can't be committed (PayPeriod#verified_tax_year_for_finalization),
    # so the far week's builder is stubbed as committed work: Reports.weeks then finds it "ready" and reaches the
    # earlier-unended wait and its bounded scan, which is what this times.
    def far_committed!(far)
      allow(CertifiedPayroll::ReportBuilder).to receive(:new).and_wrap_original do |original, **options|
        original.call(**options).tap do |builder|
          next unless options[:week_starting_on].to_s == far.iso8601

          allow(builder).to receive_messages(pending_runs: [], work?: true, correction_problem: nil)
        end
      end
      far_work!(far)
    end

    {
      "no start date" => [ {}, "ready" ],
      "a future start" => [ { starts_on: Date.new(2027, 1, 3) }, "waiting_on_earlier" ],
      "a completion in the past" => [ { starts_on: Date.new(2026, 6, 7), prime_contract_completed_on: Date.new(2026, 6, 27) }, "ready" ]
    }.each do |setting, (attrs, state)|
      { "500 years ahead" => Date.new(2526, 6, 1), "in 9999" => Date.new(9999, 6, 1) }.each do |label, date|
        it "lists a committed week #{label} at once, with #{setting}" do
          project.update!({ requires_no_work_reports: true, starts_on: nil, prime_contract_completed_on: nil }.merge(attrs))
          far = far_committed!(date - date.wday)

          weeks = nil
          expect(week_scans { weeks = described_class.weeks(project.reload) }).to be < week_scan_budget
          expect(weeks.find { |week| week.week_starting_on == far }.state).to eq(state)
        end
      end
    end

    it "lists the weeks a setup change makes late at once, with a live report years ahead" do
      far = Date.new(2526, 6, 7) - Date.new(2526, 6, 7).wday
      project.update!(requires_no_work_reports: true, starts_on: far, prime_contract_completed_on: nil)
      travel_to(Time.find_zone("Pacific/Guam").local(far.year, far.month, far.day) + 8.days)
      expect(build!(far).payroll_sequence_number).to eq(1)
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00"))

      scans = week_scans do
        CertifiedPayroll::Setup.update_project!(project: project.reload, actor: admin, attrs: { starts_on: Date.new(2026, 6, 7) })
      end
      expect(scans).to be < week_scan_budget
      audit = AuditLog.where(action: "certified_payroll_project#update").order(:id).last
      # Compared as of Guam today + 14 (July 15, 2026), not the 2526 report's week: only weeks ended by then are listed.
      expect(audit.metadata["late_report_weeks"]).to eq(%w[2026-06-07 2026-06-14 2026-06-21 2026-06-28 2026-07-05])
    end
  end

  it "won't let staff lower the next number to one a report already uses" do
    covered_run!(week1)
    build!(week1)
    expect do
      CertifiedPayroll::Setup.update_project!(project: project, actor: admin, attrs: { next_payroll_sequence_number: 1 })
    end.to raise_error(CertifiedPayroll::Setup::Invalid, /next report number must be 2 or more/)
  end

  it "waits for every payroll with hours on the project that week to be committed" do
    covered_run!(week1, commit: false)
    expect(states.fetch(week1)).to eq("waiting")
    expect { build!(week1) }.to raise_error(CertifiedPayroll::ReportBuilder::NotReady, /Commit the June 7, 2026 to June 13, 2026 payroll first/)
  end

  it "asks for No Work reports for idle weeks only when the project files them, and only once the week is closed" do
    covered_run!(week1)
    covered_run!(week3)
    expect(states.keys).to eq([ week1, week3 ])

    project.update!(requires_no_work_reports: true)
    expect(states).to include(week1 => "ready", week2 => "no_work_needed", week3 => "ready")
    build!(week1)
    expect { build!(week3) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Report the week of June 14, 2026 first/)

    open_run = weekly_run!(company, week2.iso8601, (week2 + 6).iso8601, (week2 + 12).iso8601)
    expect(states.fetch(week2)).to eq("waiting")
    expect { build!(week2) }.to raise_error(CertifiedPayroll::Setup::Conflict, /isn't committed yet, so it can't be reported as No Work/)
    open_run.destroy!

    no_work = build!(week2)
    expect(no_work).to have_attributes(payroll_sequence_number: 2, no_work_performed: true, pay_period_id: nil, source_pay_period_ids: [])
    expect(no_work.calculation_snapshot.fetch("rows")).to eq([])
    expect(build!(week3).payroll_sequence_number).to eq(3)
  end

  it "never numbers a No Work report for a project that skips idle weeks" do
    covered_run!(week1)
    covered_run!(week3)
    build!(week1)
    expect { build!(week2) }.to raise_error(CertifiedPayroll::Setup::Conflict, /doesn't file No Work reports/)
    expect(project.reload.next_payroll_sequence_number).to eq(2)
    expect(build!(week3).payroll_sequence_number).to eq(2)
  end

  it "keeps No Work reports within the project's dates, including a last partial week and work before the start date" do
    # Work began before starts_on, and the prime contract completed on a Tuesday.
    covered_run!(week1)
    project.update!(requires_no_work_reports: true, starts_on: week3, contractor_role: "prime", prime_contract_completed_on: week3 + 2)
    expect(states).to eq(week1 => "ready", week2 => "no_work_needed", week3 => "no_work_needed")

    expect { build!(week1 - 7) }.to raise_error(CertifiedPayroll::Setup::Conflict, /outside PROJ-A's dates/)
    build!(week1)
    build!(week2)
    expect(build!(week3)).to have_attributes(payroll_sequence_number: 3, no_work_performed: true)
    expect { build!(week3 + 7) }.to raise_error(CertifiedPayroll::Setup::Conflict, /outside PROJ-A's dates/)
    expect(project.reload.next_payroll_sequence_number).to eq(4)
  end

  it "uses the Guam date to decide a week has ended, not UTC" do
    project.update!(requires_no_work_reports: true, starts_on: week2)
    # Guam is UTC+10: 13:59:59 UTC on June 20 is 23:59:59 ChST, still the week's last day; 15:00 UTC is 01:00 ChST on June 21.
    # Inside the example-wide travel_to block, so these move the clock without blocks.
    travel_to(Time.utc(2026, 6, 20, 13, 59, 59))
    expect(states).to eq({})
    expect { build!(week2) }.to raise_error(CertifiedPayroll::Setup::Conflict, /hasn't ended yet/)
    travel_to(Time.utc(2026, 6, 20, 15, 0))
    expect(states).to eq(week2 => "no_work_needed")
    expect(build!(week2)).to have_attributes(payroll_sequence_number: 1, no_work_performed: true)
  end

  it "drops a week whose only paycheck was reversed on a committed run, without blocking later weeks" do
    run = covered_run!(week1)
    covered_run!(week2)
    ReversePaycheckService.call(payroll_item: PayrollItem.find_by!(pay_period: run, employee: worker), actor: admin, reason: "Paid in error")
    expect(states).to eq(week2 => "ready")
    expect(build!(week2).payroll_sequence_number).to eq(1)

    # For a project that files No Work reports, the reversed week isn't a known week of work; later idle weeks are.
    project.update!(requires_no_work_reports: true)
    expect(states).to eq(week2 => "reported", week3 => "no_work_needed")
  end

  it "won't mark a No Work report ready while a payroll that overlaps its week is open" do
    project.update!(requires_no_work_reports: true, starts_on: week1)
    report = build!(week1)
    open_run = weekly_run!(company, week1.iso8601, (week1 + 6).iso8601, (week1 + 12).iso8601)
    expect { described_class.mark_ready!(report: report, actor: admin) }.to raise_error(CertifiedPayroll::Setup::Conflict, /isn't committed yet/)
    open_run.destroy!
    expect(described_class.mark_ready!(report: report.reload, actor: admin).status).to eq("ready_for_signature")
  end

  it "won't revise a report into No Work while a payroll that overlaps its week is open" do
    run = covered_run!(week1)
    report = build!(week1)
    described_class.mark_ready!(report: report, actor: admin)
    sign_report_directly!(report, admin)
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: run.reload, actor: admin,
      reason: "Synthetic void", acknowledge_later_runs: true)
    open_run = weekly_run!(company, week1.iso8601, (week1 + 6).iso8601, (week1 + 13).iso8601)
    expect { described_class.revise!(report: report.reload, reason: "Payroll voided", actor: admin) }
      .to raise_error(CertifiedPayroll::Setup::Conflict, /isn't committed yet/)
    expect(report.reload.status).to eq("signed")
    open_run.destroy!
    expect(described_class.revise!(report: report.reload, reason: "Payroll voided", actor: admin)).to have_attributes(no_work_performed: true, revision_number: 1)
  end

  it "reports overtime on its own rate column" do
    covered_run!(week1, hours: 10, days: 1..5)
    row = build!(week1).calculation_snapshot.fetch("rows").sole
    expect(row).to include("st_hours" => "40.0000", "ot_hours" => "10.0000")
    expect(BigDecimal(row.fetch("ot_rate"))).to eq(BigDecimal(row.fetch("basic_rate")) + BigDecimal(row.fetch("ot_premium_rate")))
    expect(BigDecimal(row.fetch("ot_premium_amount"))).to be_positive
  end

  it "refuses a No Work report for a week that hasn't ended" do
    project.update!(requires_no_work_reports: true, starts_on: Date.new(2026, 6, 28))
    # An idle week appears only once it has ended.
    expect(states).to eq({})
    expect { build!(Date.new(2026, 6, 28)) }.to raise_error(CertifiedPayroll::Setup::Conflict, /hasn't ended yet/)
  end

  it "keeps the Final box on the project's last report and closes the project to later weeks" do
    covered_run!(week1)
    covered_run!(week2)
    first = build!(week1)
    second = build!(week2)
    expect { described_class.set_final!(report: first, final_report: true, actor: admin) }
      .to raise_error(CertifiedPayroll::Setup::Conflict, /covers a later week/)
    described_class.set_final!(report: second, final_report: true, actor: admin)
    covered_run!(week3)
    expect(states.fetch(week3)).to eq("not_ready")
    expect { build!(week3) }.to raise_error(CertifiedPayroll::Setup::Conflict, /is this project's Final report/)
  end

  it "refuses a week that doesn't start on the company workweek's first day" do
    expect { build!(Date.new(2026, 6, 8)) }.to raise_error(CertifiedPayroll::Setup::Invalid, /isn't the first day of this company's workweek/)
  end

  it "rebuilds a draft after the week's payroll is voided, and keeps a ready report frozen until reopened" do
    run = covered_run!(week1)
    report = build!(week1)
    described_class.mark_ready!(report: report, actor: admin)
    expect { described_class.rebuild!(report: report, actor: admin) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Reopen it first/)

    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: run.reload, actor: admin,
      reason: "Synthetic void", acknowledge_later_runs: true)
    expect(described_class.freshness(report.reload)).to eq(stale: true)

    described_class.reopen!(report: report, actor: admin)
    rebuilt = described_class.rebuild!(report: report.reload, actor: admin)
    expect(rebuilt).to have_attributes(no_work_performed: true, pay_period_id: nil, payroll_sequence_number: 1, revision_number: 0)
    expect(described_class.freshness(rebuilt)).to eq(stale: false)
    expect(AuditLog.where(action: "certified_payroll_report#rebuild").count).to eq(1)
  end

  it "won't mark a stale draft ready" do
    run = covered_run!(week1)
    report = build!(week1)
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: run.reload, actor: admin,
      reason: "Synthetic void", acknowledge_later_runs: true)
    expect { described_class.mark_ready!(report: report, actor: admin) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Rebuild it/)
  end

  it "revises a signed report as a new revision with a reason, keeping the old one readable" do
    covered_run!(week1)
    report = build!(week1)
    described_class.mark_ready!(report: report, actor: admin)
    expect { described_class.revise!(report: report, reason: "Fix", actor: admin) }
      .to raise_error(CertifiedPayroll::Setup::Conflict, /Only a signed or submitted report is revised/)
    sign_report_directly!(report, admin)
    expect { described_class.revise!(report: report, reason: " ", actor: admin) }.to raise_error(CertifiedPayroll::Setup::Invalid, /Say why/)
    # Nothing about the pay changed, so it isn't a pay correction (CP-1.8b).
    expect { described_class.revise!(report: report, reason: "Fix", actor: admin) }
      .to raise_error(CertifiedPayroll::Setup::Conflict, /Pay on this report, and the paychecks behind it, haven't changed/)

    revision = described_class.revise!(report: report, reason: "Corrected classification label", kind: "non_money", actor: admin)
    expect(revision).to have_attributes(payroll_sequence_number: 1, revision_number: 1, status: "draft", supersedes_report_id: report.id,
      revision_reason: "Corrected classification label")
    expect(revision.calculation_snapshot.dig("tie_out", "money_sha256")).to eq(report.calculation_snapshot.dig("tie_out", "money_sha256"))
    expect(revision.calculation_snapshot["notes"]).to eq([ "Revised report: revision 1 of payroll #1 replaces revision 0. " \
      "Labels or the statement were corrected; amounts are unchanged." ])
    expect(report.reload.status).to eq("superseded")
    expect(CertifiedPayrollReport.live.where(project_id: project.id).pluck(:id)).to eq([ revision.id ])
    expect(revision.label).to eq("#1 (Revision 1)")
  end

  it "reports a week with a supplemental correction late, once a later week is reported, from the corrected pay" do
    # Week 1's payroll is still open when week 2 is reported (a waiting week never holds a later one back),
    # so once it is committed and corrected, it can only be reported late.
    run = covered_run!(week1, commit: false)
    covered_run!(week2)
    expect(states.fetch(week1)).to eq("waiting")
    expect(build!(week2)).to have_attributes(payroll_sequence_number: 1, late_after_report_id: nil)
    # Week 2's commit moved the year-to-date figures week 1 was calculated on.
    certified_calculate!(run, worker)
    certified_commit!(run, admin)

    IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 25 },
      pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)
    expect(states.fetch(week1)).to eq("ready")
    late = build!(week1)
    expect(late).to have_attributes(payroll_sequence_number: 2, late_after_report_id: CertifiedPayrollReport.find_by!(payroll_sequence_number: 1).id)
    expect(late.calculation_snapshot["notes"]).to eq([ "Late report for the week of June 7, 2026, submitted after report #1." ])
    items = PayrollItem.where(employee: worker).where("pay_period_id = ? OR correction_for_payroll_item_id IS NOT NULL", run.id)
    expect(late.calculation_snapshot.dig("workers", 0, "all_work", "gross")).to eq(format("%.2f", items.sum(:gross_pay)))
  end

  # CP-1.8b: a reported week whose committed paychecks moved since it was built says so, from one batch for the page.
  describe "correction notices" do
    def queries
      count = 0
      callback = ->(*, payload) { count += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name]) }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      count
    end

    it "names paychecks committed after a report was built, a No Work week's included, in four queries however many reports" do
      covered_run!(week1)
      covered_run!(week3)
      project.update!(requires_no_work_reports: true)
      reports = [ build!(week1), build!(week2), build!(week3) ]
      expect(reports.second).to have_attributes(no_work_performed: true)
      expect(described_class.correction_notices(reports)).to eq({})

      # Certified hours land on the No Work week, and a second worker is paid for week 1 on a separate run.
      covered_run!(week2)
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      run = weekly_run!(company, week1.iso8601, (week1 + 6).iso8601, (week1 + 13).iso8601)
      certified_entries!(run, other, admin, [ [ (week1 + 1).iso8601, 8, project, j2.fetch(:carpenter) ] ])
      certified_calculate!(run, other)
      certified_commit!(run, admin)

      reports = reports.map(&:reload)
      notices = described_class.correction_notices(reports)
      expect(notices).to eq(
        reports.first.id => "Paychecks were committed for this week that the report doesn't show. Rebuild it from payroll.",
        reports.second.id => "Certified hours were committed for this week after this No Work report was built. Rebuild it from payroll."
      )
      expect(described_class.weeks(project.reload).to_h { |week| [ week.week_starting_on, week.message ] })
        .to include(week1 => notices[reports.first.id], week2 => notices[reports.second.id], week3 => nil)

      one = queries { described_class.correction_notices([ reports.first ]) }
      all = queries { described_class.correction_notices(reports) }
      expect(one).to eq(all)
      expect(all).to be <= 4
    end
  end

  # CP-1.8b lifts blocked_correction for every shape the correction services write. The two left are shapes they never
  # write, so the week stays blocked for support, and it never holds a later week back.
  describe "the correction shapes a report still can't show" do
    it "blocks a week whose certified hours are on a supplemental paycheck, and still reports the next week" do
      run1 = covered_run!(week1)
      covered_run!(week2)
      week3_run = covered_run!(week3)
      PayrollItem.find_by!(pay_period: run1, employee: worker)
        .update_columns(correction_for_payroll_item_id: PayrollItem.find_by!(pay_period: week3_run, employee: worker).id)

      expect(states.fetch(week1)).to eq("blocked_correction")
      expect(described_class.weeks(project.reload).find { |week| week.week_starting_on == week1 }.message)
        .to match(/certified hours this week are on a supplemental correction paycheck/)
      expect { build!(week1) }.to raise_error(/supplemental correction paycheck/)
      expect(states.fetch(week2)).to eq("ready")
      expect(build!(week2)).to have_attributes(payroll_sequence_number: 1, late_after_report_id: nil)
    end

    it "blocks a week with a supplemental that belongs to another worker, and still reports the next week" do
      run1 = covered_run!(week1)
      covered_run!(week2)
      supplemental, = IssueCorrectivePaycheckService.issue!(original_pay_period: run1.reload, employee: worker, corrected_inputs: { bonus: 25 },
        pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      supplemental.payroll_items.sole.update_columns(employee_id: other.id)

      expect(states.fetch(week1)).to eq("blocked_correction")
      expect(described_class.weeks(project.reload).find { |week| week.week_starting_on == week1 }.message)
        .to match(/belongs to another worker/)
      expect(states.fetch(week2)).to eq("ready")
      expect(build!(week2)).to have_attributes(payroll_sequence_number: 1, late_after_report_id: nil)
    end
  end

  describe "a change of workweek start day" do
    def workweeks!(*rows)
      CompanyWorkweek.where(company: company).delete_all
      base = { company: company, starts_at_minutes: 0, source: CompanyWorkweek::SOURCES.first, confirmation_status: "needs_confirmation",
        timezone: "Pacific/Guam" }
      rows.each { |row| CompanyWorkweek.create!(base.merge(row)) }
    end

    def monday_run!(start)
      run = weekly_run!(company, start.iso8601, (start + 6).iso8601, (start + 11).iso8601)
      certified_entries!(run, worker, admin, (1..4).map { |offset| [ (start + offset).iso8601, 8, project, j2.fetch(:carpenter) ] })
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
    end

    let(:monday1) { Date.new(2026, 6, 8) }
    let(:monday2) { Date.new(2026, 6, 15) }
    let(:monday3) { Date.new(2026, 6, 22) }

    it "reports either side of a change effective on a Sunday (the old start day), with the transition week as a No Work report" do
      # Sunday weeks through Saturday June 13, Monday weeks from Sunday June 14: June 14 is a one-day week keyed Monday June 8.
      workweeks!({ starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 13) },
        { starts_on_weekday: 1, effective_on: Date.new(2026, 6, 14) })
      project.update!(requires_no_work_reports: true, starts_on: week1)
      covered_run!(week1)
      monday_run!(monday3)

      expect(states).to eq(week1 => "ready", monday1 => "no_work_needed", monday2 => "no_work_needed", monday3 => "ready")
      expect { build!(Date.new(2026, 6, 9)) }.to raise_error(CertifiedPayroll::Setup::Invalid, /isn't the first day/)
      expect(build!(week1)).to have_attributes(payroll_sequence_number: 1, no_work_performed: false)
      transition = build!(monday1)
      expect(transition).to have_attributes(payroll_sequence_number: 2, no_work_performed: true, week_ending_on: Date.new(2026, 6, 14))
      expect(build!(monday2)).to have_attributes(payroll_sequence_number: 3, no_work_performed: true)
      after = build!(monday3)
      expect(after).to have_attributes(payroll_sequence_number: 4, no_work_performed: false)
      expect(after.calculation_snapshot.fetch("rows").sole.fetch("st_hours")).to eq("32.0000")
      expect(states.values.uniq).to eq([ "reported" ])
    end

    it "handles Monday weeks that a schedule change makes effective on a Tuesday" do
      # Sunday weeks through Monday June 8, Monday weeks from Tuesday June 9: June 7-8 keep week June 7, June 9-14 are week June 8.
      workweeks!({ starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 8) },
        { starts_on_weekday: 1, effective_on: Date.new(2026, 6, 9) })
      project.update!(requires_no_work_reports: true, starts_on: week1)
      monday_run!(monday3)

      expect(states).to eq(week1 => "no_work_needed", monday1 => "no_work_needed", monday2 => "no_work_needed", monday3 => "ready")
      expect([ week1, monday1, monday2, monday3 ].map { |week| build!(week).payroll_sequence_number }).to eq([ 1, 2, 3, 4 ])
      expect(CertifiedPayrollReport.where(project_id: project.id).order(:payroll_sequence_number).pluck(:no_work_performed))
        .to eq([ true, true, true, false ])
    end

    it "orders weeks by the dates they hold when a change moves the start day earlier" do
      # Monday weeks through Tuesday June 9, Sunday weeks from Wednesday June 10: week June 8 holds June 8-9, and
      # week June 7 holds June 10-13, so June 8 comes first even though its key is later.
      workweeks!({ starts_on_weekday: 1, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 9) },
        { starts_on_weekday: 0, effective_on: Date.new(2026, 6, 10) })
      project.update!(requires_no_work_reports: true, starts_on: monday1)
      covered_run!(week3)

      expect(described_class.weeks(project.reload).map { |week| [ week.week_starting_on, week.state ] })
        .to eq([ [ monday1, "no_work_needed" ], [ week1, "no_work_needed" ], [ week2, "no_work_needed" ], [ week3, "ready" ] ])
      expect { build!(week1) }.to raise_error(CertifiedPayroll::Setup::Conflict, /Report the week of June 8, 2026 first/)
      expect([ monday1, week1, week2, week3 ].map { |week| build!(week).payroll_sequence_number }).to eq([ 1, 2, 3, 4 ])
      expect(CertifiedPayrollReport.where(project_id: project.id).order(:payroll_sequence_number).pluck(:no_work_performed))
        .to eq([ true, true, true, false ])
      expect(states.values.uniq).to eq([ "reported" ])
    end

    it "asks for no week after completion when a change effective the next Sunday leaves a week holding only later dates" do
      # Sunday weeks through Saturday June 13, Monday weeks from Sunday June 14, contract complete June 13: week June 8
      # holds only June 14, after completion.
      workweeks!({ starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 13) },
        { starts_on_weekday: 1, effective_on: Date.new(2026, 6, 14) })
      project.update!(requires_no_work_reports: true, starts_on: week1, prime_contract_completed_on: Date.new(2026, 6, 13))
      covered_run!(week1)

      expect(states).to eq(week1 => "ready")
      build!(week1)
      expect { build!(monday1) }.to raise_error(CertifiedPayroll::Setup::Conflict, /outside/)
    end

    it "asks for no week after completion when a change effective on a Tuesday starts a week after the last day" do
      # Sunday weeks through Monday June 8, Monday weeks from Tuesday June 9, contract complete June 8: week June 8
      # holds June 9-14, all after completion.
      workweeks!({ starts_on_weekday: 0, effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 6, 8) },
        { starts_on_weekday: 1, effective_on: Date.new(2026, 6, 9) })
      project.update!(requires_no_work_reports: true, starts_on: week1, prime_contract_completed_on: Date.new(2026, 6, 8))

      expect(states).to eq(week1 => "no_work_needed")
      build!(week1)
      expect { build!(monday1) }.to raise_error(CertifiedPayroll::Setup::Conflict, /outside/)
    end
  end

  describe "project setup changes after a later week is reported" do
    def update!(attrs)
      CertifiedPayroll::Setup.update_project!(project: project.reload, actor: admin, attrs: attrs)
    end

    def last_update_audit
      AuditLog.where(action: "certified_payroll_project#update").order(:id).last
    end

    it "turns on No Work reports, and the earlier idle week becomes a late report numbered after #2" do
      covered_run!(week1)
      covered_run!(week3)
      build!(week1)
      second = build!(week3)
      expect(update!(requires_no_work_reports: true).requires_no_work_reports).to be(true)
      expect(last_update_audit.metadata).to include("late_report_weeks" => [ "2026-06-14" ])

      late = build!(week2)
      expect(late).to have_attributes(payroll_sequence_number: 3, late_after_report_id: second.id, no_work_performed: true)
      expect(late.calculation_snapshot.fetch("notes")).to eq([ "Late report for the week of June 14, 2026, submitted after report #2." ])
      expect(states.values.uniq).to eq([ "reported" ])
    end

    it "never builds a late report as the Final report" do
      covered_run!(week2)
      build!(week2)
      covered_run!(week1)
      expect { build!(week1, final_report: true) }
        .to raise_error(CertifiedPayroll::Setup::Conflict, "Report #1 covers a later week, so this one can't be the Final report.")
      expect(build!(week1)).to have_attributes(payroll_sequence_number: 2, final_report: false, late_after_report_id: be_present)
    end

    it "moves the start earlier into unreported weeks as late reports, and records no late weeks for other changes" do
      project.update!(requires_no_work_reports: true, starts_on: week2)
      covered_run!(week2)
      first = build!(week2)
      update!(starts_on: week1)
      expect(last_update_audit.metadata).to include("late_report_weeks" => [ "2026-06-07" ])
      expect(build!(week1)).to have_attributes(payroll_sequence_number: 2, late_after_report_id: first.id)

      update!(prime_contract_completed_on: week3 + 3)
      expect(last_update_audit.metadata).not_to have_key("late_report_weeks")
    end

    it "counts a revealed week that hasn't ended yet (Gemini, 151c88b)" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-06-12 09:00"))
      project.update!(requires_no_work_reports: true, starts_on: week2)
      covered_run!(week2)
      build!(week2)
      update!(starts_on: week1)
      expect(last_update_audit.metadata).to include("late_report_weeks" => [ "2026-06-07" ])
    end
  end

  it "refuses every write once the switch is off" do
    covered_run!(week1)
    close_certified_switch!(company, admin)
    expect { build!(week1) }.to raise_error(ModuleSwitch::Off)
  end
end
