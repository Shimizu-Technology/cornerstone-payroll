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

  # Every week holding a project date, in date order (by the first date it holds).
  def required_weeks
    (starts_on..completed_on).group_by { |date| key_for(date) }.sort_by { |key, dates| [ dates.min, key ] }.map(&:first)
  end

  # One certified week of work, entered and committed the day after its run ends.
  def commit_work!(start)
    run = weekly_run!(company, start.iso8601, (start + 6).iso8601, (start + 11).iso8601)
    certified_entries!(run, worker, admin, (1..4).map { |offset| [ (start + offset).iso8601, 8, project, j2.fetch(:carpenter) ] })
    certified_calculate!(run, worker)
    certified_commit!(run, admin)
  end

  def walk!(work_week:)
    project.update!(requires_no_work_reports: true, starts_on: starts_on, prime_contract_completed_on: completed_on)
    (Date.new(2026, 5, 25)..Date.new(2026, 7, 31)).each do |today|
      travel_to(Time.find_zone("Pacific/Guam").parse("#{today.iso8601} 09:00"))
      commit_work!(work_week) if today == work_week + 7

      offered = described_class.weeks(project.reload).select { |week| %w[ready no_work_needed].include?(week.state) }
      offered.each do |week|
        described_class.build!(project: project.reload, week_starting_on: week.week_starting_on.iso8601, actor: admin)
      rescue CertifiedPayroll::Setup::Conflict, CertifiedPayroll::Setup::Invalid, CertifiedPayroll::ReportBuilder::NotReady => error
        raise "On #{today}, the week of #{week.week_starting_on} was offered but refused: #{error.message}"
      end
    end

    reports = CertifiedPayrollReport.where(project_id: project.id).order(:payroll_sequence_number)
    expect(reports.map(&:week_starting_on)).to eq(required_weeks)
    expect(reports.map(&:payroll_sequence_number)).to eq((1..required_weeks.size).to_a)
    expect(reports.find { |report| report.week_starting_on == work_week }).to have_attributes(no_work_performed: false)
    expect(described_class.weeks(project.reload).map(&:state).uniq).to eq([ "reported" ])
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
    # Week June 8 holds June 8-9 and June 12-14; week June 7 holds June 10-11, so it ends first but comes second.
    workweeks!([ 1, Date.new(2026, 1, 1), Date.new(2026, 6, 9) ], [ 0, Date.new(2026, 6, 10), Date.new(2026, 6, 11) ],
      [ 1, Date.new(2026, 6, 12), nil ])
    walk!(work_week: Date.new(2026, 6, 22))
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
