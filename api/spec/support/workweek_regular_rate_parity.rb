# frozen_string_literal: true

# Parity between Timekeeping::WorkweekRegularRate (step 1a of
# docs/design/CORRECTIVE_PAYCHECK_MULTI_RATE_2026-12-21.md) and the pricing
# NativeHoursWorksheetPreview runs today.
#
# Every example in the preview and Payroll time apply specs is tagged
# :workweek_regular_rate_parity by file path, so this rides on the fixtures
# those specs already build; none of them is edited. While a tagged example
# runs, each call the preview makes to its private pricing steps is run a
# second time through WorkweekRegularRate with the same arguments, and the two
# results must be equal:
#
# - #build_workweek_rate_calculations: every per-workweek row (weighted
#   regular rate, overtime premium, regular, overtime and gross pay, the
#   prior-period true-up) and the period totals, compared as BigDecimals;
# - the mixed-rate workweeks: WorkweekRegularRate.mixed_workweek? must pick
#   the preview's mixed_workweek_starts;
# - #build_rate_segments: every rate segment;
# - #split_seconds: every call;
# - per-rate apportionment: each day's resolved entries rebuilt from the day's
#   totals and the rates #category_rate_shares returned for it;
# - Timekeeping::PolicyEvaluator.allocate_workweek_overtime: each workweek
#   allocation from any caller, re-run with every exact_seconds sent as its
#   exact "numerator/denominator" string. An argument shape the hook doesn't
#   know raises rather than being skipped.
#
# The preview's own result is always what the example sees; the hook only
# compares. A mismatch fails the example. Set WORKWEEK_REGULAR_RATE_PARITY_REPORT=1
# to print what was compared at the end of the run.
module WorkweekRegularRateParity
  FILES = %r{spec/(?:requests/timekeeping_native_hours_(?:preview|policy_outcomes)_spec|services/timekeeping/native_pay_(?:apply|apply_multi_rate|contractor_and_denied|old_clock_week)_spec)\.rb\z}
  WRR = Timekeeping::WorkweekRegularRate

  TALLY = Hash.new(0)
  ALLOCATE_KWARGS = %i[day_entries weekly_threshold_seconds daily_threshold_seconds exempt].freeze
  ALLOCATE_ENTRY_KEYS = %i[work_date exact_seconds reported_seconds].freeze

  class Recorder
    attr_reader :mismatches, :day_rates

    def initialize
      @mismatches = []
      @day_rates = {}
    end

    def compare(kind, expected, actual, detail = nil)
      TALLY[kind] += 1
      return if expected == actual

      @mismatches << { kind: kind, detail: detail, preview: expected, workweek_regular_rate: actual }
    end
  end

  module_function

  def tally!(key)
    TALLY[key] += 1
  end

  def install(example_group, recorder)
    preview = Timekeeping::NativeHoursWorksheetPreview

    example_group.allow_any_instance_of(preview).to example_group.receive(:split_seconds).and_wrap_original do |original, total, weights|
      result = original.call(total, weights)
      recorder.compare(:split_seconds, result, WRR.split_seconds(total, weights), [ total, weights ])
      result
    end

    example_group.allow_any_instance_of(preview).to example_group.receive(:category_rate_shares).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      if result[:rates]
        recorder.day_rates[[ original.receiver.object_id, kwargs[:employee].id, kwargs[:work_date] ]] = result[:rates]
      end
      result
    end

    example_group.allow_any_instance_of(preview).to example_group.receive(:build_rate_segments).and_wrap_original do |original, resolved_by_ww|
      result = original.call(resolved_by_ww)
      recorder.compare(:rate_segments, result, WRR.rate_segments(resolved_by_ww))
      result
    end

    example_group.allow_any_instance_of(preview).to example_group.receive(:build_workweek_rate_calculations).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      resolved_by_ww = kwargs.fetch(:resolved_by_ww)
      recorder.compare(:mixed_workweek_starts, kwargs.fetch(:mixed_workweek_starts),
        resolved_by_ww.keys.select { |ww_start| WRR.mixed_workweek?(resolved_by_ww[ww_start]) })
      ours = WRR.price(
        resolved_by_ww: resolved_by_ww,
        period_start_date: kwargs.fetch(:pay_period).start_date,
        mixed_workweek_starts: kwargs.fetch(:mixed_workweek_starts),
        contractor: kwargs.fetch(:contractor, false)
      )
      recorder.compare(:workweek_rate_calculations, result, ours)
      tally_shapes(result.first, kwargs)
      compare_apportionment(recorder, original.receiver, resolved_by_ww)
      # The next build re-records its own days' rates first.
      recorder.day_rates.clear
      result
    end

    example_group.allow(Timekeeping::PolicyEvaluator).to example_group.receive(:allocate_workweek_overtime).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      next result if Thread.current[:workweek_regular_rate_parity_inside]

      unexpected = kwargs.keys - ALLOCATE_KWARGS
      raise ArgumentError, "workweek_regular_rate parity: unexpected allocate_workweek_overtime arguments #{unexpected.inspect}" if unexpected.any?

      default_exempt = kwargs.fetch(:exempt, false) ? true : false
      entries = kwargs.fetch(:day_entries).map do |entry|
        missing = ALLOCATE_ENTRY_KEYS - entry.keys
        raise ArgumentError, "workweek_regular_rate parity: allocate_workweek_overtime day entry lacks #{missing.inspect}" if missing.any?

        # The allocator reads a day's own exempt flag, else the call's.
        { work_date: entry[:work_date], exact_seconds: WRR.encode_exact_seconds(entry[:exact_seconds]),
          reported_seconds: entry[:reported_seconds], exempt: entry.key?(:exempt) ? entry[:exempt] : default_exempt }
      end
      begin
        Thread.current[:workweek_regular_rate_parity_inside] = true
        ours = WRR.allocate(
          day_entries: entries,
          weekly_threshold_seconds: kwargs.fetch(:weekly_threshold_seconds),
          daily_threshold_seconds: kwargs[:daily_threshold_seconds]
        )
      ensure
        Thread.current[:workweek_regular_rate_parity_inside] = false
      end
      recorder.compare(:allocate_workweek_overtime, result, ours)
      tally!(:non_integer_exact_seconds) if entries.any? { |entry| WRR.decode_exact_seconds(entry[:exact_seconds]).denominator != 1 }
      result
    end
  end

  def compare_apportionment(recorder, preview, resolved_by_ww)
    resolved_by_ww.each do |ww_start, entries|
      entries.chunk_while { |a, b| a[:work_date] == b[:work_date] }.each do |day_entries|
        first = day_entries.first
        employee_id = first[:work_profile]&.employee_id
        day_rates = recorder.day_rates[[ preview.object_id, employee_id, first[:work_date] ]]
        # An old-clock day's rates come from the old payroll, by its own hours.
        day_rates ||= day_entries.map { |entry| entry.values_at(:rate, :label, :employee_wage_rate_id, :worked_seconds) } if first[:old_clock]
        day_rates ||= day_entries.map { |entry| [ entry[:rate], entry[:label], entry[:employee_wage_rate_id], 1 ] } if day_entries.one?
        next recorder.compare(:apportion_day, "day rates recorded", "none recorded", first[:work_date]) unless day_rates

        ours = WRR.apportion_day(
          work_date: first[:work_date],
          workweek_started_on: ww_start,
          in_period: first[:in_period],
          worked_seconds: day_entries.sum { |entry| entry[:worked_seconds] },
          overtime_seconds: day_entries.sum { |entry| entry[:overtime_seconds] },
          day_rates: day_rates
        )
        recorder.compare(:apportion_day, day_entries.map { |entry| entry.except(:work_profile, :old_clock) }, ours, first[:work_date])
        tally!(:apportion_multi_rate_day_with_overtime) if day_rates.many? && first[:in_period] && day_entries.sum { |e| e[:overtime_seconds] }.positive?
      end
    end
  end

  def tally_shapes(calculations, kwargs)
    calculations.each do |calc|
      if calc["calculation_method"] == WRR::WEIGHTED_METHOD
        tally!(:weighted_workweek)
        tally!(:weighted_workweek_with_overtime) if calc["workweek_overtime_seconds"].positive?
      end
      tally!(:single_rate_workweek_with_overtime) if calc["calculation_method"] == WRR::SINGLE_RATE_METHOD && calc["workweek_overtime_seconds"].positive?
      tally!(:contractor_workweek) if calc["calculation_method"] == WRR::CONTRACTOR_METHOD
      tally!(:prior_period_ot_true_up) if calc.key?("prior_period_ot_true_up")
      tally!(:spanning_workweek) if Date.iso8601(calc["workweek_started_on"]) < kwargs.fetch(:pay_period).start_date
    end
  end
end

RSpec.configure do |config|
  config.define_derived_metadata(file_path: WorkweekRegularRateParity::FILES) do |metadata|
    metadata[:workweek_regular_rate_parity] = true unless metadata.key?(:workweek_regular_rate_parity)
  end

  config.before(:each, :workweek_regular_rate_parity) do
    @workweek_regular_rate_parity = WorkweekRegularRateParity::Recorder.new
    WorkweekRegularRateParity.install(self, @workweek_regular_rate_parity)
  end

  config.after(:each, :workweek_regular_rate_parity) do
    mismatches = @workweek_regular_rate_parity&.mismatches || []
    expect(mismatches).to be_empty,
      "Timekeeping::WorkweekRegularRate differs from NativeHoursWorksheetPreview:\n#{mismatches.first(3).map(&:inspect).join("\n")}"
  end

  config.after(:suite) do
    next unless ENV["WORKWEEK_REGULAR_RATE_PARITY_REPORT"] == "1"

    tally = WorkweekRegularRateParity::TALLY
    puts "\nWorkweekRegularRate parity comparisons (all equal unless an example failed):"
    tally.keys.sort.each { |key| puts format("  %-40s %d", key, tally[key]) }
  end
end
