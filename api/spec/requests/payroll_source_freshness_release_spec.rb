# frozen_string_literal: true

require "rails_helper"

# p2.10: every check release surface holds a committed run whose native time
# changed, verifies once under the release fence, and opens again once an
# approved late-correction plan covers the change.
RSpec.describe "Native time release holds on checks and print runs", type: :request do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:employee) { native_employee!(company) }
  let(:second_employee) { native_employee!(company, first_name: "Lani", last_name: "Second") }
  let(:activation) { native_activation!(company, admin) }
  let(:subject_row) { clock_subject!(company, employee) }
  let(:stale_message) { "Time changed after this payroll was committed" }
  let(:period) do
    second_employee
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    calculated_native_period!(company: company, employee: employee, actor: admin).tap do |run|
      TenantScope.with_company(company.id) do
        run.payroll_items.create!(company: company, employee: second_employee, employment_type: "hourly", pay_rate: 20,
          hours_worked: 30, payment_delivery_method: "paper_check").calculate!
        lifecycle(run, admin).approve!
        lifecycle(run.reload, admin).commit!
      end
    end
  end
  let(:items) { period.payroll_items.order(:id).to_a }
  let(:item) { items.first }

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(ApplicationController).to receive(:current_company_id).and_return(company.id)
    items
  end

  def change_time!
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 10))
  end

  def record_plan!
    TenantScope.with_company(company.id) do
      service = PayrollSourceFreshness.new(period.reload)
      service.record_disposition!(actor: admin, expected_source_digest: service.status_payload.fetch("expected_source_digest"),
        paying_path: "next_regular_payroll", deliver_by: "2026-12-04", reason: "Pay the late shift on the next regular payroll")
    end
  end

  def events(type)
    CheckEvent.where(payroll_item_id: items.map(&:id), event_type: type)
  end

  it "marks held checks ineligible in the list and print queue with the release message" do
    change_time!

    get "/api/v1/admin/pay_periods/#{period.id}/checks"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("checks").map { |row| row["source_payment_blocker"] }).to all(include(stale_message))

    get "/api/v1/admin/pay_periods/#{period.id}/check_print_queue"
    expect(response).to have_http_status(:ok)
    queue = response.parsed_body.fetch("items").select { |row| row["source_type"] == "payroll_item" }
    expect(queue).to all(include("eligible" => false, "disabled_reason" => include(stale_message)))
    expect(response.parsed_body.dig("meta", "eligible")).to eq(0)

    record_plan!
    get "/api/v1/admin/pay_periods/#{period.id}/check_print_queue"
    expect(response.parsed_body.fetch("items").select { |row| row["source_type"] == "payroll_item" }).to all(include("eligible" => true))
  end

  it "holds batch PDF download and its batch-downloaded events, then allows it once a plan covers the change" do
    change_time!

    post "/api/v1/admin/pay_periods/#{period.id}/checks/batch_pdf"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)
    expect(events("batch_downloaded")).to be_empty

    record_plan!
    expect_any_instance_of(PayrollSourceFreshness).to receive(:verify_for_release!).once.and_call_original
    post "/api/v1/admin/pay_periods/#{period.id}/checks/batch_pdf"
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/pdf")
    expect(events("batch_downloaded").count).to eq(2)
  end

  it "holds a single check PDF" do
    change_time!

    get "/api/v1/admin/payroll_items/#{item.id}/check"

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)
  end

  it "holds a single check PDF when time is recorded while it is being drawn" do
    allow_any_instance_of(CheckGenerator).to receive(:generate).and_wrap_original do |original|
      original.call.tap { change_time! }
    end

    get "/api/v1/admin/payroll_items/#{item.id}/check"

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)
  end

  it "still gives a batch of only voided checks, but not one with a payable check in it" do
    TenantScope.with_company(company.id) { item.void!(user: admin, reason: "Printed on the wrong paper") }
    change_time!

    post "/api/v1/admin/pay_periods/#{period.id}/checks/batch_pdf"
    expect(response).to have_http_status(:unprocessable_entity)

    TenantScope.with_company(company.id) { items.second.reload.void!(user: admin, reason: "Printed on the wrong paper") }
    post "/api/v1/admin/pay_periods/#{period.id}/checks/batch_pdf"
    expect(response).to have_http_status(:ok)
    expect(events("batch_downloaded").count).to eq(2)
  end

  it "holds the PDF of a tax check on the run, alone and in a batch, but not its voucher or a voided copy" do
    payment = TenantScope.with_company(company.id) do
      NonEmployeeCheck.create!(company:, pay_period: period, created_by: admin, check_number: "9050", amount: 125,
        payable_to: "Treasurer of Guam", check_type: "tax_deposit", payment_method: "check")
    end
    shown = -> { payment.reload; { expected_check_number: payment.check_number, expected_version: payment.review_version } }
    batch = lambda do
      post "/api/v1/admin/non_employee_checks/batch_pdf", as: :json,
        params: { ids: [ payment.id ], reviewed: [ { id: payment.id, check_number: payment.check_number, version: payment.reload.review_version } ] }
    end

    get "/api/v1/admin/non_employee_checks/#{payment.id}/check_pdf", params: shown.call
    expect(response).to have_http_status(:ok)

    change_time!
    get "/api/v1/admin/non_employee_checks/#{payment.id}/check_pdf", params: shown.call
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)
    batch.call
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)

    get "/api/v1/admin/non_employee_checks/#{payment.id}/voucher_pdf", params: shown.call
    expect(response).to have_http_status(:ok)

    record_plan!
    batch.call
    expect(response).to have_http_status(:ok)

    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 11))
    TenantScope.with_company(company.id) { payment.reload.void!(reason: "Lost") }
    get "/api/v1/admin/non_employee_checks/#{payment.id}/check_pdf", params: shown.call
    expect(response).to have_http_status(:ok)
  end

  it "holds mark-all-printed and verifies once for the whole run when allowed" do
    change_time!

    post "/api/v1/admin/pay_periods/#{period.id}/checks/mark_all_printed"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)
    expect(events("printed")).to be_empty

    record_plan!
    expect_any_instance_of(PayrollSourceFreshness).to receive(:verify_for_release!).once.and_call_original
    post "/api/v1/admin/pay_periods/#{period.id}/checks/mark_all_printed"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["marked_printed"]).to eq(2)
    expect(events("printed").count).to eq(2)
  end

  it "holds marking a printed check delivered" do
    TenantScope.with_company(company.id) { item.mark_printed!(user: admin) }
    fingerprint = TenantScope.with_company(company.id) { item.reload.issue_fingerprint }
    change_time!

    # Otherwise valid, so the release hold is the only thing that can refuse it.
    post "/api/v1/admin/payroll_items/#{item.id}/check/mark_delivered", params: {
      delivered_on: "2026-11-18", delivery_method: "hand_delivery", attestation: true,
      expected_check_number: item.reload.check_number, expected_net_pay: item.net_pay.to_s, expected_fingerprint: fingerprint
    }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)
    expect(events("delivered")).to be_empty
  end

  it "holds a check reissue without consuming a new check number" do
    change_time!
    original_number = item.check_number

    post "/api/v1/admin/payroll_items/#{item.id}/reprint", params: { expected_check_number: item.check_number, reason: "Check was damaged in the printer" }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include(stale_message)
    expect(item.reload.check_number).to eq(original_number)
    expect(events("reprinted")).to be_empty
  end

  describe "check packages" do
    let(:printer_profile) do
      PrinterProfile.create!(organization: organization, name: "Payroll Room Printer", check_stock_type: company.check_stock_type,
        check_offset_x: 0.125, check_offset_y: -0.025)
    end
    let(:stored) { {} }
    let(:storage) do
      instance_double(R2StorageService).tap do |service|
        allow(service).to receive(:upload) { |key, io, **| stored[key] = io.read }
        allow(service).to receive(:download) { |key| stored[key] }
        allow(service).to receive(:delete) { |key| stored.delete(key) }
      end
    end

    def generate!
      TenantScope.with_company(company.id) do
        CheckPrintRunGenerationService.new(pay_period: period.reload, actor: admin, payroll_item_ids: items.map(&:id),
          non_employee_check_ids: [], starting_slot: 1, printer_profile_id: printer_profile.id,
          printer_profile_lock_version: printer_profile.lock_version, storage: storage).call
      end
    end

    it "refuses to generate a package while time changed since commit" do
      change_time!

      post "/api/v1/admin/pay_periods/#{period.id}/check_print_runs", params: {
        payroll_item_ids: items.map(&:id), starting_slot: 1, printer_profile_id: printer_profile.id,
        printer_profile_lock_version: printer_profile.lock_version
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include(stale_message)
      expect(CheckPrintRun.where(pay_period_id: period.id)).to be_empty
      expect(events("prepared")).to be_empty
    end

    it "catches a native edit that lands while the package renders, before preparing any check" do
      allow_any_instance_of(CheckPrintRunGenerationService).to receive(:render_pdf).and_wrap_original do |original, *args|
        result = original.call(*args)
        change_time!
        result
      end

      expect { generate! }.to raise_error(CheckPrintRunGenerationService::InvalidSelectionError, /#{stale_message}/)
      expect(CheckPrintRun.where(pay_period_id: period.id)).to be_empty
      expect(events("prepared")).to be_empty
      expect(stored).to be_empty
    end

    it "verifies once per package and holds the saved package PDF when time changes afterwards" do
      verifications = 0
      allow_any_instance_of(PayrollSourceFreshness).to receive(:verify_for_release!).and_wrap_original do |original, **kwargs|
        verifications += 1
        original.call(**kwargs)
      end
      run = generate!
      # One read-only check before rendering, one under the fence at finalize.
      expect(verifications).to eq(2)
      expect(run.status).to eq("prepared")
      expect(events("prepared").count).to eq(2)
      allow(R2StorageService).to receive(:new).and_return(storage)

      change_time!
      get "/api/v1/admin/check_print_runs/#{run.id}/pdf"

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include(stale_message)
    end
  end
end
