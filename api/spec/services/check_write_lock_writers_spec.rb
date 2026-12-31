# frozen_string_literal: true

require "rails_helper"

# Every method in app/ and lib/ that writes a check row runs under
# CheckWriteLock (organization, company, pay periods), so check writers
# serialize instead of deadlocking. Check rows: a check event, a standalone
# check, and a paycheck's number, date, memo, print or prepared marks, or void.
#
# This is checked where the writes happen, not by reading files:
# - `writers` lists each writer method with the spec that runs its real entry
#   point under CheckWriteGuard (spec/support/check_write_guard.rb), which
#   fails that spec on any check-row write made without the lock, or with the
#   reason it doesn't need the lock.
# - A scan finds every method whose code writes a check row, including
#   attribute setters, standalone-check save and destroy, and bulk paycheck
#   writes (the commit's numbering upsert), and pins how many writes each
#   has. A new writer, or a new write in a listed one, fails here until it
#   is listed with its proof.
# - Writers the scan can't see (an attribute hash from params, a standalone
#   check's 1099 payee link) are listed in `dynamic_writers` with the guarded
#   spec that runs them; the examples below run this file's ones and match
#   each write back to its method.
RSpec.describe "Check writers and CheckWriteLock", :check_write_guard do
  # "path#method" => [write sites, the guarded spec that runs it | why it doesn't lock].
  writers = {
    "app/controllers/api/v1/admin/checks_controller.rb#reprint" => [ 3, "spec/requests/api/v1/admin/checks_spec.rb" ],
    "app/controllers/api/v1/admin/checks_controller.rb#build_test_non_employee_check" =>
      [ 1, "Builds an unsaved sample check for the test print PDF; nothing is written." ],
    "app/controllers/api/v1/admin/general_transmittals_controller.rb#assign_item_attributes!" =>
      [ 1, "Copies a check number onto a transmittal line; it writes no check row." ],
    "app/controllers/api/v1/admin/non_employee_checks_controller.rb#create" => [ 3, "spec/services/check_write_lock_writers_spec.rb" ],
    "app/controllers/api/v1/admin/non_employee_checks_controller.rb#destroy" => [ 1, "spec/services/check_write_lock_writers_spec.rb" ],
    # Assigns the edit, asks about a possible duplicate, then saves it.
    "app/controllers/api/v1/admin/non_employee_checks_controller.rb#update" => [ 1, "spec/services/check_write_lock_writers_spec.rb" ],
    "app/controllers/api/v1/admin/pay_periods_controller.rb#create_fit_tax_deposit_check!" =>
      [ 1, "spec/requests/api/v1/admin/remittance_recordings_spec.rb" ],
    "app/models/company.rb#assign_check_numbers!" => [ 1, "spec/services/check_write_lock_writers_spec.rb" ],
    "app/models/non_employee_check.rb#mark_package_prepared!" => [ 1, "spec/services/check_printing_workflow_spec.rb" ],
    "app/models/non_employee_check.rb#mark_printed!" => [ 1, "spec/services/check_write_lock_spec.rb" ],
    "app/models/non_employee_check.rb#void!" => [ 1, "spec/services/check_write_lock_spec.rb" ],
    "app/models/payroll_item.rb#mark_package_prepared!" => [ 2, "spec/requests/check_print_runs_spec.rb" ],
    "app/models/payroll_item.rb#mark_printed!" => [ 2, "spec/requests/api/v1/admin/checks_spec.rb" ],
    "app/models/payroll_item.rb#self.record_batch_download!" => [ 2, "spec/requests/api/v1/admin/checks_spec.rb" ],
    "app/models/payroll_item.rb#record_reviewed_delivery!" => [ 1, "spec/requests/api/v1/admin/checks_spec.rb" ],
    "app/models/payroll_item.rb#void!" => [ 2, "spec/requests/api/v1/admin/checks_spec.rb" ],
    "app/services/check_catch_ups/workflow.rb#record!" => [ 1, "spec/requests/api/v1/admin/check_catch_ups_spec.rb" ],
    "app/services/check_number_batch_correction_service.rb#apply_under_lock!" => [ 2, "spec/requests/check_numbers_spec.rb" ],
    "app/services/check_number_batch_correction_service.rb#record_change!" => [ 1, "spec/requests/check_numbers_spec.rb" ],
    "app/services/check_number_correction_service.rb#call" => [ 2, "spec/requests/api/v1/admin/checks_spec.rb" ],
    "app/services/check_number_release.rb#record!" => [ 2, "spec/requests/api/v1/admin/check_number_release_actions_spec.rb" ],
    "app/services/check_number_release_repair.rb#build_event" =>
      [ 1, "spec/requests/api/v1/admin/check_number_release_history_spec.rb" ],
    "app/services/issue_corrective_paycheck_service.rb#create_supplemental_fit_check!" =>
      [ 1, "spec/services/issue_corrective_paycheck_service_spec.rb" ],
    "app/services/migration_promotion/prepare_payment_issuance.rb#call" => [ 1, "spec/services/migration_promotion/prepare_payment_issuance_spec.rb" ],
    "app/services/migration_promotion/prepare_payment_issuance.rb#record_assignment_events!" =>
      [ 2, "spec/services/migration_promotion/prepare_payment_issuance_spec.rb" ],
    "app/services/pay_period_lifecycle_service.rb#assign_check_numbers!" => [ 3, "spec/services/check_write_lock_writers_spec.rb" ],
    "app/services/pay_period_lifecycle_service.rb#create_fit_tax_deposit_check!" => [ 1, "spec/requests/api/v1/admin/pay_periods_spec.rb" ],
    "app/services/pay_period_pay_date_correction_service.rb#call" => [ 1, "spec/requests/api/v1/admin/pay_periods_spec.rb" ],
    "app/services/payroll_payment_method_service.rb#change_committed!" => [ 4, "spec/services/payroll_payment_method_service_spec.rb" ],
    "app/services/remittance_settlements/record_remittance_service.rb#create_payment!" =>
      [ 1, "spec/requests/api/v1/admin/remittance_recordings_spec.rb" ],
    "app/services/replace_check_service.rb#replace!" => [ 2, "spec/services/replace_check_service_spec.rb" ],
    "app/services/replace_liability_check.rb#self.call" => [ 1, "spec/requests/api/v1/admin/lost_check_reissue_spec.rb" ],
    "app/services/tax_returns/payment_ledger.rb#record" => [ 1, "Saves a payment on a tax return; it writes no check row." ],
    "app/services/time_tracking/verified_history_rollout.rb#apply_deliveries!" =>
      [ 1, "Operator-run rollout of owner-attested history under the time source lock, before live check work begins." ],
    "app/services/timekeeping/retirement/check_correction_detachment_verifier.rb#ensure_delivered!" =>
      [ 1, "spec/services/timekeeping/retirement/check_correction_detachment_verifier_spec.rb" ],
    "app/services/timekeeping/retirement/check_correction_detachment_verifier.rb#proof_gate_check" =>
      [ 1, "spec/services/timekeeping/retirement/check_correction_detachment_verifier_spec.rb" ],
    "app/services/timekeeping/retirement/detached_check_reissue_service.rb#reissue!" =>
      [ 3, "spec/services/timekeeping/retirement/detached_check_reissue_service_spec.rb" ],
    "lib/e2e_release_fixture.rb#build_payment_delivery_fixture!" => [ 1, "Builds fictional end-to-end fixtures; never runs against live work." ]
  }.freeze

  # Writers the scan can't see (an attribute hash from params, a standalone
  # check field other than its instrument fields), with the guarded spec that
  # runs each one.
  dynamic_writers = {
    "app/services/check_catch_ups/workflow.rb#reverse!" => "spec/requests/api/v1/admin/check_catch_ups_spec.rb",
    "app/controllers/api/v1/admin/payroll_items_controller.rb#update" => "spec/services/check_write_lock_writers_spec.rb",
    "app/services/year_end/one_off_payee_resolver.rb#set_link!" => "spec/requests/api/v1/admin/form_1099_year_end_spec.rb"
  }.freeze

  # Live late legacy work (p4.02, #893) reaches check writers inside
  # LiveLegacyWork's Organization -> Company lock. Each entry point's spec runs
  # under the guard, which also fails on an organization or company lock taken
  # again in a stronger mode: the check write lock comes first, or the caller
  # already holds Company FOR UPDATE (ModuleSwitch.with_open_locks).
  legacy_work_entry_points = {
    "PayrollItem#mark_delivered! and CheckDeliveryBatch (receipt)" => "spec/services/timekeeping/cutover/live_legacy_work_spec.rb",
    "PayrollItem#void! (cancellation)" => "spec/services/timekeeping/cutover/live_legacy_work_spec.rb",
    "ReversePaycheckService#call" => "spec/services/reverse_paycheck_shared_payments_spec.rb",
    "TimeTracking::LateHoursRunService" => "spec/services/time_tracking/late_hours_run_service_spec.rb",
    "TimeTracking::ExactLineCorrectionService" => "spec/services/time_tracking_exact_line_correction_service_spec.rb",
    "Timekeeping::Cutover::LegacyContinuityGuard" => "spec/services/timekeeping/cutover/legacy_continuity_guard_spec.rb"
  }.freeze

  # Detached legacy check corrections (p5.04, #901) write proof, check events
  # and a paycheck's number only inside DetachedProofWrite's check write lock,
  # and gate check PDFs and voids under it. Each entry point's spec runs under
  # the guard.
  detached_retirement_entry_points = {
    "Timekeeping::Retirement::DetachedCheckReissueService" => "spec/services/timekeeping/retirement/detached_check_reissue_service_spec.rb",
    "Timekeeping::Retirement::DetachedFinancialCorrectionService#record_void_proof!" =>
      "spec/services/timekeeping/retirement/detached_financial_correction_service_spec.rb",
    "Timekeeping::Retirement::StopPaymentRenewalService" => "spec/requests/api/v1/admin/detached_check_corrections_spec.rb",
    "DetachedInstrumentRetirementPolicy (void, reprint, PDFs, renumbering)" => "spec/requests/api/v1/admin/detached_check_corrections_spec.rb"
  }.freeze

  describe "the inventory" do
    it "lists every method that writes check rows, with its write sites" do
      expect(CheckWriterScan.writers).to eq(writers.transform_values(&:first))
    end

    it "names, for each writer, a spec that runs it under the guard, or why it doesn't lock" do
      writers.each do |writer, (_sites, proof)|
        if proof.end_with?("_spec.rb")
          source = Rails.root.join(proof).read
          expect(source).to match(/RSpec\.describe .*:check_write_guard/), "#{proof} (proof for #{writer}) isn't run under the guard"
        else
          expect(proof).to match(/\A[A-Z].{20,}\.\z/), "#{writer} needs its reason"
        end
      end
      legacy_work_entry_points.merge(detached_retirement_entry_points).each do |entry_point, proof|
        expect(Rails.root.join(proof).read).to match(/RSpec\.describe .*:check_write_guard/), "#{proof} (proof for #{entry_point}) isn't run under the guard"
      end
      dynamic_writers.each do |writer, proof|
        path, name = writer.split("#")
        expect(CheckWriterScan.methods_in(Rails.root.join(path).to_s)).to have_key(name)
        expect(Rails.root.join(proof).read).to match(/RSpec\.describe .*:check_write_guard/), "#{proof} (proof for #{writer}) isn't run under the guard"
      end
    end

    it "sees a write in each form the scan covers" do
      found = CheckWriterScan.writers
      # check.save, @check.destroy! and check.check_number = are counted.
      expect(found["app/controllers/api/v1/admin/non_employee_checks_controller.rb#create"]).to eq(3)
      expect(found["app/controllers/api/v1/admin/non_employee_checks_controller.rb#destroy"]).to eq(1)
      expect(found).not_to have_key("app/services/fulfillment_steps/live_signals.rb#payroll_checks")
    end
  end

  describe "under the guard", type: :request do
    before { ensure_verified_test_tax_years(2026) }

    let!(:company) { create(:company, next_check_number: 7000, check_stock_type: "bottom_check") }
    let!(:admin) { User.create!(company: company, email: "writers-admin@example.com", name: "Writers Admin", role: "admin", active: true) }
    let(:employee) { create(:employee, company: company) }

    def writers_seen(writes)
      writes.map { |write| CheckWriterScan.method_at(write.frame) }.uniq
    end

    # Watches by hand, so the file's guard stays out of the way.
    it "flags a check-row write made without the lock", check_write_guard: false do
      item = create(:payroll_item, :with_check, pay_period: create(:pay_period, :committed, company: company), employee: employee,
        check_number: "7100", net_pay: 500, gross_pay: 600, total_deductions: 100)
      allow(CheckWriteLock).to receive(:lock!).and_return(true)

      writes = CheckWriteGuard.watch do
        CheckNumberCorrectionService.new(payroll_item: item, new_check_number: "6990", actor: admin, reason: "Matched the stock").call
      end

      expect(CheckWriteGuard.unlocked(writes)).to include(a_string_starting_with("app/services/check_number_correction_service.rb"))
    end

    # Watches by hand, so the file's guard stays out of the way.
    it "flags a company lock taken again in a stronger mode in one transaction", check_write_guard: false do
      upgrades = []
      CheckWriteGuard.watch(upgrades: upgrades) do
        ApplicationRecord.transaction(requires_new: true) do
          Timekeeping::Cutover::LiveLegacyWork.with_company_lock(company) do
            CheckWriteLock.lock!(company_id: company.id)
          end
        end
      end

      expect(CheckWriteGuard.upgraded(upgrades)).to include(a_string_including("companies ##{company.id} FOR SHARE -> FOR UPDATE"))
    end

    it "takes LiveLegacyWork's company lock inside the check write lock without locking the company again" do
      statements = []
      counter = ->(*, payload) { statements << payload[:sql] if payload[:sql].match?(/FROM "companies".* FOR /m) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        ApplicationRecord.transaction(requires_new: true) do
          CheckWriteLock.lock!(company_id: company.id)
          Timekeeping::Cutover::LiveLegacyWork.with_company_lock(company) do
            expect(Timekeeping::Cutover::LiveLegacyWork.company_locked?(company)).to be(true)
          end
        end
      end

      expect(statements.size).to eq(1)
      expect(statements.first).to include("FOR UPDATE")
    end

    it "edits a draft paycheck's number and date under the lock" do
      period = create(:pay_period, company: company, status: "draft")
      item = create(:payroll_item, pay_period: period, employee: employee, check_number: "7200", gross_pay: 600, net_pay: 500)

      writes = CheckWriteGuard.watch do
        patch "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}",
          params: { payroll_item: { check_number: "7201", check_date: period.pay_date.iso8601 } }, as: :json
      end

      expect(response).to have_http_status(:ok), response.body
      expect(item.reload.check_number).to eq("7201")
      expect(writers_seen(writes)).to include("app/controllers/api/v1/admin/payroll_items_controller.rb#update")
      expect(CheckWriteGuard.unlocked(writes)).to be_empty
    end

    it "numbers paychecks at commit under the lock" do
      period = create(:pay_period, :approved, company: company,
        start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 19))
      create(:payroll_item, pay_period: period, employee: employee, gross_pay: 800, net_pay: 660, withholding_tax: 80,
        social_security_tax: 49.60, medicare_tax: 11.60, total_deductions: 141.20, check_number: nil)

      writes = CheckWriteGuard.watch { post "/api/v1/admin/pay_periods/#{period.id}/commit" }

      expect(response).to have_http_status(:ok), response.body
      expect(writers_seen(writes)).to include("app/models/company.rb#assign_check_numbers!",
        "app/services/pay_period_lifecycle_service.rb#assign_check_numbers!")
      expect(CheckWriteGuard.unlocked(writes)).to be_empty
    end

    it "reissues a detached legacy AIRE check with bank proof under the lock", :detached_check_corrections do
      check = build_legacy_check!(company: company, check_number: "7400")
      enable_detached_gate!

      writes = CheckWriteGuard.watch do
        post "/api/v1/admin/payroll_items/#{check.item.id}/detached_check_corrections/reissue",
          params: stop_payment_params(check), as: :json
      end

      expect(response).to have_http_status(:created), response.body
      expect(writers_seen(writes)).to include("app/services/timekeeping/retirement/detached_check_reissue_service.rb#reissue!")
      expect(CheckWriteGuard.unlocked(writes)).to be_empty
    end

    it "creates, renumbers and deletes a standalone check under the lock" do
      period = create(:pay_period, company: company)
      allow_any_instance_of(Api::V1::Admin::NonEmployeeChecksController).to receive(:current_company_id).and_return(company.id)

      writes = CheckWriteGuard.watch do
        post "/api/v1/admin/non_employee_checks", params: { non_employee_check: {
          pay_period_id: period.id, payable_to: "Island Vendor", amount: 125.50, check_type: "vendor", memo: "Office supplies"
        } }, as: :json
        check_id = response.parsed_body.dig("non_employee_check", "id") || NonEmployeeCheck.where(company: company).last.id
        # Below the next check number, so the save doesn't ask to move it.
        patch "/api/v1/admin/non_employee_checks/#{check_id}",
          params: { **reviewed_check_params(NonEmployeeCheck.find(check_id)), non_employee_check: { check_number: "6901" } }, as: :json
        expect(response).to have_http_status(:ok), response.body
        delete "/api/v1/admin/non_employee_checks/#{check_id}"
      end

      expect(response).to have_http_status(:success), response.body
      expect(writers_seen(writes)).to include(
        "app/controllers/api/v1/admin/non_employee_checks_controller.rb#create",
        "app/controllers/api/v1/admin/non_employee_checks_controller.rb#update",
        "app/controllers/api/v1/admin/non_employee_checks_controller.rb#destroy"
      )
      expect(CheckWriteGuard.unlocked(writes)).to be_empty
    end
  end
end
