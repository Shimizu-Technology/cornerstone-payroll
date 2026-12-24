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
    report.reload.update!(status: "signed")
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
    # Signing is CP-1.7; the guard allows ready -> signed so this spec can stand in for it.
    report.reload.update!(status: "signed")
    expect { described_class.revise!(report: report, reason: " ", actor: admin) }.to raise_error(CertifiedPayroll::Setup::Invalid, /Say why/)

    revision = described_class.revise!(report: report, reason: "Corrected classification label", actor: admin)
    expect(revision).to have_attributes(payroll_sequence_number: 1, revision_number: 1, status: "draft", supersedes_report_id: report.id,
      revision_reason: "Corrected classification label", snapshot_sha256: report.snapshot_sha256)
    expect(report.reload.status).to eq("superseded")
    expect(CertifiedPayrollReport.live.where(project_id: project.id).pluck(:id)).to eq([ revision.id ])
    expect(revision.label).to eq("#1 (Revision 1)")
  end

  it "refuses a week whose paycheck has a supplemental correction until CP-1.8b" do
    run = covered_run!(week1)
    item = PayrollItem.find_by!(pay_period: run, employee: worker)
    supplemental_run = weekly_run!(company, week1.iso8601, (week1 + 6).iso8601, "2026-06-26", run_purpose: "bonus")
    create(:payroll_item, company: company, pay_period: supplemental_run, employee: worker, correction_for_payroll_item_id: item.id)
    expect { build!(week1) }.to raise_error(CertifiedPayroll::ReportBuilder::NotReady, /supplemental correction/)
  end

  it "maps a paycheck that spans two workweeks to each week's report, with the paycheck's full All Work figures on both" do
    # GovGuam 5 GCA § 5801 work needn't be paid weekly (CALCULATION_DESIGN.md §7.12), so one paycheck can cover two workweeks.
    guam, layer = certified_project!(company, admin, code: "PROJ-G", regime_key: "govguam_5gca_5801")
    wd = certified_wd!(layer, admin, number: "2015-5693", modification: "27", effective_on: Date.new(2026, 1, 1))
    certified_rate!(wd, j2.fetch(:laborer), admin, basic: "11.45")
    certified_rate!(wd, j2.fetch(:carpenter), admin, basic: "17.48", fringe: "1.25")
    run = weekly_run!(company, "2026-06-07", "2026-06-20", "2026-06-26")
    certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, guam, j2.fetch(:laborer) ], [ "2026-06-15", 8, guam, j2.fetch(:carpenter) ] ])
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
    item = PayrollItem.find_by!(pay_period: run, employee: worker)

    first = described_class.build!(project: guam, week_starting_on: week1, actor: admin).calculation_snapshot
    second = described_class.build!(project: guam.reload, week_starting_on: week2, actor: admin).calculation_snapshot
    expect(first.fetch("rows").map { |row| row.fetch("classification_code") }).to eq([ "LAB" ])
    expect(second.fetch("rows").map { |row| row.fetch("classification_code") }).to eq([ "CARP" ])
    [ first, second ].each do |snapshot|
      expect(snapshot.dig("workers", 0, "all_work", "gross")).to eq(format("%.2f", item.gross_pay))
      expect(snapshot.dig("workers", 0, "all_work", "paycheck_covers")).to eq([ { "start_date" => "2026-06-07", "end_date" => "2026-06-20",
                                                                                  "pay_date" => "2026-06-26" } ])
    end
  end

  it "refuses every write once the switch is off" do
    covered_run!(week1)
    close_certified_switch!(company, admin)
    expect { build!(week1) }.to raise_error(ModuleSwitch::Off)
  end
end
