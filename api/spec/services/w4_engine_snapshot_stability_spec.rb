# frozen_string_literal: true

require "rails_helper"
require "json"

# The fixture was written by this spec on main at 49608e07f, before the exempt
# and nonresident-alien election columns existed. Ids and clocks are pinned, so
# a W-4 election without either flag must still produce byte-identical
# snapshots (as calculated in memory and as stored in jsonb), paycheck input
# fingerprints, corrective review digests and staleness results.
RSpec.describe "W-4 engine snapshot stability for existing elections" do
  include ActiveSupport::Testing::TimeHelpers

  FIXTURE_PATH = Rails.root.join("spec/fixtures/w4_engine/pre_w4_2026_snapshots.json")

  let(:connection) { ActiveRecord::Base.connection }

  around do |example|
    sequences = connection.select_rows(<<~SQL)
      SELECT schemaname || '.' || sequencename, last_value FROM pg_sequences WHERE schemaname = current_schema()
    SQL
    sequences.each { |name, _| connection.execute("SELECT setval(#{connection.quote(name)}, 900000000, false)") }
    travel_to(Time.utc(2026, 6, 20, 2)) { example.run }
  ensure
    sequences.to_a.each do |name, value|
      connection.execute(value ? "SELECT setval(#{connection.quote(name)}, #{value.to_i})" : "SELECT setval(#{connection.quote(name)}, 1, false)")
    end
  end

  def stored_text(item, column)
    connection.select_value("SELECT #{column}::text FROM payroll_items WHERE id = #{Integer(item.id)}")
  end

  def observe
    allow($stdout).to receive(:puts)
    # Each checkout generates its own test secret; the digests are keyed by it.
    allow(Rails.application).to receive(:secret_key_base).and_return("synthetic-w4-stability-secret")
    load Rails.root.join("db/seeds/tax_configs.rb")
    # The shared retirement-limit rows may predate this example; recreate them
    # so their ids and timestamps are pinned too.
    limits = AnnualRetirementLimit.order(:tax_year).map { |limit| limit.attributes.except("id", "created_at", "updated_at") }
    AnnualRetirementLimit.delete_all
    connection.execute("SELECT setval(pg_get_serial_sequence('annual_retirement_limits', 'id'), 900000000, false)")
    limits.each { |attributes| AnnualRetirementLimit.create!(attributes) }
    organization = create(:organization, name: "Synthetic Stability Firm")
    company = create(:company, organization: organization, name: "Synthetic Stability Co", email: "stability@example.com",
      demo: false, auto_create_fit_check: false)
    department = create(:department, company: company, name: "Operations")
    actor = create(:user, company: company, organization: organization, email: "stability-admin@example.com",
      name: "Stability Admin", role: "admin")
    base = { company: company, department: department, hire_date: Date.new(2026, 1, 5), pay_frequency: "biweekly",
      date_of_birth: Date.new(1990, 3, 4), retirement_rate: 0 }
    employees = {
      "gated_hourly" => create(:employee, **base, first_name: "Avery", last_name: "Synthetic", ssn_encrypted: "900-41-0001",
        employment_type: "hourly", pay_rate: 25, readiness_gate_enforced: true),
      "salary_step2" => create(:employee, **base, first_name: "Blake", last_name: "Synthetic", ssn_encrypted: "900-41-0002",
        employment_type: "salary", salary_type: "annual", pay_rate: 60_000),
      "default_withholding" => create(:employee, **base, first_name: "Casey", last_name: "Synthetic", ssn_encrypted: "900-41-0003",
        employment_type: "hourly", pay_rate: 18)
    }
    employees.fetch("gated_hourly").employee_w4_elections.create!(company: company, effective_on: Date.new(2026, 1, 5),
      filing_status: "married", w4_form_version: 2026, w4_signed_on: Date.new(2026, 1, 5), w4_dependent_credit: 2_200,
      additional_withholding: 10, w4_source_reference: "Synthetic signed form", source: "staff", reason: "Synthetic W-4", created_by: actor)
    employees.fetch("salary_step2").employee_w4_elections.create!(company: company, effective_on: Date.new(2026, 1, 5),
      filing_status: "single", w4_form_version: 2026, w4_signed_on: Date.new(2026, 1, 2), w4_step2_multiple_jobs: true,
      w4_step4a_other_income: 1_200, w4_step4b_deductions: 800, source: "client_approved", reason: "Synthetic W-4", created_by: actor)

    period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19))
    hours = { "gated_hourly" => 80, "salary_step2" => 0, "default_withholding" => 72 }
    calculated = {}
    items = employees.to_h do |key, employee|
      item = period.payroll_items.build(employee: employee, employment_type: employee.employment_type,
        pay_rate: employee.pay_rate, hours_worked: hours.fetch(key))
      PayrollCalculator.for(employee, item).calculate
      # As calculated, before jsonb storage: key order and literal values.
      calculated[key] = %w[tax_rule_snapshot calculation_context_snapshot].index_with { |column| JSON.generate(item.public_send(column)) }
      item.save!
      [ key, item ]
    end
    period.update!(status: "calculated", calculated_at: Time.current)

    observed = items.to_h do |key, item|
      item.reload
      employee = Employee.find(item.employee_id)
      [ key, {
        "calculated_tax_rule_snapshot" => calculated.dig(key, "tax_rule_snapshot"),
        "calculated_calculation_context_snapshot" => calculated.dig(key, "calculation_context_snapshot"),
        "stored_tax_rule_snapshot" => stored_text(item, "tax_rule_snapshot"),
        "stored_calculation_context_snapshot" => stored_text(item, "calculation_context_snapshot"),
        "live_paycheck_input_fingerprint" => PayrollCalculationContext.paycheck_input_fingerprint(employee: employee, pay_period: period),
        "review_digest" => IssueCorrectivePaycheckService.new(original_pay_period: period, employee: employee,
          corrected_inputs: { bonus: 25 }).preview.dig(:meta, :review_digest)
      } ]
    end
    observed["stale_calculation_employees"] = PayrollReadinessPolicy.stale_calculation_employees_for(period).as_json

    # A W-4 change after calculation must still be reported the same way.
    gated = employees.fetch("gated_hourly")
    gated.employee_w4_elections.create!(company: company, effective_on: Date.new(2026, 6, 15), filing_status: "single",
      w4_form_version: 2026, w4_signed_on: Date.new(2026, 6, 15), source: "staff", reason: "Synthetic W-4 change", created_by: actor)
    observed["stale_after_w4_change"] = PayrollReadinessPolicy.stale_calculation_employees_for(period.reload).as_json
    observed["live_paycheck_input_fingerprint_after_w4_change"] =
      PayrollCalculationContext.paycheck_input_fingerprint(employee: Employee.find(gated.id), pay_period: period)
    observed
  end

  it "keeps snapshots, fingerprints and review digests byte-identical for elections that claim neither status" do
    observed = observe
    if ENV["W4_STABILITY_FIXTURE_WRITE"] == "1"
      FileUtils.mkdir_p(FIXTURE_PATH.dirname)
      File.write(FIXTURE_PATH, JSON.pretty_generate(observed) + "\n")
    end
    expected = JSON.parse(FIXTURE_PATH.read)

    expect(observed.keys).to eq(expected.keys)
    observed.each { |key, value| expect(value).to eq(expected.fetch(key)), key }
    expect(JSON.parse(observed.dig("gated_hourly", "stored_calculation_context_snapshot"))).to have_key("paycheck_input_fingerprint")
    expect(observed.dig("gated_hourly", "calculated_tax_rule_snapshot")).to include("false")
    expect(observed["stale_after_w4_change"]).to contain_exactly(include("name" => "Avery Synthetic"))
  end
end
