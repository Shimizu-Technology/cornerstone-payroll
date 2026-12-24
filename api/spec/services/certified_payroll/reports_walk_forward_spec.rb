# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.5, workweek changes: walk the
# Guam date forward one day at a time across a change of start day, and each
# day build every week CertifiedPayroll::Reports.weeks offers, in the order it
# offers them. No build may be refused, and at the end every week holding a
# project date has exactly one report, numbered in date order (29 CFR
# 5.5(a)(3)(ii)(A), SPEC §6 item 1). Synthetic data only.
RSpec.describe CertifiedPayroll::Reports do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:worker) { joaquin!(company) }
  let(:j2) { j2_setup!(company, admin) }
  let(:project) { j2.fetch(:project) }
  let(:starts_on) { Date.new(2026, 6, 1) }
  let(:completed_on) { Date.new(2026, 7, 10) }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").parse("2026-05-20 09:00")) { example.run } }

  before { open_certified_switch!(company, admin) }

  def workweeks!(*rows)
    CompanyWorkweek.where(company: company).delete_all
    base = { company: company, starts_at_minutes: 0, source: CompanyWorkweek::SOURCES.first, confirmation_status: "needs_confirmation",
      timezone: "Pacific/Guam" }
    rows.each { |(weekday, from, through)| CompanyWorkweek.create!(base.merge(starts_on_weekday: weekday, effective_on: from, ends_on: through)) }
  end

  # The week key payroll gives a date, worked out here from the rows directly.
  def key_for(date)
    weekday = CompanyWorkweek.for_date(company.id, date)&.starts_on_weekday || 0
    date - ((date.wday - weekday) % 7)
  end

  # The first date payroll gives the week keyed key, from the rows directly.
  def first_date_of(key)
    (key..key + 6).find { |date| key_for(date) == key }
  end

  WALK_END = Date.new(2026, 7, 31)

  def last_date_of(key)
    (key..key + 6).reverse_each.find { |date| key_for(date) == key }
  end

  def sort_key(key)
    [ first_date_of(key), key ]
  end

  # Every week holding a date from from to through (or, with no completion, every week that had ended by the walk's
  # last day), in order of the first date the company week holds.
  def window_weeks(from, through)
    (from..(through || WALK_END - 1)).map { |date| key_for(date) }.uniq.select { |key| last_date_of(key) < WALK_END }
  end

  # One certified week of work: four 8-hour days from the run's second day (or the given dates).
  def commit_work!(start, dates: (1..4).map { |offset| start + offset })
    run = weekly_run!(company, start.iso8601, (start + 6).iso8601, (start + 11).iso8601)
    certified_entries!(run, worker, admin, dates.map { |date| [ date.iso8601, 8, project, j2.fetch(:carpenter) ] })
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
  end

  def setup!(attrs)
    CertifiedPayroll::Setup.update_project!(project: project.reload, actor: admin, attrs: attrs)
  end

  def latest_report
    CertifiedPayrollReport.where(project_id: project.id).live.order(:payroll_sequence_number).last
  end

  def final!(value)
    described_class.set_final!(report: latest_report, final_report: value, actor: admin)
  end

  # Walks the Guam date from May 25 to July 31. work_week (when given) is committed the day after its run ends;
  # events: Guam date => a block run that morning, before the day's builds. Each day it builds every week
  # Reports.weeks offers, in order; any refusal fails the walk. At the end every required week has exactly one live
  # report, numbers run 1..N, and a report is flagged late exactly when it is out of week order.
  def walk!(work_week: nil, worked: [], from: starts_on, through: completed_on, no_work: true, events: {})
    project.update!(requires_no_work_reports: no_work, starts_on: from, prime_contract_completed_on: through)
    (Date.new(2026, 5, 25)..WALK_END).each do |today|
      travel_to(Time.find_zone("Pacific/Guam").parse("#{today.iso8601} 09:00"))
      commit_work!(work_week) if work_week && today == work_week + 7
      events[today]&.call

      offered = described_class.weeks(project.reload).select { |week| %w[ready no_work_needed].include?(week.state) }
      offered.each do |week|
        described_class.build!(project: project.reload, week_starting_on: week.week_starting_on.iso8601, actor: admin)
      rescue CertifiedPayroll::Setup::Conflict, CertifiedPayroll::Setup::Invalid, CertifiedPayroll::ReportBuilder::NotReady => error
        raise "On #{today}, the week of #{week.week_starting_on} was offered but refused: #{error.message}"
      end
    end

    project.reload
    worked = [ work_week, *worked ].compact
    required = (project.requires_no_work_reports ? window_weeks(project.starts_on, project.prime_contract_completed_on) : []) | worked
    reports = CertifiedPayrollReport.where(project_id: project.id).live.order(:payroll_sequence_number).to_a
    expect(reports.map(&:week_starting_on).sort).to eq(required.sort)
    expect(reports.map(&:payroll_sequence_number)).to eq((1..required.size).to_a)
    worked.each { |week| expect(reports.find { |report| report.week_starting_on == week }).to have_attributes(no_work_performed: false) }
    reports.each do |report|
      out_of_order = reports.any? do |other|
        other.payroll_sequence_number < report.payroll_sequence_number && (sort_key(other.week_starting_on) <=> sort_key(report.week_starting_on)) == 1
      end
      expect(report.late_after_report_id.present?).to be(out_of_order), "report ##{report.payroll_sequence_number} (#{report.week_starting_on})"
    end
    expect(described_class.weeks(project).map(&:state).uniq).to eq([ "reported" ])
    reports
  end

  def double_change!
    # Week June 8 holds June 8-9 and June 12-14; week June 7 holds June 10-11, so it ends first but comes second.
    workweeks!([ 1, Date.new(2026, 1, 1), Date.new(2026, 6, 9) ], [ 0, Date.new(2026, 6, 10), Date.new(2026, 6, 11) ],
      [ 1, Date.new(2026, 6, 12), nil ])
  end

  it "walks a change to an earlier start day (Monday weeks through Tuesday, Sunday weeks from Wednesday)" do
    workweeks!([ 1, Date.new(2026, 1, 1), Date.new(2026, 6, 9) ], [ 0, Date.new(2026, 6, 10), nil ])
    walk!(work_week: Date.new(2026, 6, 21))
  end

  it "walks a change to a later start day effective on the old start day (Sunday weeks, then Monday from a Sunday)" do
    workweeks!([ 0, Date.new(2026, 1, 1), Date.new(2026, 6, 13) ], [ 1, Date.new(2026, 6, 14), nil ])
    walk!(work_week: Date.new(2026, 6, 22))
  end

  it "walks a change to a later start day effective mid-week (Monday weeks from a Tuesday)" do
    workweeks!([ 0, Date.new(2026, 1, 1), Date.new(2026, 6, 8) ], [ 1, Date.new(2026, 6, 9), nil ])
    walk!(work_week: Date.new(2026, 6, 22))
  end

  it "walks two changes three days apart (Monday, then Sunday for two days, then Monday), whose weeks interleave" do
    double_change!
    walk!(work_week: Date.new(2026, 6, 22))
  end

  it "walks a double change with the project starting in its inner week" do
    double_change!
    walk!(work_week: Date.new(2026, 6, 22), from: Date.new(2026, 6, 10))
  end

  it "walks a double change with the project completing in its inner week" do
    double_change!
    walk!(work_week: Date.new(2026, 6, 1), through: Date.new(2026, 6, 11))
  end

  it "walks a backward change with the project completing inside the first transition week" do
    workweeks!([ 1, Date.new(2026, 1, 1), Date.new(2026, 6, 9) ], [ 0, Date.new(2026, 6, 10), nil ])
    walk!(work_week: Date.new(2026, 5, 25), from: Date.new(2026, 5, 25), through: Date.new(2026, 6, 9))
  end

  it "walks a backward change with the project starting inside the second transition week" do
    workweeks!([ 1, Date.new(2026, 1, 1), Date.new(2026, 6, 9) ], [ 0, Date.new(2026, 6, 10), nil ])
    walk!(work_week: Date.new(2026, 6, 21), from: Date.new(2026, 6, 12))
  end

  it "walks a double change with the Final box set on the latest report and cleared again mid-walk" do
    double_change!
    walk!(work_week: Date.new(2026, 6, 22), events: {
      Date.new(2026, 6, 13) => -> { final!(true) },
      Date.new(2026, 6, 16) => -> { final!(false) },
      Date.new(2026, 6, 24) => -> { final!(true) },
      Date.new(2026, 6, 25) => -> { final!(false) }
    })
  end

  it "walks setup changes mid-walk: No Work turned on, an earlier start (whose weeks report late), the completion extended" do
    double_change!
    walk!(work_week: Date.new(2026, 6, 22), through: Date.new(2026, 6, 30), no_work: false, events: {
      Date.new(2026, 6, 12) => -> { setup!(requires_no_work_reports: true) },
      Date.new(2026, 7, 1) => -> { setup!(starts_on: Date.new(2026, 5, 18)) },
      Date.new(2026, 7, 3) => -> { setup!(prime_contract_completed_on: Date.new(2026, 7, 10)) }
    })
  end

  it "reports an interleaved week revealed before the Final report as a late report (Gemini, 5397ffa)" do
    double_change!
    project.update!(requires_no_work_reports: true, starts_on: Date.new(2026, 6, 10), prime_contract_completed_on: Date.new(2026, 6, 11))
    # June 12: week June 7 (June 10-11) has ended. Week June 8 comes first and hasn't, but it holds no project date, so
    # June 7 doesn't wait for it.
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-06-12 09:00"))
    expect(described_class.weeks(project.reload).map { |week| [ week.week_starting_on, week.state ] })
      .to eq([ [ Date.new(2026, 6, 7), "no_work_needed" ] ])
    first = described_class.build!(project: project.reload, week_starting_on: "2026-06-07", actor: admin, final_report: true)

    # Clearing the completion date puts June 12-14 in the project: week June 8, which comes before #1, now needs a report.
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-06-20 09:00"))
    setup!(prime_contract_completed_on: nil)
    expect(described_class.weeks(project.reload).find { |week| week.week_starting_on == Date.new(2026, 6, 8) }.state).to eq("no_work_needed")
    late = described_class.build!(project: project.reload, week_starting_on: "2026-06-08", actor: admin)
    expect(late).to have_attributes(payroll_sequence_number: 2, late_after_report_id: first.id, no_work_performed: true)
    expect(late.calculation_snapshot.fetch("notes")).to eq([ "Late report for the week of June 8, 2026, submitted after report #1." ])
    expect(described_class.weeks(project.reload).map(&:state).uniq).to eq([ "reported" ])
  end

  describe "Gemini's deadlocks on 151c88b" do
    it "double change: week June 7 reported on June 12, then the completion date cleared" do
      double_change!
      reports = walk!(from: Date.new(2026, 6, 10), through: Date.new(2026, 6, 11),
        events: { Date.new(2026, 6, 13) => -> { setup!(prime_contract_completed_on: nil) } })
      expect(reports.first).to have_attributes(week_starting_on: Date.new(2026, 6, 7), late_after_report_id: nil)
      expect(reports.second).to have_attributes(week_starting_on: Date.new(2026, 6, 8), late_after_report_id: reports.first.id)
    end

    it "standard calendar: week June 14 reported early on June 12, then an earlier start revealed" do
      workweeks!
      reports = walk!(from: Date.new(2026, 6, 14), worked: [ Date.new(2026, 6, 14) ], events: {
        Date.new(2026, 6, 12) => -> { commit_work!(Date.new(2026, 6, 14)) },
        Date.new(2026, 6, 13) => -> { setup!(starts_on: Date.new(2026, 6, 7)) }
      })
      expect(reports.first(2).map { |report| [ report.week_starting_on, report.late_after_report_id ] })
        .to eq([ [ Date.new(2026, 6, 14), nil ], [ Date.new(2026, 6, 7), reports.first.id ] ])
    end

    it "standard calendar: certified work on June 8 committed after week June 14 took #1" do
      workweeks!
      reports = walk!(work_week: Date.new(2026, 6, 14), worked: [ Date.new(2026, 6, 7) ], from: Date.new(2026, 6, 7), no_work: false,
        events: { Date.new(2026, 6, 23) => -> { commit_work!(Date.new(2026, 6, 7), dates: [ Date.new(2026, 6, 8) ]) } })
      expect(reports.map { |report| [ report.week_starting_on, report.payroll_sequence_number, report.late_after_report_id ] })
        .to eq([ [ Date.new(2026, 6, 14), 1, nil ], [ Date.new(2026, 6, 7), 2, reports.first.id ] ])
    end
  end

  it "doesn't hold a transition week for an open payroll that covers none of its dates" do
    workweeks!([ 1, Date.new(2026, 1, 1), Date.new(2026, 6, 9) ], [ 0, Date.new(2026, 6, 10), nil ])
    project.update!(requires_no_work_reports: true, starts_on: Date.new(2026, 6, 8), prime_contract_completed_on: completed_on)
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-06-16 09:00"))
    # An open Sunday-week payroll June 14-20: within June 8's nominal 7 days, but after the June 8-9 it holds.
    weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")

    week = described_class.weeks(project.reload).find { |entry| entry.week_starting_on == Date.new(2026, 6, 8) }
    expect(week.state).to eq("no_work_needed")
    expect(described_class.build!(project: project.reload, week_starting_on: "2026-06-08", actor: admin))
      .to have_attributes(payroll_sequence_number: 1, no_work_performed: true)
  end
end
