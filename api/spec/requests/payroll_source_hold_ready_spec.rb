# frozen_string_literal: true

require "rails_helper"

# What has to hold before PAYROLL_SOURCE_HOLD_RULE is turned on:
#
# 1. A confirmation is refused, and records nothing, when a shift, a paycheck
#    or the whole payroll changed or was reversed after the hours were shown.
# 2. Replace check stays open during a hold, and the check it makes can't be
#    printed, downloaded, handed out or reissued by any route until the hold
#    is cleared.
# 3. A tax or other payment of that payroll can't be recorded as printed or
#    paid either, by any route, and can still be voided.
RSpec.describe "Payroll time hold, ready to turn on", type: :request do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:org_admin) { create(:user, company: company, organization: organization, role: "org_admin", name: "Olive Orgadmin") }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:employee) { native_employee!(company) }
  let(:depositor) { native_employee!(company, first_name: "Dee", last_name: "Deposit") }
  let(:left_off) { native_employee!(company, first_name: "Lani", last_name: "Leftoff") }
  let(:activation) { native_activation!(company, admin) }

  around do |example|
    previous = ENV.fetch(PayrollSourceFreshness::HOLD_RULE_ENV, nil)
    ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = "on"
    example.run
  ensure
    previous.nil? ? ENV.delete(PayrollSourceFreshness::HOLD_RULE_ENV) : ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = previous
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
    allow_any_instance_of(ApplicationController).to receive(:current_user) { org_admin }
    allow_any_instance_of(ApplicationController).to receive(:current_company_id).and_return(company.id)
    allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def shift!(person, date)
    native_shift!(company: company, subject: clock_subject!(company, person), activation: activation, work_date: date)
  end

  # One paper check and one direct deposit.
  def committed_run!
    depositor
    calculated_native_period!(company: company, employee: employee, actor: admin).tap do |run|
      in_company do
        run.payroll_items.create!(company: company, employee: depositor, employment_type: "hourly", pay_rate: 20,
          hours_worked: 30, payment_delivery_method: "direct_deposit").calculate!
        lifecycle(run, admin).approve!
        lifecycle(run.reload, admin).commit!
      end
      @before_hold&.call(run.reload)
    end.reload
  end

  def status_of(period) = in_company { PayrollSourceFreshness.new(PayPeriod.find(period.id)).status_payload }

  describe "confirming after something changed" do
    let(:period) do
      left_off
      committed_run!
    end

    def confirm!(people, digest:)
      post "/api/v1/admin/pay_periods/#{period.id}/source_freshness/confirmation", as: :json, params: {
        expected_source_digest: digest, reason: "Checked the timesheets against the paid hours",
        idempotency_key: "confirm-#{SecureRandom.hex(6)}",
        decisions: people.map { |person| { employee_id: person.id, decision: "already_paid" } }
      }
    end

    def void_payroll!
      in_company do
        PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
          pay_period: PayPeriod.find(period.id), actor: org_admin, reason: "Entered for the wrong dates")
      end
    end

    def expect_refused(code)
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 409, code ]), response.body
      expect(response.parsed_body["error"]).not_to match(/reload|refresh/i)
      expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
      expect(AuditLog.where(action: "payroll_source.release_confirmed")).to be_empty
    end

    it "refuses when a shift was corrected after the hours were shown, and then shows the corrected hours" do
      period
      shift = shift!(employee, Date.new(2026, 11, 10))
      digest = status_of(period).fetch("expected_source_digest")
      apply_shift_correction!(company: company, shift: shift, activation: activation, actor: admin, worked_hours: 5)

      confirm!([ employee ], digest: digest)

      expect_refused("payroll_source_changed_again")
      expect(status_of(period).fetch("confirmation_workers").sole).to include("clocked_hours" => "5.0")
    end

    it "refuses when a paycheck was reversed after the hours were shown, and then shows it paid nothing" do
      period
      shift!(employee, Date.new(2026, 11, 10))
      digest = status_of(period).fetch("expected_source_digest")
      in_company do
        item = period.payroll_items.find_by!(employee_id: employee.id)
        ReversePaycheckService.call(payroll_item: item, actor: org_admin, reason: "Paid to the wrong person")
      end

      confirm!([ employee ], digest: digest)

      expect_refused("payroll_source_changed_again")
      expect(status_of(period).fetch("confirmation_workers").sole).to include("on_this_payroll" => false, "paid_hours" => "0.0")
    end

    it "refuses when the payroll was voided after the hours were shown" do
      period
      shift!(employee, Date.new(2026, 11, 10))
      digest = status_of(period).fetch("expected_source_digest")
      void_payroll!

      confirm!([ employee ], digest: digest)

      expect_refused("payroll_voided")
      expect(status_of(period)).to include("confirm_allowed" => false)
    end

    it "refuses a voided payroll even when nobody listed had a paycheck on it" do
      period
      shift!(left_off, Date.new(2026, 11, 10))
      digest = status_of(period).fetch("expected_source_digest")
      void_payroll!

      confirm!([ left_off ], digest: digest)

      expect_refused("payroll_voided")
      # Nor with the code read again after the void.
      confirm!([ left_off ], digest: status_of(period).fetch("expected_source_digest"))
      expect_refused("payroll_voided")
    end

    it "gives a second person one plain sentence and the first person's answer" do
      period
      shift!(employee, Date.new(2026, 11, 10))
      digest = status_of(period).fetch("expected_source_digest")
      confirm!([ employee ], digest: digest)
      expect(response).to have_http_status(:ok)

      second = create(:user, company: company, organization: organization, role: "org_admin", name: "Sam Secondadmin")
      allow_any_instance_of(ApplicationController).to receive(:current_user) { second }
      confirm!([ employee ], digest: digest)

      expect([ response.status, response.parsed_body["code"] ]).to eq([ 409, "payroll_time_already_confirmed" ])
      expect(response.parsed_body["error"]).not_to match(/reload|refresh/i)
      expect(PayrollSourceSeal.where(pay_period_id: period.id).count).to eq(1)
      expect(status_of(period).fetch("confirmation")).to include("confirmed_by_name" => "Olive Orgadmin")
    end
  end

  # How each hold the rule can put on a committed payroll comes about.
  HOLD_SETUPS = {
    "payroll_source_unconfirmed" => lambda do |spec|
      spec.committed_run!.tap { spec.shift!(spec.employee, Date.new(2026, 11, 10)) }
    end,
    "payroll_source_changed" => lambda do |spec|
      spec.shift!(spec.employee, Date.new(2026, 11, 5))
      spec.committed_run!.tap { spec.shift!(spec.employee, Date.new(2026, 11, 10)) }
    end,
    "payroll_source_missing_seal" => lambda do |spec|
      spec.committed_run!.tap do |run|
        spec.in_company { run.payroll_items.update_all(timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE) }
        spec.clock_subject!(spec.company, spec.employee)
      end
    end
  }.freeze

  describe "Replace check during a hold" do
    let(:printer_profile) do
      PrinterProfile.create!(organization: organization, name: "Payroll Room Printer", check_stock_type: company.check_stock_type,
        check_offset_x: 0, check_offset_y: 0)
    end

    def replace!(item, hours:)
      post "/api/v1/admin/payroll_items/#{item.id}/replace_check", as: :json, params: {
        corrected_inputs: { hours_worked: hours }, reason: "Hours were typed wrong",
        expected_check_number: item.check_number
      }
    end

    # A package holding this check, saved before the hold began.
    def saved_package!(period, item)
      bytes = "%PDF-1.4 saved before the hold"
      allow(R2StorageService).to receive(:new).and_return(instance_double(R2StorageService, download: bytes))
      in_company do
        CheckPrintRun.create!(company: company, pay_period: period, created_by: admin, status: "confirmed",
          check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 1,
          manifest: [ { "source_type" => "payroll_item", "source_id" => item.id, "check_number" => item.check_number,
            "amount" => item.net_pay.to_s } ],
          storage_key: "check-print-runs/hold-ready-spec.pdf", filename: "hold-ready-spec.pdf", sha256: Digest::SHA256.hexdigest(bytes),
          byte_size: bytes.bytesize, generated_at: 1.hour.ago, confirmed_at: 1.hour.ago, confirmed_by: admin)
      end
    end

    # Every request that can turn this paycheck into money or a payable PDF.
    def money_routes(period, item, deposit, package)
      fingerprint = in_company { item.reload.issue_fingerprint }
      handed_out = { delivered_on: "2026-11-18", delivery_method: "hand_delivery", attestation: true }
      {
        "one check's PDF" => -> { get "/api/v1/admin/payroll_items/#{item.id}/check" },
        "the batch PDF" => -> { post "/api/v1/admin/pay_periods/#{period.id}/checks/batch_pdf" },
        "a check package" => lambda {
          post "/api/v1/admin/pay_periods/#{period.id}/check_print_runs", params: { payroll_item_ids: [ item.id ], starting_slot: 1,
            printer_profile_id: printer_profile.id, printer_profile_lock_version: printer_profile.lock_version }
        },
        "a check package made in the background" => lambda {
          perform_enqueued_jobs do
            post "/api/v1/admin/pay_periods/#{period.id}/check_print_generations", params: { idempotency_key: "during-the-hold",
              payroll_item_ids: [ item.id ], non_employee_check_ids: [], starting_slot: 1,
              printer_profile_id: printer_profile.id, printer_profile_lock_version: printer_profile.lock_version }
          end
        },
        "a package saved before the hold" => -> { get "/api/v1/admin/check_print_runs/#{package.id}/pdf" },
        "mark one printed" => -> { post "/api/v1/admin/payroll_items/#{item.id}/check/mark_printed" },
        "mark all printed" => -> { post "/api/v1/admin/pay_periods/#{period.id}/checks/mark_all_printed" },
        "mark one handed out" => lambda {
          post "/api/v1/admin/payroll_items/#{item.id}/check/mark_delivered", params: handed_out.merge(
            expected_check_number: item.check_number, expected_net_pay: item.net_pay.to_s, expected_fingerprint: fingerprint)
        },
        "mark several handed out" => lambda {
          post "/api/v1/admin/pay_periods/#{period.id}/checks/mark_all_delivered", as: :json, params: handed_out.merge(
            checks: [ { payroll_item_id: item.id, check_number: item.check_number, net_pay: item.net_pay.to_s, fingerprint: fingerprint } ])
        },
        "reissue" => lambda {
          post "/api/v1/admin/payroll_items/#{item.id}/reprint",
            params: { expected_check_number: item.check_number, reason: "Check was damaged in the printer" }
        },
        "confirm the bank sent a deposit" => lambda {
          post "/api/v1/admin/payroll_items/#{deposit.id}/direct_deposit/confirm_payment",
            params: { settled_on: "2026-11-18", bank_reference: "BATCH-100", attestation: true }
        }
      }
    end

    def paid_events(items)
      CheckEvent.where(payroll_item_id: items.map(&:id), event_type: %w[prepared printed delivered reprinted batch_downloaded])
    end

    HOLD_SETUPS.each do |code, setup|
      [ false, true ].each do |printed|
        it "fixes the amount under #{code} on a check #{printed ? 'already printed' : 'not printed yet'}, and lets no money out" do
          period = setup.call(self)
          item = period.payroll_items.find_by!(employee_id: employee.id)
          deposit = period.payroll_items.find_by!(employee_id: depositor.id)
          # Printed before the hold began.
          in_company { item.update_columns(check_printed_at: 1.hour.ago, check_print_count: 1) } if printed
          before_number = item.reload.check_number
          before_net = item.net_pay
          expect(PayrollSourceFreshness.release_hold(period)).to include(code: code)

          replace!(item, hours: 44)

          expect(response).to have_http_status(:ok), response.body
          item.reload
          expect(item.net_pay).to be > before_net
          expect(item.check_printed_at).to be_nil
          printed ? expect(item.check_number).not_to(eq(before_number)) : expect(item.check_number).to(eq(before_number))
          expect(in_company { PayrollSourceFreshness.release_hold(PayPeriod.find(period.id)) }).to include(code: code)

          earlier = paid_events([ item, deposit ]).count
          number = item.check_number
          package = saved_package!(period, item)
          money_routes(period, item, deposit, package).each do |name, request|
            request.call
            # A background package is accepted first, then refused by its job.
            if response.status == 202
              generation = in_company { CheckPrintGeneration.where(pay_period_id: period.id).sole }
              expect(generation).to have_attributes(status: "failed", error_code: "source_changed", check_print_run_id: nil), name
              expect(generation.error_message).to include(PayrollSourceFreshness.release_blocker(period)), name
              next
            end
            expect(response.status).to be_in([ 409, 422 ]), "#{name} answered #{response.status}"
            expect(response.media_type).to eq("application/json"), name
            expect(response.parsed_body["error"]).to include(PayrollSourceFreshness.release_blocker(period)), "#{name}: #{response.body}"
          end
          expect(paid_events([ item, deposit ]).count).to eq(earlier)
          expect(CheckPrintGeneration.where(pay_period_id: period.id).count).to eq(1)
          expect(CheckPrintRun.where(pay_period_id: period.id)).to contain_exactly(package)
          expect(item.reload).to have_attributes(check_number: number, check_printed_at: nil, check_prepared_at: nil)
          expect(deposit.reload.direct_deposit_payment_confirmation).to be_nil
        end
      end
    end

    it "prints the replacement once the hold is cleared" do
      period = HOLD_SETUPS.fetch("payroll_source_unconfirmed").call(self)
      item = period.payroll_items.find_by!(employee_id: employee.id)
      replace!(item, hours: 44)
      expect(response).to have_http_status(:ok)

      current = status_of(period)
      post "/api/v1/admin/pay_periods/#{period.id}/source_freshness/confirmation", as: :json, params: {
        expected_source_digest: current.fetch("expected_source_digest"), reason: "Checked the timesheets against the paid hours",
        idempotency_key: "after-replace-1", decisions: [ { employee_id: employee.id, decision: "already_paid" } ]
      }
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/admin/payroll_items/#{item.id}/check"
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
    end
  end

  describe "what the pages are told about a hold" do
    let(:payment) do
      in_company do
        NonEmployeeCheck.create!(company:, pay_period: @period, created_by: admin, check_number: "9050", amount: 125,
          payable_to: "Treasurer of Guam", check_type: "tax_deposit", payment_method: "check", payment_date: @period.pay_date)
      end
    end

    def register_rows
      get "/api/v1/admin/check_register", params: { from: "2026-01-01", to: "2026-12-31", page: 1 }
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.dig("check_register", "rows")
    end

    def tax_check_answers
      shown = { expected_check_number: payment.check_number, expected_version: payment.reload.review_version }
      get "/api/v1/admin/non_employee_checks/#{payment.id}/check_pdf", params: shown
      single = [ response.status, response.parsed_body ]
      post "/api/v1/admin/non_employee_checks/batch_pdf", as: :json, params: { ids: [ payment.id ],
        reviewed: [ { id: payment.id, check_number: payment.check_number, version: payment.review_version } ] }
      [ single, [ response.status, response.parsed_body ] ]
    end

    def paycheck = @period.payroll_items.find_by!(employee_id: employee.id)

    def checks_list
      get "/api/v1/admin/pay_periods/#{@period.id}/checks"
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body
    end

    HOLD_SETUPS.each do |code, setup|
      it "gives the paychecks list the payroll's own hold under #{code}, and none on a voided check" do
        @period = setup.call(self)
        in_company { paycheck.void!(user: admin, reason: "Check was damaged in the printer") }

        list = checks_list

        expect(list.fetch("meta")).to include("hold_rule" => "on", "payment_hold_code" => code)
        expect(list.fetch("checks").sole).to include("voided" => true, "source_payment_hold_code" => nil)
        # A voided check's copy still opens.
        get "/api/v1/admin/payroll_items/#{paycheck.id}/check"
        expect([ response.status, response.media_type ]).to eq([ 200, "application/pdf" ])
      end
    end

    it "gives the list no hold when nothing holds the payroll, and names none on any other refusal" do
      @period = committed_run!
      expect(checks_list.fetch("meta")).to include("hold_rule" => "on")
      expect(checks_list.fetch("meta")).not_to have_key("payment_hold_code")

      in_company { paycheck.update_columns(check_number: nil) }
      get "/api/v1/admin/payroll_items/#{paycheck.id}/check"
      expect([ response.status, response.parsed_body.keys ]).to eq([ 422, [ "error" ] ])
    end

    HOLD_SETUPS.each do |code, setup|
      it "names #{code} and its payroll on the register, the paychecks list and a tax check's refusal" do
        @period = setup.call(self)
        payment

        rows = register_rows
        expect(rows.size).to eq(2)
        expect(rows).to all(include("payment_hold_code" => code, "pay_period_id" => @period.id))
        %w[checks check_print_queue].each do |list|
          get "/api/v1/admin/pay_periods/#{@period.id}/#{list}"
          expect(response.parsed_body.fetch("meta")).to include("hold_rule" => "on")
        end
        get "/api/v1/admin/payroll_items/#{paycheck.id}/check"
        expect([ response.status, response.parsed_body ]).to eq([ 422, { "error" => PayrollSourceFreshness.release_blocker(@period),
          "code" => code, "pay_period_id" => @period.id } ])
        expect(tax_check_answers).to all(eq([ 422, { "error" => PayrollSourceFreshness.release_blocker(@period), "code" => code,
          "pay_period_id" => @period.id } ]))
      end

      it "answers as before for the same payroll with the rule off or in shadow" do
        @period = setup.call(self)
        payment
        %w[off shadow].each do |mode|
          ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = mode
          expect(register_rows.flat_map(&:keys)).not_to include("payment_hold_code")
          %w[checks check_print_queue].each do |list|
            get "/api/v1/admin/pay_periods/#{@period.id}/#{list}"
            expect(response.parsed_body.fetch("meta").keys).not_to include("hold_rule", "payment_hold_code")
          end
          get "/api/v1/admin/payroll_items/#{paycheck.id}/check"
          expect([ response.status, response.parsed_body ]).to eq([ 422, { "error" => PayrollSourceFreshness.release_blocker(@period) } ])
          expect(tax_check_answers).to all(eq([ 422, { "error" => PayrollSourceFreshness.release_blocker(@period) } ]))
        end
      end
    end

    it "tells another company's staff, a view-only client and an employee nothing" do
      @period = HOLD_SETUPS.fetch("payroll_source_unconfirmed").call(self)
      payment
      other = create(:company, organization: organization)
      # The demo company takes logins only from its approved addresses.
      allow(DemoOutbound).to receive(:listed?).and_return(true)
      # The demo company can't create this login itself, so it is moved in.
      worker = create(:user, company: other, organization: organization, role: "employee").tap { |user| user.update_columns(company_id: company.id) }
      people = {
        "another company" => [ create(:user, company: other, organization: organization, role: "admin"), other ],
        "a view-only client" => [ create(:user, company: company, organization: organization, role: "client", client_access_level: "viewer",
          email: "casey.client@native-freshness.example"), company ],
        "an employee" => [ worker, company ]
      }
      people.each do |who, (person, active)|
        allow_any_instance_of(ApplicationController).to receive(:current_user) { person }
        allow_any_instance_of(ApplicationController).to receive(:current_company_id).and_return(active.id)
        expect(
          [
            "/api/v1/admin/pay_periods/#{@period.id}/checks",
            "/api/v1/admin/pay_periods/#{@period.id}/check_print_queue",
            "/api/v1/admin/non_employee_checks/#{payment.id}/check_pdf?expected_check_number=9050&expected_version=#{CGI.escape(payment.review_version.to_s)}",
            "/api/v1/admin/payroll_items/#{paycheck.id}/check"
          ].map { |path| get(path) }
        ).to eq([ who == "another company" ? 404 : 403 ] * 4), who
        # Another company's staff can open their own register, and it is empty.
        who == "another company" ? expect(register_rows).to(eq([])) : expect(get("/api/v1/admin/check_register")).to(eq(403))
      end
    end

    it "leaves the register alone when nothing holds the payroll, and for a check already handed out" do
      @period = committed_run!
      expect(register_rows.flat_map(&:keys)).not_to include("payment_hold_code")

      item = @period.payroll_items.find_by!(employee_id: employee.id)
      in_company do
        item.mark_printed!(user: admin)
        item.reload.mark_delivered!(user: admin, delivered_on: "2026-11-18", delivery_method: "hand_delivery", attestation: true,
          expected_check_number: item.check_number, expected_net_pay: item.net_pay.to_s, expected_fingerprint: item.issue_fingerprint)
      end
      shift!(employee, Date.new(2026, 11, 10))
      expect(register_rows.sole).to include("issue_state" => "issued")
      expect(register_rows.sole).not_to have_key("payment_hold_code")
    end
  end

  describe "Recording tax and other payments during a hold" do
    let(:record_later) { "If you already sent this payment, record it once the hold is cleared." }

    def payment!(run, number: nil, **attributes)
      in_company do
        NonEmployeeCheck.create!(company:, pay_period: run, created_by: admin, check_number: number, amount: 125, payable_to: "Treasurer of Guam",
          check_type: "tax_deposit", payment_method: number ? "check" : "eftps", payment_date: Date.new(2026, 11, 20), **attributes)
      end
    end

    def shown(check) = { expected_check_number: check.reload.check_number.to_s, expected_version: check.review_version }

    def answer = [ response.status, response.parsed_body ]

    def mark_printed(check)
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed", params: shown(check), as: :json
      answer
    end

    def mark_all_printed(*checks)
      reviewed = checks.map { |check| { id: check.id, check_number: check.reload.check_number, version: check.review_version } }
      post "/api/v1/admin/non_employee_checks/mark_all_printed", params: { ids: checks.map(&:id), reviewed: }, as: :json
      answer
    end

    def mark_paid(check)
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_paid", as: :json,
        params: { **shown(check), payment_date: "2026-11-18", confirmation_number: ("CONF-100" if check.payment_method == "eftps") }
      answer
    end

    # Payroll liabilities of this run as one receipt's breakdown.
    def record_receipt(run)
      in_company do
        unless ModuleSwitch.on?(company, RemittanceSettlement::SWITCH_KEY)
          ModuleSwitch.turn_on!(company, RemittanceSettlement::SWITCH_KEY, actor: org_admin, expected_id: nil,
            checks: { "payer" => "Synthetic payer approved" })
        end
      end
      entry = in_company { PayrollLiabilityEntry.where(company:).order(:id).find { |row| row.payroll_liability_posting.pay_period_id == run.id } }
      amount = in_company do
        PayrollLiabilityEntry.where(company:, payroll_liability_posting_id: entry.payroll_liability_posting_id, authority: entry.authority,
          category: entry.category).sum(:amount).to_s
      end
      post "/api/v1/admin/remittance_recording", as: :json, params: { settlement: {
        authority: entry.authority, payer: "client", payer_name: "Example Payer", amount:, settled_on: "2026-11-18", method: "ach",
        reference: "EXAMPLE-#{SecureRandom.hex(3)}", evidence_kind: "electronic_confirmation", idempotency_key: SecureRandom.uuid,
        intended_allocation: [ { pay_period_id: run.id, category: entry.category, amount: } ]
      } }
      answer
    end

    def catch_up = CheckCatchUps::Workflow.new(company:, actor: admin)

    HOLD_SETUPS.each do |code, setup|
      it "refuses printed and paid whole under #{code}, and leaves voiding and payments with no payroll alone" do
        period = setup.call(self)
        paper = payment!(period, number: "9050")
        printed = payment!(period, number: "9051", printed_at: 1.hour.ago, print_count: 1)
        electronic = payment!(period)
        unrelated = payment!(nil, number: "9052")
        payments = [ paper, printed, electronic, unrelated ]
        before = payments.map { |payment| payment.reload.attributes }
        refusal = [ 422, { "error" => "#{PayrollSourceFreshness.release_blocker(period)} #{record_later}", "code" => code,
          "pay_period_id" => period.id } ]

        expect(mark_printed(paper)).to eq(refusal)
        # One held check refuses the whole batch: the other isn't printed either.
        expect(mark_all_printed(unrelated, paper)).to eq(refusal)
        expect(mark_paid(printed)).to eq(refusal)
        expect(mark_paid(electronic)).to eq(refusal)
        expect(record_receipt(period)).to eq(refusal)

        expect(payments.map { |payment| payment.reload.attributes }).to eq(before)
        expect(NonEmployeeCheck.where(company:).count).to eq(payments.size)
        expect(RemittanceSettlement.where(company:)).to be_empty
        expect(AuditLog.where(action: %w[non_employee_checks#paid non_employee_checks#printed remittance_settlements#recorded])).to be_empty

        expect(mark_all_printed(unrelated)).to eq([ 200, { "marked_printed" => 1 } ])
        expect(mark_paid(unrelated).first).to eq(200)
        post "/api/v1/admin/non_employee_checks/#{printed.id}/void_check", as: :json,
          params: { expected_check_number: "9051", reason: "Check was damaged in the printer" }
        expect(response).to have_http_status(:ok), response.body
        expect(printed.reload).to be_voided
      end

      it "keeps an old check out of catch-up under #{code}, even one picked before the hold" do
        check = nil
        picked = nil
        @before_hold = lambda do |run|
          check = payment!(run, number: "9050", payable_to: "Example Vendor", check_type: "vendor")
          draft = in_company { catch_up.preview!(cutoff: PayrollBusinessClock.today) }
          picked = in_company { catch_up.save!(preview_id: draft.id, selections: [ { id: check.id } ]) }
        end
        period = setup.call(self)

        expect { in_company { catch_up.execute!(preview_id: picked.id, confirmed_by: "staff", note: "Checked the paper log") } }
          .to raise_error(CheckCatchUps::Workflow::Stale)
        row = in_company { catch_up.preview!(cutoff: PayrollBusinessClock.today) }.rows.sole
        expect(row).to include("id" => check.id, "exclusion" => "payroll_on_hold", "pay_period_id" => period.id)
        expect(check.reload.paid_at).to be_nil

        ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = "off"
        in_company { catch_up.execute!(preview_id: picked.id, confirmed_by: "staff", note: "Checked the paper log") }
        expect(check.reload.paid_at).to be_present
      end

      %w[off shadow].each do |mode|
        it "records them as before under #{code} with the rule #{mode}" do
          period = setup.call(self)
          ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = mode
          expect(PayrollSourceFreshness).not_to receive(:fence_release!)
          paper = payment!(period, number: "9050")
          others = [ payment!(period, number: "9051"), payment!(nil, number: "9052") ]

          expect(mark_printed(paper).first).to eq(200)
          expect(mark_all_printed(*others)).to eq([ 200, { "marked_printed" => 2 } ])
          expect(mark_paid(paper).first).to eq(200)
          expect(mark_paid(payment!(period)).first).to eq(200)
          expect(record_receipt(period).first).to eq(201)
        end
      end
    end

    it "records them once the hold is cleared" do
      period = HOLD_SETUPS.fetch("payroll_source_unconfirmed").call(self)
      paper = payment!(period, number: "9050")
      expect(mark_printed(paper).first).to eq(422)

      post "/api/v1/admin/pay_periods/#{period.id}/source_freshness/confirmation", as: :json, params: {
        expected_source_digest: status_of(period).fetch("expected_source_digest"), reason: "Checked the timesheets against the paid hours",
        idempotency_key: "before-recording-1", decisions: [ { employee_id: employee.id, decision: "already_paid" } ]
      }
      expect(response).to have_http_status(:ok), response.body

      expect(mark_printed(paper).first).to eq(200)
      expect(mark_paid(paper).first).to eq(200)
      expect(record_receipt(period).first).to eq(201)
    end

    it "keeps the exact answer for a payment that is already paid or voided" do
      paid = voided = nil
      @before_hold = lambda do |run|
        paid = payment!(run, number: "9050", printed_at: 1.hour.ago, print_count: 1)
        paid.mark_paid!(actor: admin, payment_date: "2026-11-18")
        voided = payment!(run, number: "9051")
        voided.void!(reason: "Check was damaged in the printer")
      end
      HOLD_SETUPS.fetch("payroll_source_unconfirmed").call(self)

      expect { expect(mark_paid(paid).first).to eq(200) }.not_to(change { paid.reload.attributes })
      expect(mark_printed(voided)).to eq([ 422, { "error" => "Cannot print a voided check" } ])
      expect(mark_paid(voided)).to eq([ 422, { "error" => "Cannot mark a voided payment as paid" } ])
    end

    it "tells another company's staff, a view-only client and an employee nothing" do
      period = HOLD_SETUPS.fetch("payroll_source_unconfirmed").call(self)
      paper = payment!(period, number: "9050")
      other = create(:company, organization: organization)
      allow(DemoOutbound).to receive(:listed?).and_return(true)
      worker = create(:user, company: other, organization: organization, role: "employee").tap { |user| user.update_columns(company_id: company.id) }
      people = {
        "another company" => [ create(:user, company: other, organization: organization, role: "admin"), other ],
        "a view-only client" => [ create(:user, company: company, organization: organization, role: "client", client_access_level: "viewer",
          email: "casey.client@native-freshness.example"), company ],
        "an employee" => [ worker, company ]
      }
      people.each do |who, (person, active)|
        allow_any_instance_of(ApplicationController).to receive(:current_user) { person }
        allow_any_instance_of(ApplicationController).to receive(:current_company_id).and_return(active.id)
        answers = [ mark_printed(paper), mark_all_printed(paper), mark_paid(paper) ]
        # A batch names the checks it couldn't find, as it does with no hold.
        expect(answers.map(&:first)).to eq(who == "another company" ? [ 404, 409, 404 ] : [ 403 ] * 3), "#{who}: #{answers.map(&:first)}"
        expect(answers[1].last.to_json).not_to match(/payroll_source|hold/)
      end
      expect(paper.reload).to have_attributes(printed_at: nil, paid_at: nil)
    end
  end
end
