# frozen_string_literal: true

require "rails_helper"

# What has to hold before PAYROLL_SOURCE_HOLD_RULE is turned on:
#
# 1. A confirmation is refused, and records nothing, when a shift, a paycheck
#    or the whole payroll changed or was reversed after the hours were shown.
# 2. Replace check stays open during a hold, and the check it makes can't be
#    printed, downloaded, handed out or reissued by any route until the hold
#    is cleared.
RSpec.describe "Payroll time hold, ready to turn on", type: :request do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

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

      confirm!([ employee ], digest: digest)

      expect([ response.status, response.parsed_body["code"] ]).to eq([ 409, "payroll_time_already_confirmed" ])
      expect(response.parsed_body["error"]).not_to match(/reload|refresh/i)
      expect(PayrollSourceSeal.where(pay_period_id: period.id).count).to eq(1)
      expect(status_of(period).fetch("confirmation")).to include("confirmed_by_name" => org_admin.name)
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

    # Every request that can turn this paycheck into money or a payable PDF.
    def money_routes(period, item, deposit)
      fingerprint = in_company { item.reload.issue_fingerprint }
      handed_out = { delivered_on: "2026-11-18", delivery_method: "hand_delivery", attestation: true }
      {
        "one check's PDF" => -> { get "/api/v1/admin/payroll_items/#{item.id}/check" },
        "the batch PDF" => -> { post "/api/v1/admin/pay_periods/#{period.id}/checks/batch_pdf" },
        "a check package" => lambda {
          post "/api/v1/admin/pay_periods/#{period.id}/check_print_runs", params: { payroll_item_ids: [ item.id ], starting_slot: 1,
            printer_profile_id: printer_profile.id, printer_profile_lock_version: printer_profile.lock_version }
        },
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
          money_routes(period, item, deposit).each do |name, request|
            request.call
            expect(response.status).to be_in([ 409, 422 ]), "#{name} answered #{response.status}"
            expect(response.media_type).to eq("application/json"), name
            expect(response.parsed_body["error"]).to include(PayrollSourceFreshness.release_blocker(period)), "#{name}: #{response.body}"
          end
          expect(paid_events([ item, deposit ]).count).to eq(earlier)
          expect(CheckPrintRun.where(pay_period_id: period.id)).to be_empty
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
            expect(response.parsed_body.fetch("meta")).not_to have_key("hold_rule")
          end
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
            "/api/v1/admin/non_employee_checks/#{payment.id}/check_pdf?expected_check_number=9050&expected_version=#{CGI.escape(payment.review_version.to_s)}"
          ].map { |path| get(path) }
        ).to eq([ who == "another company" ? 404 : 403 ] * 3), who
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
end
