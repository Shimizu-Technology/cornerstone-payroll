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
# settings, give a run its own worksheet (a bonus, for example) and list
# overtime agreements; expected lines may carry their overtime split. A case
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
    rate_in_effect_kinds_of_work
  ].freeze
  MATRIX_CASES = %w[j2_split_trades_private_ot two_covered_projects_same_week].freeze

  # overrides: { "PROJ-A" => { "weighted_ot_floor_mode" => ... } }; agreement: record an
  # overtime agreement covering every run (rate in effect).
  def build_case(input, overrides: {}, agreement: false)
    setup = certified_setup!
    company, admin = setup.values_at(:company, :admin)
    open_certified_switch!(company, admin)
    employee_input = input.fetch("employee")
    employee = joaquin!(company, pay_rate: BigDecimal(employee_input.fetch("pay_rate")))
    wage_rates = Array(employee_input["wage_rates"]).to_h do |rate|
      [ rate.fetch("label"), employee.employee_wage_rates.create!(label: rate.fetch("label"), rate: BigDecimal(rate.fetch("rate")),
        is_primary: rate["primary"] == true, active: true) ]
    end
    classifications = Array(input["classifications"]).to_h do |row|
      [ row.fetch("code"), certified_classification!(company, admin, row.fetch("code"), row.fetch("name")) ]
    end
    projects = Array(input["projects"]).to_h do |row|
      settings = row.fetch("settings", {}).merge(overrides.fetch(row.fetch("code"), {}))
      project = CertifiedPayrollProject.create!(company: company, code: row.fetch("code"), name: "Project #{row.fetch('code')}",
        contractor_role: "prime", created_by: admin, **settings.symbolize_keys)
      row.fetch("layers").each do |layer_row|
        layer = certified_layer!(project, admin, regime_key: layer_row.fetch("regime"), effective_on: Date.iso8601(layer_row.fetch("effective_on")))
        layer_row.fetch("wds").sort_by { |wd| wd.fetch("effective_on") }.each do |wd_row|
          wd = certified_wd!(layer, admin, number: wd_row.fetch("number"), modification: wd_row.fetch("modification"),
            effective_on: Date.iso8601(wd_row.fetch("effective_on")), ends_on: wd_row["ends_on"] && Date.iso8601(wd_row["ends_on"]))
          wd_row.fetch("rates").each do |rate|
            certified_rate!(wd, classifications.fetch(rate.fetch("classification")), admin, basic: rate.fetch("basic"), fringe: rate.fetch("fringe"))
          end
        end
      end
      [ row.fetch("code"), project ]
    end
    runs = input.fetch("runs").to_h do |row|
      [ row.fetch("key"), weekly_run!(company, row.fetch("start_date"), row.fetch("end_date"), row.fetch("pay_date")) ]
    end
    input.fetch("entries").group_by { |row| row.fetch("run") }.each do |key, rows|
      lines = rows.map do |row|
        [ row.fetch("date"), row.fetch("hours"), projects[row["project"]], classifications[row["classification"]],
          { sequence_in_day: row.fetch("sequence", 1), start_time: row["start_time"], wage_rate: wage_rates[row["wage_rate"]] } ]
      end
      certified_entries!(runs.fetch(key), employee, admin, lines)
    end
    agreements = Array(input["agreements"])
    agreements += [ { "agreed_on" => "2025-12-01", "effective_on" => "2026-01-01" } ] if agreement
    agreements.each do |row|
      CertifiedPayrollOtAgreement.create!(company: company, employee: employee, agreed_on: Date.iso8601(row.fetch("agreed_on")),
        effective_on: Date.iso8601(row.fetch("effective_on")), ends_on: row["ends_on"] && Date.iso8601(row["ends_on"]),
        document_storage_key: "certified_payroll/synthetic/ot_agreement.pdf", recorded_by: admin)
    end
    worksheets = input.fetch("runs").to_h do |row|
      [ row.fetch("key"), input.fetch("worksheet", {}).merge(row.fetch("worksheet", {})).to_h { |key, value| [ key.to_sym, BigDecimal(value.to_s) ] } ]
    end
    { company: company, admin: admin, employee: employee, runs: runs, worksheets: worksheets }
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
          expect(lines.map(&:overtime_method).uniq).to eq([ want.fetch("overtime_method", "weighted_average") ])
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

        overrides = combination.except("method").each_with_object({}) do |(key, value), settings|
          project, setting = key.split(".")
          (settings[project] ||= {})[setting] = value
        end
        input = YAML.safe_load_file(GOLDEN_ROOT.join(name, "input.yml"))
        built = build_case(input, overrides: overrides, agreement: combination.fetch("method") == "rate_in_effect")
        run_key = matrix.fetch("run")
        run = built.fetch(:runs).fetch(run_key)
        item = certified_calculate!(run, built.fetch(:employee), **built.fetch(:worksheets).fetch(run_key))
        lines = item.certified_lines.in_line_order.to_a

        expect(decimal_text(item.gross_pay, 2)).to eq(want.fetch("gross_pay"))
        expect(lines.map(&:overtime_method).uniq).to eq([ combination.fetch("method") ])
        expect(lines.map { |line| decimal_text(line.ot_premium_amount, 2) }).to eq(want.fetch("line_premiums"))
        expect(lines.map { |line| line.ot_premium_rate && decimal_text(line.ot_premium_rate, 4) }).to eq(want.fetch("line_premium_rates"))
        expect { certified_approve!(run, built.fetch(:admin)) }.not_to raise_error
      end
    end
  end
end
