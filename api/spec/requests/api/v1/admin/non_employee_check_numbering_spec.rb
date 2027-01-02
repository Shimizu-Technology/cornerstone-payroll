require "rails_helper"

# Phase B of Checks & payments: check-number conflicts name what uses the
# number, a blank number is offered a suggestion instead of being assigned
# silently, numbers lock once a check is printed, and a second copy of an
# active payment is asked about first.
RSpec.describe "Non-employee check numbering", :check_write_guard, type: :request do
  let!(:company) { create(:company, next_check_number: 3146) }
  let!(:pay_period) do
    create(:pay_period, company:, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30), pay_date: Date.new(2026, 12, 5))
  end
  let!(:admin_user) do
    User.create!(company:, email: "numbering-admin@example.com", name: "Numbering Admin", role: "admin", active: true)
  end
  let(:grt_params) do
    { payable_to: "Treasurer of Guam", amount: 3156.77, check_type: "grt", payment_method: "check",
      payment_period_type: "month", tax_year: 2026, tax_month: 11, payment_date: "2026-12-18" }
  end

  before do
    allow_any_instance_of(Api::V1::Admin::NonEmployeeChecksController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::NonEmployeeChecksController).to receive(:current_user).and_return(admin_user)
  end

  def create_payment(attrs = {}, **top_level)
    post "/api/v1/admin/non_employee_checks", params: { non_employee_check: grt_params.merge(attrs), **top_level }, as: :json
  end

  def standalone_check(**attrs)
    create(:non_employee_check, company:, pay_period: nil, payment_method: "check", **attrs)
  end

  describe "conflict messages" do
    it "names the live payment that uses the number, by number identity, with a link to open it" do
      existing = standalone_check(check_number: "03145", check_type: "grt", tax_year: 2026, tax_month: 11, amount: 10)

      expect { create_payment({ check_number: "3145", amount: 20 }) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      body = response.parsed_body
      expect(body.fetch("code")).to eq("check_number_conflict")
      expect(body.fetch("error")).to eq("Check number 3145 is already used by the GRT check for November 2026 (#03145). Use a different number.")
      expect(body.fetch("conflict")).to include("kind" => "payment", "live" => true, "source_id" => existing.id,
        "link" => { "path" => "/checks-payments?tab=payments&payment=#{existing.id}", "label" => "Open that check" })
    end

    it "keeps a voided payment's number blocked and says why it can't be reused" do
      voided = standalone_check(check_number: "3109", check_type: "grt", tax_year: 2026, tax_month: 9, amount: 10)
      voided.update!(voided: true, voided_at: Time.zone.parse("2026-10-10 02:00:00"), void_reason: "Misprint")

      expect { create_payment({ check_number: "3109" }) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      conflict = response.parsed_body.fetch("conflict")
      expect(conflict).to include("kind" => "voided_payment", "live" => false)
      expect(response.parsed_body.fetch("error")).to start_with("Check number 3109 belongs to voided check #3109 (GRT check for September 2026, voided Oct 10, 2026).")
      expect(response.parsed_body.fetch("error")).to include("can't be used again")
    end

    it "names the paycheck and pay run that use the number" do
      employee = create(:employee, company:)
      create(:payroll_item, pay_period:, employee:, check_number: "3150")

      create_payment({ check_number: "3150" })

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("the paycheck for #{employee.full_name} in the payroll ending Nov 30, 2026 (#3150)")
      expect(response.parsed_body.dig("conflict", "link", "path")).to eq("/pay-periods/#{pay_period.id}")
    end

    it "keeps a voided paycheck's number blocked and names it" do
      employee = create(:employee, company:)
      item = create(:payroll_item, pay_period:, employee:, check_number: "3160")
      CheckEvent.create!(payroll_item: item, company_id: company.id, event_type: "voided", check_number: "3155",
        effective_on: Date.new(2026, 12, 6), user: admin_user, reason: "Lost in mail")

      create_payment({ check_number: "3155" })

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("conflict")).to include("kind" => "voided_paycheck", "live" => false)
      expect(response.parsed_body.fetch("error")).to include("voided check #3155 (paycheck for #{employee.full_name} in the payroll ending Nov 30, 2026, voided Dec 6, 2026)")
    end

    it "keeps a replaced paycheck's number blocked and names it" do
      employee = create(:employee, company:)
      create(:payroll_item, pay_period:, employee:, check_number: "3171", replaced_check_number: "3170")

      create_payment({ check_number: "3170" })

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("conflict")).to include("kind" => "replaced_paycheck", "live" => false)
      expect(response.parsed_body.fetch("error")).to include("replaced check #3170")
    end

    it "names the record on an edit too" do
      existing = standalone_check(check_number: "3001", check_type: "vendor", payment_period_type: "none", payable_to: "Island Supply")
      check = standalone_check(check_number: nil, check_type: "vendor", payment_period_type: "none")

      patch "/api/v1/admin/non_employee_checks/#{check.id}", params: { **reviewed_check_params(check), non_employee_check: { check_number: "3001" } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("the Vendor check to Island Supply (#3001)")
      expect(response.parsed_body.dig("conflict", "source_id")).to eq(existing.id)
      expect(check.reload.check_number).to be_nil
    end
  end

  describe "suggested next number" do
    it "offers the next free number without reserving it" do
      standalone_check(check_number: "3146")

      get "/api/v1/admin/non_employee_checks/next_check_number"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("suggested_check_number" => "3147", "next_check_number" => 3146)
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "moves the counter one past an accepted suggestion without asking, and audits the move" do
      standalone_check(check_number: "3146")

      expect { create_payment({ check_number: "3147" }, suggested_check_number: "3147") }.to change(NonEmployeeCheck, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(NonEmployeeCheck.last.check_number).to eq("3147")
      expect(company.reload.next_check_number).to eq(3148)
      log = AuditLog.where(action: "checks#next_check_number_advanced", company_id: company.id).last
      expect(log.metadata).to include("next_check_number_before" => 3146, "next_check_number_after" => 3148)
    end

    it "asks again with the new number when the suggestion went stale, and saves nothing" do
      standalone_check(check_number: "3146")

      expect { create_payment({ check_number: "3146" }, suggested_check_number: "3146") }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "check_number_suggestion_changed",
        "seen_check_number" => "3146", "suggested_check_number" => "3147")
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "asks again when someone moved the counter past a free suggestion" do
      company.update!(next_check_number: 3200)

      expect { create_payment({ check_number: "3146" }, suggested_check_number: "3146") }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("suggested_check_number")).to eq("3200")
    end

    it "asks before a typed number above the counter moves it, then saves when confirmed" do
      expect { create_payment({ check_number: "3200" }) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "next_check_number_advance_confirmation_required",
        "current_next_check_number" => 3146, "proposed_next_check_number" => 3201)

      expect {
        create_payment({ check_number: "3200" }, confirm_next_check_number_advance: true,
          expected_next_check_number: 3146, confirmed_next_check_number: 3201)
      }.to change(NonEmployeeCheck, :count).by(1)
      expect(response).to have_http_status(:created)
      expect(company.reload.next_check_number).to eq(3201)
    end

    it "asks before a manual number far above the counter moves it, on create, edit and the worksheet" do
      company.update!(next_check_number: 1041)
      ask = { "code" => "next_check_number_advance_confirmation_required",
              "current_next_check_number" => 1041, "proposed_next_check_number" => 990_902 }

      expect { create_payment({ check_number: "990901" }) }.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include(ask)
      expect(company.reload.next_check_number).to eq(1041)

      check = standalone_check(check_number: nil, check_type: "vendor", payment_period_type: "none", payable_to: "Island Supply")
      patch "/api/v1/admin/non_employee_checks/#{check.id}", params: { **reviewed_check_params(check), non_employee_check: { check_number: "990901" } }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include(ask)
      expect(check.reload.check_number).to be_nil

      allow_any_instance_of(Api::V1::Admin::CheckNumbersController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::CheckNumbersController).to receive(:current_user).and_return(admin_user)
      ensure_verified_test_tax_years(2026)
      pay_period.update!(status: "committed", committed_at: Time.current)
      fit = create(:non_employee_check, company:, pay_period:, payment_method: "check", check_number: nil, check_type: "tax_deposit")
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        changes: [ { source_type: "non_employee_check", source_id: fit.id, **reviewed_worksheet_row(fit), check_number: "990901" } ],
        reason: "Saved from the non-employee Checks worksheet"
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include(ask)
      expect(fit.reload.check_number).to be_nil
      expect(company.reload.next_check_number).to eq(1041)

      create_payment({ check_number: "990901" }, confirm_next_check_number_advance: true,
        expected_next_check_number: 1041, confirmed_next_check_number: 990_902)
      expect(response).to have_http_status(:created)
      expect(company.reload.next_check_number).to eq(990_902)
    end

    it "asks before a typed number that only happens to equal the suggestion moves the counter" do
      expect { create_payment({ check_number: "3146" }) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "next_check_number_advance_confirmation_required",
        "current_next_check_number" => 3146, "proposed_next_check_number" => 3147)
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "asks before a typed number above the counter moves it, even when it is the next free number" do
      standalone_check(check_number: "3146")

      expect { create_payment({ check_number: "3147" }) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("next_check_number_advance_confirmation_required")
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "refuses a stale counter confirmation after the counter moved to the typed number" do
      create_payment({ check_number: "3150" })
      expect(response.parsed_body).to include("current_next_check_number" => 3146, "proposed_next_check_number" => 3151)
      company.update!(next_check_number: 3150)

      expect {
        create_payment({ check_number: "3150" }, confirm_next_check_number_advance: true,
          expected_next_check_number: 3146, confirmed_next_check_number: 3151)
      }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "next_check_number_advance_confirmation_required",
        "current_next_check_number" => 3150, "proposed_next_check_number" => 3151)
      expect(company.reload.next_check_number).to eq(3150)
    end

    it "refuses a kept suggestion sent with a counter confirmation made against an older counter" do
      expect {
        create_payment({ check_number: "3146" }, suggested_check_number: "3146",
          confirm_next_check_number_advance: true, expected_next_check_number: 3100, confirmed_next_check_number: 3101)
      }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("next_check_number_changed")
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "ignores a suggestion sent as something other than digits" do
      create_payment({ check_number: "3146" }, suggested_check_number: [ "3146" ])

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("next_check_number_advance_confirmation_required")
    end

    it "keeps the payment's own creation audit beside the counter audit, which names the payment" do
      create_payment({ check_number: "3146" }, suggested_check_number: "3146")

      expect(response).to have_http_status(:created)
      payment = NonEmployeeCheck.last
      expect(AuditLog.where(action: "non_employee_checks#create", record_id: payment.id.to_s)).to exist
      counter = AuditLog.where(action: "checks#next_check_number_advanced", company_id: company.id).last
      expect(counter.metadata).to include("non_employee_check_id" => payment.id)
    end

    it "names the payment in the counter audit when a confirmed typed number moves the counter" do
      create_payment({ check_number: "3200" }, confirm_next_check_number_advance: true,
        expected_next_check_number: 3146, confirmed_next_check_number: 3201)

      expect(response).to have_http_status(:created)
      payment = NonEmployeeCheck.last
      expect(AuditLog.where(action: "non_employee_checks#create", record_id: payment.id.to_s)).to exist
      counter = AuditLog.where(action: "checks#next_check_number_advanced", company_id: company.id).last
      expect(counter.metadata).to include("non_employee_check_id" => payment.id)
    end

    it "saves a free number below the counter without moving it" do
      create_payment({ check_number: "3001" })

      expect(response).to have_http_status(:created)
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "saves the number without surrounding spaces, keeping leading zeros, on create and edit" do
      create_payment({ check_number: " 3001 " })
      expect(response).to have_http_status(:created)
      check = NonEmployeeCheck.find(response.parsed_body.dig("non_employee_check", "id"))
      expect(check.check_number).to eq("3001")

      patch "/api/v1/admin/non_employee_checks/#{check.id}", params: { **reviewed_check_params(check), non_employee_check: { check_number: " 003002\t" } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(check.reload.check_number).to eq("003002")
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "saves a cleared number as a draft that can't be previewed or printed" do
      expect { create_payment({ check_number: "" }) }.to change(NonEmployeeCheck, :count).by(1)

      draft = NonEmployeeCheck.last
      expect(draft.check_number).to be_nil
      expect(company.reload.next_check_number).to eq(3146)

      get "/api/v1/admin/non_employee_checks/#{draft.id}/check_pdf", params: reviewed_check_params(draft)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Confirm a check number")

      post "/api/v1/admin/non_employee_checks/#{draft.id}/mark_printed",
        params: { expected_check_number: "", expected_version: draft.review_version }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Confirm a check number")
      expect(draft.reload.printed_at).to be_nil
    end

    it "refuses a blank save sent with a counter confirmation made against an older counter" do
      expect {
        create_payment({ check_number: "" }, confirm_next_check_number_advance: true,
          expected_next_check_number: 3100, confirmed_next_check_number: 3101)
      }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("next_check_number_changed")
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "still saves a blank draft sent with a confirmation that matches the counter" do
      expect {
        create_payment({ check_number: "" }, confirm_next_check_number_advance: true,
          expected_next_check_number: 3146, confirmed_next_check_number: 3147)
      }.to change(NonEmployeeCheck, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(company.reload.next_check_number).to eq(3146)
    end

    it "does not number a prepared payroll-liability payment the person left blank" do
      allow(PayrollLiabilityCheckAllocationService).to receive(:allocate!)

      create_payment({ check_number: nil, liability_entry_ids: [ 1 ] })

      expect(response).to have_http_status(:created)
      expect(NonEmployeeCheck.last.check_number).to be_nil
      expect(company.reload.next_check_number).to eq(3146)
    end
  end

  describe "locked numbers" do
    let!(:check) { standalone_check(check_number: "3001", check_type: "vendor", payment_period_type: "none") }

    def renumber(number)
      patch "/api/v1/admin/non_employee_checks/#{check.id}", params: { **reviewed_check_params(check), non_employee_check: { check_number: number } }, as: :json
    end

    it "lets an unprinted, unprepared, unpaid check be cleared to a draft" do
      renumber("")

      expect(response).to have_http_status(:ok)
      expect(check.reload.check_number).to be_nil
    end

    it "refuses clearing a number with a counter confirmation made against an older counter" do
      patch "/api/v1/admin/non_employee_checks/#{check.id}",
        params: { **reviewed_check_params(check), non_employee_check: { check_number: "" }, confirm_next_check_number_advance: true,
                  expected_next_check_number: 3100, confirmed_next_check_number: 3101 }, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("next_check_number_changed")
      expect(check.reload.check_number).to eq("3001")
    end

    it "refuses to clear a prepared check's number but allows renumbering it to match the stock" do
      check.update_columns(prepared_at: Time.current, prepared_source_updated_at: check.updated_at)

      renumber("")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("can't be cleared")
      expect(check.reload.check_number).to eq("3001")

      renumber("3002")
      expect(response).to have_http_status(:ok)
      expect(check.reload.check_number).to eq("3002")
      expect(check.prepared?).to be(false)
    end

    it "refuses to clear or change a printed check's number" do
      check.mark_printed!

      renumber("")
      expect(response).to have_http_status(:unprocessable_entity)
      renumber("3002")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("can't be changed")
      expect(check.reload.check_number).to eq("3001")
    end

    it "saves an unrelated edit on a printed check whose stored number has stray spaces" do
      check.mark_printed!
      check.update_columns(check_number: " 3001 ")
      check.reload

      patch "/api/v1/admin/non_employee_checks/#{check.id}",
        params: { **reviewed_check_params(check), non_employee_check: { check_number: "3001", memo: "Synthetic memo fix" } }, as: :json

      expect(response).to have_http_status(:ok)
      expect(check.reload.memo).to eq("Synthetic memo fix")
    end

    it "saves an unrelated edit on a paid check whose stored number has stray spaces" do
      check.mark_printed!
      check.mark_paid!(actor: admin_user, payment_date: PayrollBusinessClock.today.iso8601)
      check.update_columns(check_number: " 3001 ")
      check.reload

      patch "/api/v1/admin/non_employee_checks/#{check.id}",
        params: { **reviewed_check_params(check), non_employee_check: { check_number: "3001", memo: "Synthetic paid memo" } }, as: :json

      expect(response).to have_http_status(:ok)
      expect(check.reload.memo).to eq("Synthetic paid memo")
    end

    it "refuses to clear or change a reconciled check's number" do
      check.mark_printed!
      check.mark_paid!(actor: admin_user, payment_date: PayrollBusinessClock.today.iso8601)
      CheckReconciliationEvent.create!(company:, non_employee_check: check, recorded_by: admin_user,
        event_type: "cleared", check_number: "3001", amount: check.amount, effective_on: PayrollBusinessClock.today,
        idempotency_key: "phase-b-#{SecureRandom.hex(4)}", evidence_type: "bank_statement",
        evidence_reference: "Synthetic statement", reason: "Synthetic clearing review")

      renumber("3002")
      expect(response).to have_http_status(:unprocessable_entity)
      renumber("")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(check.reload.check_number).to eq("3001")
    end

    it "refuses to give a number to a printed check that has none" do
      draft = standalone_check(check_number: nil, check_type: "vendor", payment_period_type: "none", payable_to: "Harbor Supply")
      draft.update_columns(printed_at: Time.current, print_count: 1)

      patch "/api/v1/admin/non_employee_checks/#{draft.id}", params: { **reviewed_check_params(draft), non_employee_check: { check_number: "3002" } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("can't be changed")
      expect(draft.reload.check_number).to be_nil
    end

    # Both stock generators render an ordinary, negotiable face, so a check
    # with no number gets no PDF at all, paid or not. (Phase A reopens it
    # only for caught-up checks, watermarked.)
    %w[bottom_check first_hawaiian_4up].each do |stock|
      it "refuses a printable PDF for a paid check without a number on #{stock} stock, without calling it a draft" do
        company.update!(check_stock_type: stock)
        paid = standalone_check(check_number: nil, check_type: "vendor", payment_period_type: "none", payable_to: "Harbor Supply")
        paid.update_columns(printed_at: Time.current, print_count: 1, paid_at: Time.current, paid_by_id: admin_user.id,
          payment_date: Date.new(2026, 12, 1))
        expect(NonEmployeeCheckGenerator).not_to receive(:new)
        expect(FirstHawaiianFourUpCheckGenerator).not_to receive(:new)

        get "/api/v1/admin/non_employee_checks/#{paid.id}/check_pdf", params: reviewed_check_params(paid)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.media_type).to eq("application/json")
        error = response.parsed_body.fetch("error")
        expect(error).to include("marked paid but has no check number")
        expect(error).not_to match(/draft|no number yet/i)
      end

      it "refuses a printable PDF for an unpaid draft on #{stock} stock" do
        company.update!(check_stock_type: stock)
        draft = standalone_check(check_number: nil, check_type: "vendor", payment_period_type: "none", payable_to: "Harbor Supply")

        get "/api/v1/admin/non_employee_checks/#{draft.id}/check_pdf", params: reviewed_check_params(draft)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to include("Confirm a check number")
      end
    end

    it "refuses to change a paid check's number" do
      check.mark_printed!
      check.mark_paid!(actor: admin_user, payment_date: "2026-12-18")

      renumber("3002")

      expect(response).to have_http_status(:unprocessable_entity)
      expect(check.reload.check_number).to eq("3001")
    end
  end

  describe "deleting" do
    let!(:check) { standalone_check(check_number: "3109", check_type: "vendor", payment_period_type: "none", payable_to: "Island Supply") }

    def expect_number_blocked(number)
      expect { create_payment({ check_number: number, check_type: "vendor", payment_period_type: "none", payable_to: "Other Supply", amount: 7 }) }
        .not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("conflict", "kind")).to eq("voided_payment")
    end

    it "refuses to delete a voided check, so its number stays blocked padded and unpadded" do
      check.update!(voided: true, voided_at: Time.current, void_reason: "Misprint")

      expect { delete "/api/v1/admin/non_employee_checks/#{check.id}" }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("can't be deleted")
      expect_number_blocked("3109")
      expect_number_blocked("003109")
    end

    it "sees a void that landed after the request loaded the check" do
      allow_any_instance_of(Api::V1::Admin::NonEmployeeChecksController).to receive(:set_check).and_wrap_original do |original|
        original.call
        CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ nil ])
        NonEmployeeCheck.where(id: check.id).update_all(voided: true, voided_at: Time.current, void_reason: "Voided meanwhile")
      end

      expect { delete "/api/v1/admin/non_employee_checks/#{check.id}" }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect_number_blocked("03109")
    end

    it "still deletes an unprinted, unprepared, unpaid check" do
      expect { delete "/api/v1/admin/non_employee_checks/#{check.id}" }.to change(NonEmployeeCheck, :count).by(-1)
      expect(response).to have_http_status(:ok)
    end
  end

  describe "releasing a check PDF" do
    let!(:check) { standalone_check(check_number: "3001", check_type: "vendor", payable_to: "Island Supply", amount: 50) }
    let!(:other) { standalone_check(check_number: nil, check_type: "vendor", payable_to: "Harbor Fuel", amount: 75) }

    # Runs change while the PDF renders, the way a concurrent writer would:
    # under the check write lock, committed before the release check.
    def during_render(generator, method = :generate, &change)
      allow_any_instance_of(generator).to receive(method).and_wrap_original do |original, *args|
        original.call(*args).tap do
          ApplicationRecord.transaction(requires_new: true) do
            CheckWriteLock.lock!(company_id: company.id)
            change.call
          end
        end
      end
    end

    it "refuses the single PDF when the number was cleared and given to another payment while it rendered" do
      during_render(NonEmployeeCheckGenerator) do
        NonEmployeeCheck.where(id: check.id).update_all(check_number: nil, updated_at: Time.current)
        NonEmployeeCheck.where(id: other.id).update_all(check_number: "3001", updated_at: Time.current)
      end

      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: reviewed_check_params(check)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "check_changed")
      expect(response.parsed_body.fetch("error")).to include("changed while its PDF was being prepared").and include("Refresh and try again")
    end

    it "refuses the single PDF when the check was voided or renumbered while it rendered" do
      [ { voided: true, voided_at: Time.current, void_reason: "Misprint" }, { check_number: "3002" } ].each do |change|
        check.reload.update_columns(voided: false, voided_at: nil, void_reason: nil, check_number: "3001")
        during_render(NonEmployeeCheckGenerator) { NonEmployeeCheck.where(id: check.id).update_all(change.merge(updated_at: Time.current)) }

        get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: reviewed_check_params(check)

        expect(response).to have_http_status(:conflict)
      end
    end

    it "refuses a batch PDF when any rendered check changed, on both stock layouts" do
      second = standalone_check(check_number: "3003", check_type: "vendor", payable_to: "Reef Supply", amount: 20)
      { NonEmployeeCheckGenerator => "bottom_check", FirstHawaiianFourUpCheckGenerator => "first_hawaiian_4up" }.each do |generator, stock|
        company.update!(check_stock_type: stock)
        second.reload.update_columns(check_number: "3003")
        during_render(generator) { NonEmployeeCheck.where(id: second.id).update_all(check_number: "3004", updated_at: Time.current) }

        post "/api/v1/admin/non_employee_checks/batch_pdf", params: { ids: [ check.id, second.id ], **reviewed_check_entries(check, second) }, as: :json

        expect(response).to have_http_status(:conflict), "#{stock}: #{response.body.first(200)}"
        expect(response.parsed_body).to include("code" => "check_changed")
      end
    end

    it "still releases the PDF when nothing changed" do
      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: reviewed_check_params(check)
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/non_employee_checks/batch_pdf", params: { ids: [ check.id ], **reviewed_check_entries(check) }, as: :json
      expect(response).to have_http_status(:ok)
    end
  end

  describe "Mark Printed" do
    let!(:check) { standalone_check(check_number: "2900", check_type: "vendor", payable_to: "Island Supply", amount: 12) }

    def mark_printed(number, version)
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed",
        params: { expected_check_number: number, expected_version: version }, as: :json
    end

    it "refuses to mark a number the person didn't review, and marks the one they did" do
      reviewed_at = check.review_version
      check.update!(check_number: "2901")

      mark_printed("2900", reviewed_at)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "check_changed")
      expect(response.parsed_body.fetch("error")).to include("changed after you reviewed it")
      expect(response.parsed_body.dig("non_employee_check", "check_number")).to eq("2901")
      expect(check.reload.printed_at).to be_nil

      mark_printed("2901", check.reload.review_version)

      expect(response).to have_http_status(:ok)
      expect(check.reload.printed_at).to be_present
    end

    it "refuses a check edited since it was reviewed, even with the same number" do
      reviewed_at = check.review_version
      check.update_columns(amount: 15, updated_at: check.updated_at + 1.second)

      mark_printed("2900", reviewed_at)

      expect(response).to have_http_status(:conflict)
      expect(check.reload.printed_at).to be_nil
    end

    it "refuses a Mark Printed that doesn't say what was reviewed" do
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed", as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Refresh the page")
      expect(check.reload.printed_at).to be_nil
    end

    it "reads the number under the lock, so a renumber that lands first is refused" do
      reviewed_at = check.review_version
      allow_any_instance_of(NonEmployeeCheck).to receive(:lock_check_write!).and_wrap_original do |original, *args|
        original.call(*args).tap { NonEmployeeCheck.where(id: check.id).update_all(check_number: "2901", updated_at: Time.current) }
      end

      mark_printed("2900", reviewed_at)

      expect(response).to have_http_status(:conflict)
      expect(check.reload.printed_at).to be_nil
    end
  end

  describe "possible duplicates" do
    let!(:existing) do
      standalone_check(check_number: "03145", check_type: "grt", payment_period_type: "month", tax_year: 2026, tax_month: 11,
        amount: 3156.77, payable_to: "Treasurer of Guam")
    end

    it "asks before creating a second payment of the same type, period and amount" do
      expect { create_payment({ check_number: "" }) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      body = response.parsed_body
      expect(body.fetch("code")).to eq("possible_duplicate_payment")
      expect(body.fetch("error")).to eq("A GRT check for November 2026 for $3,156.77 already exists (#03145).")
      expect(body.dig("existing", "id")).to eq(existing.id)
      expect(body.dig("existing", "link")).to eq("path" => "/checks-payments?tab=payments&payment=#{existing.id}", "label" => "Open it")
    end

    def duplicate_token(attrs = { check_number: "" })
      create_payment(attrs)
      expect(response).to have_http_status(:conflict)
      response.parsed_body.fetch("duplicate_token")
    end

    it "creates it anyway with a reason and audits the reason" do
      token = duplicate_token
      expect {
        create_payment({ check_number: "" }, duplicate_override_reason: "DRT asked for a second copy", duplicate_override_token: token)
      }.to change(NonEmployeeCheck, :count).by(1)

      expect(response).to have_http_status(:created)
      log = AuditLog.find_by(action: "non_employee_checks#duplicate_created", record_id: NonEmployeeCheck.last.id)
      expect(log.metadata).to include("existing_non_employee_check_id" => existing.id, "existing_non_employee_check_ids" => [ existing.id ],
        "reason" => "DRT asked for a second copy")
    end

    it "asks again, saving nothing, when another matching payment arrived after the warning" do
      token = duplicate_token
      expect(response.parsed_body.fetch("matches").pluck("id")).to eq([ existing.id ])
      newer = standalone_check(check_number: "2401", check_type: "grt", payment_period_type: "month", tax_year: 2026, tax_month: 11,
        amount: 3156.77, payable_to: "Treasurer of Guam")

      expect {
        create_payment({ check_number: "" }, duplicate_override_reason: "DRT asked for a second copy", duplicate_override_token: token)
      }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      body = response.parsed_body
      expect(body).to include("code" => "possible_duplicate_payment", "asked_again" => true)
      expect(body.fetch("error")).to start_with("The possible duplicates changed since you answered.")
      expect(body.fetch("matches").pluck("id")).to contain_exactly(existing.id, newer.id)
      expect(body.fetch("duplicate_token")).not_to eq(token)
      expect(AuditLog.where(action: "non_employee_checks#duplicate_created")).to be_empty

      create_payment({ check_number: "" }, duplicate_override_reason: "DRT asked for a second copy",
        duplicate_override_token: body.fetch("duplicate_token"))
      expect(response).to have_http_status(:created)
      log = AuditLog.find_by(action: "non_employee_checks#duplicate_created", record_id: NonEmployeeCheck.last.id)
      expect(log.metadata).to include("existing_non_employee_check_ids" => [ existing.id, newer.id ].sort)
    end

    it "asks again, never saving against a payment it wasn't shown, when the shown match was voided and another appeared" do
      token = duplicate_token
      existing.update!(voided: true, voided_at: Time.current, void_reason: "Entered twice")
      other = standalone_check(check_number: "2402", check_type: "grt", payment_period_type: "month", tax_year: 2026, tax_month: 11,
        amount: 3156.77, payable_to: "Treasurer of Guam")

      expect {
        create_payment({ check_number: "" }, duplicate_override_reason: "DRT asked for a second copy", duplicate_override_token: token)
      }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "possible_duplicate_payment", "asked_again" => true)
      expect(response.parsed_body.fetch("matches").pluck("id")).to eq([ other.id ])
      expect(AuditLog.where(action: "non_employee_checks#duplicate_created")).to be_empty
    end

    it "asks again when the payment details changed since the warning, or the answer has no token" do
      token = duplicate_token

      create_payment({ check_number: "", payment_date: "2026-12-19" }, duplicate_override_reason: "Second copy", duplicate_override_token: token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("asked_again" => true)

      create_payment({ check_number: "" }, duplicate_override_reason: "Second copy")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("asked_again" => false)
      expect(NonEmployeeCheck.count).to eq(1)
    end

    it "asks before an edit makes a payment match another, binding the answer the same way" do
      other = standalone_check(check_number: "2500", check_type: "grt", payment_period_type: "month", tax_year: 2026, tax_month: 11,
        amount: 10, payable_to: "Treasurer of Guam")
      edit = ->(**top) { patch "/api/v1/admin/non_employee_checks/#{other.id}", params: { **reviewed_check_params(other), non_employee_check: { amount: 3156.77 }, **top }, as: :json }

      edit.call
      expect(response).to have_http_status(:conflict)
      body = response.parsed_body
      expect(body).to include("code" => "possible_duplicate_payment")
      expect(body.fetch("matches").pluck("id")).to eq([ existing.id ])
      expect(other.reload.amount).to eq(10)

      newer = standalone_check(check_type: "grt", payment_period_type: "month", tax_year: 2026, tax_month: 11, amount: 3156.77,
        payable_to: "Treasurer of Guam")
      edit.call(duplicate_override_reason: "Amended return", duplicate_override_token: body.fetch("duplicate_token"))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("matches").pluck("id")).to contain_exactly(existing.id, newer.id)
      expect(other.reload.amount).to eq(10)

      edit.call(duplicate_override_reason: "Amended return", duplicate_override_token: response.parsed_body.fetch("duplicate_token"))
      expect(response).to have_http_status(:ok)
      expect(other.reload.amount).to eq(3156.77)
      log = AuditLog.find_by(action: "non_employee_checks#duplicate_saved", record_id: other.id)
      expect(log.metadata).to include("existing_non_employee_check_ids" => [ existing.id, newer.id ].sort, "reason" => "Amended return")
    end

    it "doesn't ask on an edit that leaves the matched fields alone" do
      twin = standalone_check(check_type: "grt", payment_period_type: "month", tax_year: 2026, tax_month: 11, amount: 3156.77,
        payable_to: "Treasurer of Guam")

      patch "/api/v1/admin/non_employee_checks/#{twin.id}", params: { **reviewed_check_params(twin), non_employee_check: { memo: "November GRT", amount: "3156.77" } }, as: :json

      expect(response).to have_http_status(:ok)
      expect(twin.reload.memo).to eq("November GRT")
    end

    it "does not take a non-text answer as the reason" do
      [ true, [ "DRT asked" ], { "reason" => "DRT asked" }, "   " ].each do |answer|
        expect { create_payment({ check_number: "" }, duplicate_override_reason: answer) }.not_to change(NonEmployeeCheck, :count)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body.fetch("code")).to eq("possible_duplicate_payment")
      end
    end

    it "ignores voided and superseded payments, other months and other amounts" do
      existing.update!(voided: true, voided_at: Time.current, void_reason: "Replaced")
      create_payment({ check_number: "" })
      expect(response).to have_http_status(:created)

      create_payment({ check_number: "", tax_month: 10 })
      expect(response).to have_http_status(:created)
    end

    it "asks before a duplicate even when the number is fine, before the counter question" do
      create_payment({ check_number: "3300" })

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("possible_duplicate_payment")
    end

    it "matches payments with no tax period on type, payee, amount and date" do
      standalone_check(check_type: "vendor", payment_period_type: "none", payable_to: "Island  Supply", amount: 40,
        payment_date: Date.new(2026, 12, 18))
      vendor = { check_type: "vendor", payment_period_type: "none", payable_to: "island supply", amount: 40, check_number: "" }

      create_payment(vendor)
      expect(response).to have_http_status(:conflict)

      create_payment(vendor.merge(payment_date: "2026-12-19"))
      expect(response).to have_http_status(:created)
    end

    it "matches a payee stored with tabs or other whitespace around it" do
      standalone_check(check_type: "vendor", payment_period_type: "none", payable_to: "\tIsland \t Supply\t", amount: 40,
        payment_date: Date.new(2026, 12, 18))

      create_payment({ check_type: "vendor", payment_period_type: "none", payable_to: "island supply", amount: 40, check_number: "" })

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("possible_duplicate_payment")
    end

    it "matches a payment for the same pay period" do
      create(:non_employee_check, company:, pay_period:, payment_period_type: "pay_period", check_type: "vendor", amount: 75)

      create_payment({ pay_period_id: pay_period.id, check_type: "vendor", amount: 75, check_number: "" })

      expect(response).to have_http_status(:conflict)
    end
  end
end
