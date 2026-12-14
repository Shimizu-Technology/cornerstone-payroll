# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §2.1 (rule) and R2: every
# production caller of PayrollItem#calculate! holds Company FOR UPDATE before
# it (so a certified switch turn-off waits for the calculation) and releases
# an approved run's frozen lines first when it can touch one
# (PayrollFrozenLines.release!). A new caller fails this spec until it is
# reviewed and added here, with its lock and release noted.
RSpec.describe "PayrollItem#calculate! callers" do
  KNOWN_CALLERS = {
    "app/controllers/api/v1/admin/pay_periods_controller.rb" => "run_payroll: PayPeriodWorksheetDrafts.with_lock (Company FOR UPDATE); draft or calculated runs only",
    "app/controllers/api/v1/admin/payroll_items_controller.rb" => "calculate_with_timekeeping!: with_financial_pay_period_lock; PayrollFrozenLines.release!",
    "app/controllers/api/v1/admin/timecards_controller.rb" => "apply_to_payroll: PayPeriodWorksheetDrafts.with_lock; PayrollFrozenLines.release!",
    "app/services/payroll_import/import_service.rb" => "apply!: Company with_lock then pay period; PayrollFrozenLines.release!",
    "app/services/payroll_intake/apply_service.rb" => "apply_values!: PayPeriodWorksheetDrafts.with_lock; PayrollFrozenLines.release!",
    "app/services/demo_company/seed.rb" => "calculate_period!: with_open_locks(PAYROLL_LIFECYCLE_LOCK_KEYS); draft or calculated runs only",
    "lib/pay_item_workflow_qa_fixture.rb" => "QA fixture: dev and test only, never a company with the certified switch open (R2)",
    "lib/payroll_refresh_qa_fixture.rb" => "QA fixture: dev and test only, never a company with the certified switch open (R2)"
  }.freeze

  it "has no caller outside the reviewed inventory" do
    callers = Dir[Rails.root.join("{app,lib}/**/*.rb")].select do |path|
      File.foreach(path).any? { |line| line.match?(/\.calculate!(\(|\s|$)/) && !line.lstrip.start_with?("#") }
    end.map { |path| Pathname(path).relative_path_from(Rails.root).to_s }.sort
    expect(callers).to match_array(KNOWN_CALLERS.keys),
      "A calculate! caller changed. New callers must hold Company FOR UPDATE and call PayrollFrozenLines.release! " \
      "before touching an approved run (CALCULATION_DESIGN.md §2.1), then be added to KNOWN_CALLERS."
  end

  it "releases frozen lines through the one wrapper wherever loan lines were released" do
    direct = Dir[Rails.root.join("app/**/*.rb")].select { |path| File.read(path).include?("LoanSchedules.release_frozen_lines!(") }
      .map { |path| Pathname(path).relative_path_from(Rails.root).to_s }
    expect(direct).to eq([ "app/services/payroll_frozen_lines.rb" ])
  end
end
