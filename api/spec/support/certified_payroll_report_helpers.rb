# frozen_string_literal: true

# CP-1.5 fixtures: a report row written straight to the table (no builder), for
# database guard and RLS specs. Synthetic data only.
module CertifiedPayrollReportHelpers
  def raw_certified_report!(company:, project:, actor:, week: Date.new(2026, 6, 7), number: 1, pay_period: nil, **attributes)
    CertifiedPayrollReport.create!({
      company: company, project: project, payroll_sequence_number: number, week_starting_on: week, week_ending_on: week + 6,
      no_work_performed: pay_period.nil?, pay_period: pay_period, source_pay_period_ids: pay_period ? [ pay_period.id ] : [],
      calculation_snapshot: { "rows" => [] }, wd_references_snapshot: [], snapshot_sha256: "a" * 64, status: "draft",
      built_at: Time.current, built_by: actor, created_by: actor
    }.merge(attributes))
  end

  # Calls to WeekCalendar#week_start, one per calendar date a report check
  # scans, while the block runs. A deterministic stand-in for "at once": a
  # day-by-day walk to a week 500 years ahead makes about 180,000, to 9999
  # about 2.9 million, where the bounded scans make a few hundred.
  WEEK_SCAN_BUDGET = 5_000
  # Wall-clock backstop only, generous for a slow shared CI runner.
  GENEROUS_SECONDS = 15

  def week_scan_budget = WEEK_SCAN_BUDGET

  def week_scans
    count = 0
    allow_any_instance_of(CertifiedPayroll::Reports::WeekCalendar).to receive(:week_start).and_wrap_original do |original, *args|
      count += 1
      original.call(*args)
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < GENEROUS_SECONDS
    count
  end
end

RSpec.configure { |config| config.include CertifiedPayrollReportHelpers }
