# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §2.1 (rule) and R2: every
# production caller of PayrollItem#calculate! holds Company FOR UPDATE before
# it (so a certified switch turn-off waits for the calculation) and releases
# an approved run's frozen lines first when it can touch one
# (PayrollFrozenLines.release!). A new caller fails this spec until it is
# reviewed and added here, with its lock and release noted.
RSpec.describe "PayrollItem#calculate! callers" do
  # Each reviewed call site as "path#enclosing method" => [number of calls, lock and release note], so a
  # new call inside an already-listed file fails too (review round 2).
  KNOWN_CALL_SITES = {
    "app/controllers/api/v1/admin/pay_periods_controller.rb#run_payroll" =>
      [ 1, "PayPeriodWorksheetDrafts.with_lock (Company FOR UPDATE); draft or calculated runs only" ],
    "app/controllers/api/v1/admin/payroll_items_controller.rb#calculate_with_timekeeping!" =>
      [ 1, "with_financial_pay_period_lock; PayrollFrozenLines.release!" ],
    "app/controllers/api/v1/admin/timecards_controller.rb#apply_to_payroll" =>
      [ 1, "PayPeriodWorksheetDrafts.with_lock; PayrollFrozenLines.release!" ],
    "app/services/payroll_import/import_service.rb#restore_without_hours!" =>
      [ 1, "inside apply!: Company with_lock then pay period; PayrollFrozenLines.release!" ],
    "app/services/payroll_import/import_service.rb#apply_locked!" =>
      [ 1, "inside apply!: Company with_lock then pay period; PayrollFrozenLines.release!" ],
    # Split out of apply_locked!, its only caller: a client's earlier hours or
    # paid time off change without the paycheck's worked hours being imported.
    # loan_schedule_release_guards_spec.rb proves the order on an approved run.
    "app/services/payroll_import/import_service.rb#change_client_hours_only!" =>
      [ 1, "inside apply!: Company with_lock then pay period; PayrollFrozenLines.release! first in the method" ],
    "app/services/payroll_intake/apply_service.rb#apply_values!" =>
      [ 1, "PayPeriodWorksheetDrafts.with_lock; PayrollFrozenLines.release!" ],
    # After staff approve a raise from the client's files; Raises#approve! holds the locks.
    "app/services/payroll_submissions/raise_paycheck.rb#recalculate!" =>
      [ 1, "PayPeriodWorksheetDrafts.with_lock (Company FOR UPDATE); draft or calculated runs only; PayrollFrozenLines.release! first" ],
    "app/services/demo_company/seed.rb#calculate_period!" =>
      [ 1, "with_open_locks(PAYROLL_LIFECYCLE_LOCK_KEYS); draft or calculated runs only" ],
    "lib/pay_item_workflow_qa_fixture.rb#period" =>
      [ 1, "QA fixture: dev and test only, never a company with the certified switch open (R2)" ],
    "lib/payroll_refresh_qa_fixture.rb#seed!" =>
      [ 2, "QA fixture: dev and test only, never a company with the certified switch open (R2)" ]
  }.freeze

  def call_sites
    Dir[Rails.root.join("{app,lib}/**/*.rb")].each_with_object(Hash.new(0)) do |path, sites|
      method = nil
      File.foreach(path, encoding: "UTF-8") do |line|
        method = Regexp.last_match(1) if line =~ /^\s*def (?:self\.)?([A-Za-z0-9_?!]+)/
        next if line.lstrip.start_with?("#")

        line.scan(/\.calculate!(?=\(|\s|$)/) { sites["#{Pathname(path).relative_path_from(Rails.root)}##{method}"] += 1 }
      end
    end
  end

  it "has no call site outside the reviewed inventory" do
    expect(call_sites).to eq(KNOWN_CALL_SITES.transform_values(&:first)),
      "A calculate! call site changed. New call sites must hold Company FOR UPDATE and call PayrollFrozenLines.release! " \
      "before touching an approved run (CALCULATION_DESIGN.md §2.1), then be added to KNOWN_CALL_SITES."
  end

  it "releases frozen lines through the one wrapper wherever loan lines were released" do
    direct = Dir[Rails.root.join("app/**/*.rb")].select { |path| File.read(path).include?("LoanSchedules.release_frozen_lines!(") }
      .map { |path| Pathname(path).relative_path_from(Rails.root).to_s }
    expect(direct).to eq([ "app/services/payroll_frozen_lines.rb" ])
  end
end
