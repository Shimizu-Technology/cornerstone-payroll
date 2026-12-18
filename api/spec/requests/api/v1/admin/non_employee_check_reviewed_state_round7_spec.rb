require "rails_helper"

# Round 7 of Checks & payments Phase B: the reviewed-state contract
# (ReviewedCheckState) reaches Confirm Paid, the voucher and the
# check-number worksheet; the reviewed version also covers a package
# preparation and the date a check prints; and an electronic payment never
# carries a check number or goes into a print package.
RSpec.describe "Non-employee check reviewed state, round 7", :check_write_guard, type: :request do
  let!(:company) { create(:company, next_check_number: 3146, check_stock_type: "bottom_check") }
  let!(:admin_user) do
    User.create!(company:, email: "round7-admin@example.com", name: "Round Seven Admin", role: "admin", active: true)
  end

  before do
    [ Api::V1::Admin::NonEmployeeChecksController, Api::V1::Admin::CheckNumbersController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(admin_user)
    end
  end

  def standalone_check(**attrs)
    create(:non_employee_check, company:, pay_period: nil, check_type: "vendor",
      payment_period_type: "none", tax_year: nil, tax_month: nil, **{ payment_method: "check" }.merge(attrs))
  end

  # Another person's save of the check after this page showed it.
  def edited_elsewhere(check, **attrs)
    check.reload.update!(**{ memo: "Edited elsewhere" }.merge(attrs))
  end

  describe "an electronic payment's check number" do
    let!(:ach) { standalone_check(payment_method: "ach", check_number: nil, payable_to: "Island Power", amount: 40) }

    it "refuses an edit that gives an ACH payment a check number, and writes nothing" do
      expect do
        patch "/api/v1/admin/non_employee_checks/#{ach.id}",
          params: { non_employee_check: { check_number: "3150" }, **reviewed_check_params(ach) }, as: :json
      end.not_to change { [ ach.reload.check_number, ach.updated_at, NonEmployeeCheckEdit.count, company.reload.next_check_number ] }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/Only paper checks have a check number/)
    end

    it "refuses changing a numbered paper check to ACH while it keeps the number" do
      paper = standalone_check(check_number: "3101", payable_to: "Island Water", amount: 41)

      patch "/api/v1/admin/non_employee_checks/#{paper.id}",
        params: { non_employee_check: { payment_method: "ach" }, **reviewed_check_params(paper) }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(paper.reload.payment_method).to eq("check")
    end

    it "still saves other edits of an older ACH payment that kept a number" do
      ach.update_columns(check_number: "3102")

      patch "/api/v1/admin/non_employee_checks/#{ach.id}",
        params: { non_employee_check: { memo: "Account 77" }, **reviewed_check_params(ach) }, as: :json

      expect(response).to have_http_status(:ok)
      expect(ach.reload.memo).to eq("Account 77")
    end

    it "keeps an ACH payment, even a numbered one, out of a pay run's print list and its package" do
      period = create(:pay_period, :committed, company:)
      numbered_ach = create(:non_employee_check, company:, pay_period: period, payment_period_type: "pay_period",
        payment_method: "ach", check_number: "3103", payable_to: "Island Power", amount: 40)
      paper = create(:non_employee_check, company:, pay_period: period, payment_period_type: "pay_period",
        payment_method: "check", check_number: "3104", payable_to: "Island Water", amount: 41)

      keys = CheckPrintQueueService.new(pay_period: period).call[:items].map { |item| item[:key] }
      expect(keys).to include("non_employee_check:#{paper.id}")
      expect(keys).not_to include("non_employee_check:#{numbered_ach.id}")

      service = CheckPrintRunGenerationService.new(pay_period: period, actor: admin_user, payroll_item_ids: [],
        non_employee_check_ids: [ numbered_ach.id ], starting_slot: 1, printer_profile_id: 1, printer_profile_lock_version: 1)
      expect { service.send(:validate_printable_records!, [], [ numbered_ach ]) }
        .to raise_error(CheckPrintRunGenerationService::InvalidSelectionError, /no longer printable/)
    end
  end

  describe "Confirm Paid" do
    let!(:ach) do
      standalone_check(payment_method: "ach", check_number: nil, payable_to: "Island Power", amount: 40, payment_date: nil)
    end

    def confirm_paid(check, reviewed)
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_paid",
        params: { payment_date: "2026-12-18", confirmation_number: "ACH-77", **reviewed }, as: :json
    end

    it "needs the reviewed number and version" do
      confirm_paid(ach, {})

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(ReviewedCheckState::REVIEW_REQUIRED_MESSAGE)
      expect(ach.reload.paid_at).to be_nil
    end

    it "records nothing (no payment, no audit) when the payment was saved since it was shown" do
      shown = reviewed_check_params(ach)
      edited_elsewhere(ach)

      expect { confirm_paid(ach, shown) }.not_to change { AuditLog.where(action: "non_employee_checks#paid").count }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("check_changed")
      expect(ach.reload.paid_at).to be_nil
    end

    it "records nothing when the paper check was renumbered since it was shown" do
      paper = standalone_check(check_number: "3110", payable_to: "Island Water", amount: 41)
      paper.update_columns(printed_at: Time.current, print_count: 1)
      shown = reviewed_check_params(paper)
      paper.update_columns(check_number: "3111", updated_at: Time.current)

      confirm_paid(paper, shown)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["changed"]).to eq([ { "id" => paper.id, "shown_number" => "3110", "current_number" => "3111" } ])
      expect(paper.reload.paid_at).to be_nil
    end

    it "records the payment as reviewed" do
      confirm_paid(ach, reviewed_check_params(ach))

      expect(response).to have_http_status(:ok)
      expect(ach.reload.paid_at).to be_present
    end
  end

  describe "the voucher" do
    let!(:check) { standalone_check(check_number: "3120", payable_to: "Island Supply", amount: 12) }

    def voucher(params)
      get "/api/v1/admin/non_employee_checks/#{check.id}/voucher_pdf", params:
    end

    it "needs the reviewed number and version" do
      voucher({})

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "renders nothing for a payment renumbered since it was shown" do
      shown = reviewed_check_params(check)
      edited_elsewhere(check, check_number: "3121")

      voucher(shown)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["changed"]).to eq([ { "id" => check.id, "shown_number" => "3120", "current_number" => "3121" } ])
    end

    it "renders the voucher of the payment as reviewed" do
      voucher(reviewed_check_params(check))

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
    end
  end

  describe "the check-number worksheet" do
    let!(:period) { create(:pay_period, :committed, company:) }
    let!(:check) do
      create(:non_employee_check, company:, pay_period: period, payment_period_type: "pay_period",
        payment_method: "check", check_number: "3130", payable_to: "Island Supply", amount: 12)
    end

    def save_worksheet(row)
      patch "/api/v1/admin/pay_periods/#{period.id}/check_numbers",
        params: { changes: [ { source_type: "non_employee_check", source_id: check.id, check_number: "3131", **row } ] }, as: :json
    end

    it "needs each standalone check's reviewed number and version" do
      save_worksheet({})

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(ReviewedCheckState::REVIEW_REQUIRED_MESSAGE)
      expect(check.reload.check_number).to eq("3130")
    end

    it "never overwrites a check renumbered since the worksheet showed it, and writes nothing" do
      shown = reviewed_worksheet_row(check)
      check.reload.update!(check_number: "3140")

      expect { save_worksheet(shown) }.not_to change { [ NonEmployeeCheckEdit.count, AuditLog.count ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("check_changed")
      expect(response.parsed_body["changed"]).to eq([ { "id" => check.id, "shown_number" => "3130", "current_number" => "3140" } ])
      expect(check.reload.check_number).to eq("3140")
    end

    it "names a check voided since as changed (409), not as a refusal" do
      shown = reviewed_worksheet_row(check)
      check.reload.update!(voided: true, voided_at: Time.current, void_reason: "Spoiled")

      save_worksheet(shown)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("check_changed")
    end

    it "saves the worksheet when every check is as reviewed" do
      save_worksheet(reviewed_worksheet_row(check))

      expect(response).to have_http_status(:ok)
      expect(check.reload.check_number).to eq("3131")
    end
  end

  describe "what the reviewed version covers besides a save" do
    it "changes when the check's package is prepared (update_columns keeps updated_at)" do
      check = standalone_check(check_number: "3150", payable_to: "Island Supply", amount: 12)
      shown = reviewed_check_params(check)
      saved = check.reload.updated_at
      check.mark_package_prepared!
      expect(check.reload.updated_at).to eq(saved)

      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed", params: shown, as: :json

      expect(response).to have_http_status(:conflict)
      expect(check.reload.printed_at).to be_nil
    end

    it "changes when a pay-date correction moves the date an undated pay-run check prints" do
      period = create(:pay_period, :committed, company:)
      check = create(:non_employee_check, company:, pay_period: period, payment_period_type: "pay_period",
        payment_method: "check", check_number: "3151", payable_to: "Island Supply", amount: 12, payment_date: nil)
      shown = reviewed_check_params(check)
      period.update_columns(pay_date: period.pay_date + 1)

      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: shown

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("check_changed")
    end

    it "refuses a PDF whose printed date moved while it rendered" do
      period = create(:pay_period, :committed, company:)
      check = create(:non_employee_check, company:, pay_period: period, payment_period_type: "pay_period",
        payment_method: "check", check_number: "3152", payable_to: "Island Supply", amount: 12, payment_date: nil)
      shown = reviewed_check_params(check)
      allow_any_instance_of(NonEmployeeCheckGenerator).to receive(:generate).and_wrap_original do |original, *args|
        original.call(*args).tap do
          ApplicationRecord.transaction(requires_new: true) do
            ActiveRecord::Base.uncached(dirties: false) { PayPeriod.where(id: period.id).update_all(pay_date: period.pay_date + 2) }
          end
        end
      end

      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: shown

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to match(/changed while its PDF was being prepared/)
    end
  end

  describe "comparing reviewed and stored values" do
    it "compares the reviewed number and the stored one in the same form" do
      check = standalone_check(check_number: "3160", payable_to: "Island Supply", amount: 12)
      check.update_columns(check_number: " 3160 ")

      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed",
        params: { expected_check_number: " 3160 ", expected_version: " #{check.reload.review_version} " }, as: :json

      expect(response).to have_http_status(:ok)
      expect(check.reload.printed_at).to be_present
    end
  end
end
