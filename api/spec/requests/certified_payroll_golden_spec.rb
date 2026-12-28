# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §7, BUILD_PLAN.md §6.3: each
# golden case is a folder under spec/fixtures/certified_payroll/golden with
# input.yml, expected_paycheck.yml and the hand workings in
# expected_workings.md. Expected values are computed by hand, never by the
# code under test. Each run is calculated through PayrollItem#calculate! under
# Company FOR UPDATE and approved through PayPeriodLifecycleService.
#
# CP-1.3b (CALCULATION_DESIGN.md §11): a case may set per-project overtime
# settings and give a run its own worksheet (a bonus, for example); expected
# lines may carry their overtime split. Overtime is always the weighted
# average (29 CFR 778.115). A case
# with expected_matrix.yml is also calculated under every combination of the
# settings it lists, and each combination must match exactly one hand-computed
# outcome.
RSpec.describe "Certified payroll golden cases (CP-1.3a, CP-1.3b)" do
  GOLDEN_ROOT = Rails.root.join("spec/fixtures/certified_payroll/golden")
  SINGLE_RUN_CASES = %w[
    j2_split_trades_private_ot cash_fringe_only_no_ot mixed_week_covered_under_40_total_over_40 private_week_over_40
    layered_dbra_and_ch55_offset j1_layered_regimes j1_wd_revision_mid_period synthetic_wd_rate_change_mid_week
    penny_allocation_three_lines govguam_5801_biweekly_two_workweeks holiday_on_covered_week partial_excess_cash_offset
    entry_rate_below_minimum_wage two_covered_projects_same_week nondiscretionary_bonus_in_regular_rate
    two_rates_one_week_weighted j3_no_work_and_final
  ].freeze
  MATRIX_CASES = %w[j2_split_trades_private_ot two_covered_projects_same_week].freeze

  # overrides: { "PROJ-A" => { "weighted_ot_floor_mode" => ... } }.
  def build_case(input, overrides: {})
    build_certified_golden_case(input, overrides: overrides)
  end

  def decimal_text(value, places)
    format("%.#{places}f", value.to_d)
  end

  SINGLE_RUN_CASES.each do |name|
    it "#{name} matches its hand-computed paycheck to the cent" do
      input = YAML.safe_load_file(GOLDEN_ROOT.join(name, "input.yml"))
      expected = YAML.safe_load_file(GOLDEN_ROOT.join(name, "expected_paycheck.yml"))
      expect(GOLDEN_ROOT.join(name, "expected_workings.md")).to exist
      built = build_case(input)

      expected.each do |run_key, want|
        run = built.fetch(:runs).fetch(run_key)
        item = certified_calculate!(run, built.fetch(:employee), **built.fetch(:worksheets).fetch(run_key))

        expect(decimal_text(item.gross_pay, 2)).to eq(want.fetch("gross_pay"))
        expect(decimal_text(item.hours_worked, 2)).to eq(want.fetch("hours_worked"))
        expect(decimal_text(item.overtime_hours, 2)).to eq(want.fetch("overtime_hours"))
        expect(item.certified_calculated_at).to be_present

        lines = item.certified_lines.in_line_order.to_a
        if want["lines"]
          expect(lines.map do |line|
            [ line.work_date.iso8601, decimal_text(line.hours_worked, 4), decimal_text(line.applied_basic_rate, 4),
              decimal_text(line.st_basic_amount, 2), decimal_text(line.applied_cash_fringe_rate, 4), decimal_text(line.cash_fringe_amount, 2) ]
          end).to eq(want.fetch("lines"))
        end
        expect(lines.map(&:line_index)).to eq((0...lines.size).to_a)
        expect(lines.map { |line| line.regular_hours + line.overtime_hours }).to eq(lines.map(&:hours_worked))
        if want["overtime_lines"]
          # [regular_hours, overtime_hours, ot_basic_rate, ot_premium_rate or nil, ot_premium_amount]
          expect(lines.map do |line|
            [ decimal_text(line.regular_hours, 4), decimal_text(line.overtime_hours, 4), decimal_text(line.ot_basic_rate, 4),
              line.ot_premium_rate && decimal_text(line.ot_premium_rate, 4), decimal_text(line.ot_premium_amount, 2) ]
          end).to eq(want.fetch("overtime_lines"))
          expect(lines.map(&:overtime_method).uniq).to eq([ "weighted_average" ])
        else
          expect(lines.map(&:overtime_hours).uniq).to eq([ 0 ])
          expect(lines.map(&:ot_premium_amount).uniq).to eq([ 0 ])
        end
        expect(lines.first.binding_regime_keys.sort).to eq(want["binding_regime_keys"].sort) if want["binding_regime_keys"]
        if want["line_modifications"]
          expect(lines.map { |line| line.regime_floors.first.fetch("modification_number") }).to eq(want["line_modifications"])
        end

        rows = item.payroll_item_earnings.order(:id).map do |row|
          [ row.category, row.label, decimal_text(row.hours, 2), decimal_text(row.rate, 4), decimal_text(row.amount, 2) ]
        end
        expect(rows.sort).to eq(want.fetch("earnings").sort)
        certified_order = rows.select { |row| row.first == "regular" }.map(&:second)
        expect(certified_order).to eq(want.fetch("earnings").select { |row| row.first == "regular" }.map(&:second))

        if want.fetch("approval") == "allowed"
          expect { certified_approve!(run, built.fetch(:admin)) }.not_to raise_error
          expect(run.reload).to be_approved
        else
          expect { certified_approve!(run, built.fetch(:admin)) }
            .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, include(want.fetch("approval").fetch("blocked")))
          expect(run.reload).to be_calculated
        end
      end
    end
  end
  # Every combination of the listed settings, each matching exactly one
  # hand-computed outcome (BUILD_PLAN.md CP-1.3b acceptance 1).
  MATRIX_CASES.each do |name|
    matrix = YAML.safe_load_file(GOLDEN_ROOT.join(name, "expected_matrix.yml"))
    dimensions = matrix.fetch("dimensions")
    combinations = dimensions.values.first.product(*dimensions.values.drop(1)).map { |values| dimensions.keys.zip(values).to_h }

    combinations.each do |combination|
      it "#{name} under #{combination.map { |key, value| "#{key}=#{value}" }.join(', ')} matches its hand-computed outcome" do
        outcomes = matrix.fetch("outcomes").select { |outcome| outcome.fetch("when").all? { |key, value| combination.fetch(key) == value } }
        expect(outcomes.size).to eq(1), "expected one outcome for #{combination}, found #{outcomes.size}"
        want = outcomes.first

        overrides = combination.each_with_object({}) do |(key, value), settings|
          project, setting = key.split(".")
          (settings[project] ||= {})[setting] = value
        end
        input = YAML.safe_load_file(GOLDEN_ROOT.join(name, "input.yml"))
        built = build_case(input, overrides: overrides)
        run_key = matrix.fetch("run")
        run = built.fetch(:runs).fetch(run_key)
        item = certified_calculate!(run, built.fetch(:employee), **built.fetch(:worksheets).fetch(run_key))
        lines = item.certified_lines.in_line_order.to_a

        expect(decimal_text(item.gross_pay, 2)).to eq(want.fetch("gross_pay"))
        expect(lines.map(&:overtime_method).uniq).to eq([ "weighted_average" ])
        expect(lines.map { |line| decimal_text(line.ot_premium_amount, 2) }).to eq(want.fetch("line_premiums"))
        expect(lines.map { |line| line.ot_premium_rate && decimal_text(line.ot_premium_rate, 4) }).to eq(want.fetch("line_premium_rates"))
        expect { certified_approve!(run, built.fetch(:admin)) }.not_to raise_error
      end
    end
  end
end
