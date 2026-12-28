# frozen_string_literal: true

# Certified payroll CP-1.3a fixtures (docs/certified-payroll/CALCULATION_DESIGN.md
# §7): a live demo company with the switch open, the J2 project (GU20260010
# Mod 1: Laborer 11.45 + 0.00, Carpenter 17.48 + 1.25 on a federal_dbra layer),
# Joaquin Cruz at 15.00 an hour, and helpers that calculate, approve and
# commit through the real code paths. Synthetic data only.
module CertifiedPayrollCalculationHelpers
  CP_KEY = ModuleSwitch::CERTIFIED_PAYROLL_KEY

  def certified_setup!(name: "Certified Demo", fixture_key: "certified-demo")
    load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    load Rails.root.join("db/seeds/prevailing_wage_cash_fringe_tax_rule.rb")
    ensure_verified_test_tax_years(2026)
    organization = create(:organization)
    company = create_live_demo_company(organization: organization, name: name, fixture_key: fixture_key)
    admin = create(:user, company: company, organization: organization, role: "super_admin", name: "Sample Admin")
    { organization: organization, company: company, admin: admin }
  end

  def open_certified_switch!(company, admin)
    CompanyModuleSwitch.create!(company: company, key: CP_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  def close_certified_switch!(company, admin)
    activation = CompanyModuleSwitch.open.find_by!(company: company, key: CP_KEY)
    ModuleSwitch.turn_off!(company, CP_KEY, actor: admin, expected_id: activation.id, reason: "Synthetic switch-off")
  end

  def certified_project!(company, admin, code: "PROJ-A", regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1))
    project = CertifiedPayrollProject.create!(company: company, code: code, name: "Project #{code}", contractor_role: "prime", created_by: admin)
    layer = certified_layer!(project, admin, regime_key: regime_key, effective_on: effective_on)
    [ project, layer ]
  end

  def certified_layer!(project, admin, regime_key:, effective_on: Date.new(2026, 1, 1), ends_on: nil)
    CertifiedPayrollProjectRegime.create!(company: project.company, project: project, regime_key: regime_key, effective_on: effective_on,
      ends_on: ends_on, created_by: admin)
  end

  WD_SOURCES = { "federal_dbra" => "sam_dba", "govguam_5gca_5801" => "sam_sca_govguam", "govguam_ch55" => "gdol_ch55" }.freeze

  def certified_wd!(layer, admin, number: "GU20260010", modification: "1", effective_on: Date.new(2026, 5, 18), ends_on: nil)
    CertifiedPayrollWageDetermination.create!(company: layer.company, project: layer.project, project_regime: layer, wd_number: number,
      modification_number: modification, wd_source_type: WD_SOURCES.fetch(layer.regime_key), effective_on: effective_on, ends_on: ends_on,
      created_by: admin)
  end

  def certified_rate!(wd, classification, admin, basic:, fringe: "0")
    CertifiedPayrollWdRate.create!(company: wd.company, wage_determination: wd, classification: classification,
      basic_hourly_rate: basic.to_s, fringe_hourly_rate: fringe.to_s, created_by: admin)
  end

  def certified_classification!(company, admin, code, name)
    CertifiedPayrollClassification.create!(company: company, code: code, name: name, created_by: admin)
  end

  # The J2 project and rates (CALCULATION_DESIGN.md §7.1).
  def j2_setup!(company, admin)
    project, layer = certified_project!(company, admin)
    laborer = certified_classification!(company, admin, "LAB", "Laborer: Common or General")
    carpenter = certified_classification!(company, admin, "CARP", "Carpenter (Form Work Only)")
    wd = certified_wd!(layer, admin)
    certified_rate!(wd, laborer, admin, basic: "11.45")
    certified_rate!(wd, carpenter, admin, basic: "17.48", fringe: "1.25")
    { project: project, layer: layer, laborer: laborer, carpenter: carpenter, wd: wd }
  end

  def joaquin!(company, pay_rate: 15)
    create(:employee, company: company, first_name: "Joaquin", last_name: "Cruz", pay_rate: pay_rate)
  end

  def weekly_run!(company, start_date = "2026-06-07", end_date = "2026-06-13", pay_date = "2026-06-19", **attributes)
    create(:pay_period, company: company, start_date: Date.iso8601(start_date), end_date: Date.iso8601(end_date),
      pay_date: Date.iso8601(pay_date), **attributes)
  end

  # Writes entries the way TimeEntries.replace! saves them, without the grid.
  # lines: [[work_date, hours, project_or_nil, classification_or_nil, { sequence_in_day:, start_time:, wage_rate: }]]
  def certified_entries!(run, employee, admin, lines)
    lines.map do |date, hours, project, classification, options|
      options ||= {}
      date = Date.iso8601(date)
      started_at = options[:start_time] && ActiveSupport::TimeZone["Pacific/Guam"].parse("#{date.iso8601} #{options[:start_time]}")
      CertifiedPayrollTimeEntry.create!(company: run.company, pay_period: run, employee: employee, work_date: date,
        workweek_started_on: date - date.wday, started_at: started_at, sequence_in_day: options.fetch(:sequence_in_day, 1),
        project: project, classification: classification, hours_worked: BigDecimal(hours.to_s), source_type: "manual_entry",
        employee_wage_rate_id: options[:wage_rate]&.id, entered_by: admin)
    end
  end

  # Calculates the paycheck as run_payroll does, under Company FOR UPDATE.
  def certified_calculate!(run, employee, **attributes)
    item = nil
    ApplicationRecord.transaction do
      Company.lock.find(run.company_id)
      run.reload
      item = PayrollItem.find_or_initialize_by(pay_period_id: run.id, employee_id: employee.id)
      item.company_id = run.company_id
      item.employment_type = employee.reload.employment_type
      item.pay_rate = employee.pay_rate if item.new_record?
      item.assign_attributes(attributes)
      item.employee = employee
      item.calculate!
      run.reload.update!(status: "calculated", calculated_at: Time.current) if run.draft?
    end
    item.reload
  end

  def certified_approve!(run, admin)
    PayPeriodLifecycleService.new(pay_period: run.reload, actor: admin).approve!
    run.reload
  end

  def certified_commit!(run, admin)
    certified_approve!(run, admin) if run.reload.calculated?
    PayPeriodLifecycleService.new(pay_period: run.reload, actor: admin).commit!
    run.reload
  end

  # A golden case from spec/fixtures/certified_payroll/golden/<case>/input.yml
  # (CALCULATION_DESIGN.md §7, BUILD_PLAN.md §6.3), built on a fresh demo
  # company. overrides: { "PROJ-A" => { "weighted_ot_floor_mode" => ... } }.
  def build_certified_golden_case(input, overrides: {})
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
    worksheets = input.fetch("runs").to_h do |row|
      [ row.fetch("key"), input.fetch("worksheet", {}).merge(row.fetch("worksheet", {})).to_h { |key, value| [ key.to_sym, BigDecimal(value.to_s) ] } ]
    end
    { company: company, admin: admin, employee: employee, runs: runs, worksheets: worksheets, projects: projects }
  end

  def earning_rows(item)
    item.reload.payroll_item_earnings.order(:id).map do |row|
      [ row.category, row.label, row.hours&.to_d&.to_s("F"), row.rate&.to_d&.to_s("F"), format("%.2f", row.amount) ]
    end
  end
end

RSpec.configure { |config| config.include CertifiedPayrollCalculationHelpers }
