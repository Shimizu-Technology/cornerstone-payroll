# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::CheckRegister", type: :request do
  let!(:company) { create(:company) }
  let!(:actor) { create(:user, company:, organization: company.organization, role: "accountant") }
  let!(:period) do
    create(:pay_period, :committed, company:, start_date: Date.new(2026, 8, 1),
      end_date: Date.new(2026, 8, 15), pay_date: Date.new(2026, 8, 20))
  end
  let!(:employee) { create(:employee, company:, first_name: "Mo", last_name: "Shimizu") }
  let!(:payroll_item) do
    create(:payroll_item, :with_check, company:, pay_period: period, employee:,
      check_number: "8200", net_pay: 1_425.75)
  end
  let!(:other_payment) do
    create(:non_employee_check, company:, pay_period: period, payment_period_type: "pay_period",
      payment_method: "check", check_number: "8201", amount: 430.25,
      payment_date: Date.new(2026, 8, 20), payable_to: "Treasurer of Guam")
  end
  let(:headers) do
    { "X-E2E-User-Email" => actor.email, "X-Company-Id" => company.id.to_s }
  end

  around do |example|
    original = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    example.run
  ensure
    original.nil? ? ENV.delete("E2E_TEST_MODE") : ENV["E2E_TEST_MODE"] = original
  end

  before do
    payroll_item.mark_printed!(user: actor)
    payroll_item.mark_delivered!(expected_fingerprint: payroll_item.issue_fingerprint, expected_check_number: payroll_item.check_number, expected_net_pay: payroll_item.net_pay,
      user: actor, delivered_on: "2026-08-20", delivery_method: "hand_delivery",
      attestation: true, evidence_reference: "Reception log"
    )
    other_payment.mark_printed!
    other_payment.mark_paid!(actor:, payment_date: "2026-08-20")
  end

  it "returns one unified company-scoped register with truthful statuses and totals" do
    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    expect(response).to have_http_status(:ok)
    register = response.parsed_body.fetch("check_register")
    # Newest first: same date, so the higher check number leads.
    expect(register.fetch("rows").map { |row| row.fetch("check_number") }).to eq(%w[8201 8200])
    expect(register.fetch("rows").map { |row| row.fetch("status") }).to contain_exactly("issued", "issued")
    expect(register.dig("summary", "amount")).to eq("1856.0")
    expect(register.dig("summary", "outstanding_count")).to eq(2)
  end

  it "names each other payment's type, so a GRT check isn't shown as just another payment" do
    other_payment.update_columns(check_type: "grt")
    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    rows = response.parsed_body.dig("check_register", "rows").index_by { |row| row.fetch("check_number") }
    expect(rows.fetch("8201")).to include("source_type" => "non_employee_check", "check_type" => "grt")
    expect(rows.fetch("8200")).to include("source_type" => "payroll_item", "check_type" => nil, "committed_payroll" => true)
  end

  it "says when an unprinted check's number was in an earlier print file, and only for this company" do
    numbered = lambda do |number, **more|
      worker = create(:employee, company:)
      create(:payroll_item, :with_check, company:, pay_period: period, employee: worker, check_number: number, net_pay: 100, **more)
    end
    numbered.call("8301")
    stale = numbered.call("8302")
    stale.update_columns(check_prepared_at: 1.day.ago, check_prepared_source_updated_at: 2.days.ago)
    numbered.call("8303")
    packaged = numbered.call("8304")
    [ [ company, "8304", packaged.id ], [ create(:company), "8303", 0 ] ].each do |owner, number, id|
      run_period = owner == company ? period : create(:pay_period, company: owner)
      CheckPrintRun.create!(company: owner, pay_period: run_period, created_by: create(:user, company: owner, organization: owner.organization), status: "prepared",
        check_stock_type: owner.check_stock_type, starting_slot: 1, selected_count: 1,
        manifest: [ { "source_type" => "payroll_item", "source_id" => id, "check_number" => number } ],
        storage_key: "check-print-runs/register-#{number}.pdf", filename: "register.pdf", sha256: "a" * 64, byte_size: 100, generated_at: Time.current)
    end

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    rows = response.parsed_body.dig("check_register", "rows").index_by { |row| row.fetch("check_number") }
    expect(rows.slice("8301", "8302", "8303", "8304").transform_values { |row| [ row["status"], row["check_exposure_recorded"] ] }).to eq(
      "8301" => [ "unprepared", false ], "8302" => [ "unprepared", true ], "8303" => [ "unprepared", false ], "8304" => [ "unprepared", true ]
    )
    expect(rows.fetch("8200")).not_to have_key("check_exposure_recorded")
  end

  it "counts only cleared checks as reconciled, never voided ones" do
    other_payment.void!(reason: "Spoiled check", confirmed_destroyed_or_unsent: true)
    CheckReconciliationEventService.new(company:, actor:, attributes: {
      source_type: "payroll_item", source_id: payroll_item.id, event_type: "cleared", effective_on: "2026-08-25",
      evidence_type: "bank_statement", evidence_reference: "August statement line 15", idempotency_key: SecureRandom.uuid
    }).call

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    register = response.parsed_body.fetch("check_register")
    expect(register.fetch("rows").map { |row| row.fetch("status") }).to contain_exactly("cleared", "voided")
    expect(register.dig("summary", "reconciled_count")).to eq(1)
    expect(register.dig("summary", "voided_count")).to eq(1)
    # The totals banner still leaves the voided check out of the total.
    expect(register.dig("summary", "active_amount")).to eq("1425.75")
  end

  it "records clearing evidence and writes a human-readable audit event" do
    expect {
      post "/api/v1/admin/check_register/events", headers:, params: {
        event: {
          source_type: "payroll_item", source_id: payroll_item.id, event_type: "cleared",
          effective_on: "2026-08-25", evidence_type: "bank_statement",
          evidence_reference: "August statement line 15", idempotency_key: SecureRandom.uuid
        }
      }, as: :json
    }.to change(CheckReconciliationEvent, :count).by(1)
      .and change(AuditLog.where(action: "check_register#cleared"), :count).by(1)

    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("event", "check_number")).to eq("8200")
  end

  it "exports the same register as CSV with legal payee names" do
    employee.update!(name_suffix: "III")

    get "/api/v1/admin/check_register/export", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")
    expect(response.headers.fetch("Cache-Control")).to include("no-store")
    expect(response.body).to include("Register Date,Check Number,Payee,Amount")
    expect(response.body).to include("8200,Mo Shimizu III,1425.75")
    expect(response.body).to include("8201,Treasurer of Guam,430.25")
  end

  it "labels each CSV row's Type the way the register shows it" do
    other_payment.update_columns(check_type: "grt")

    get "/api/v1/admin/check_register/export", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    csv = CSV.parse(response.body, headers: true).index_by { |row| row["Check Number"] }
    expect(csv.fetch("8201")["Type"]).to eq("GRT")
    expect(csv.fetch("8200")["Type"]).to eq("Paycheck")
    expect(Api::V1::Admin::CheckRegisterController::PAYMENT_TYPE_LABELS.keys).to match_array(NonEmployeeCheck::CHECK_TYPES)
  end

  it "neutralizes spreadsheet formulas in user-controlled CSV cells" do
    employee.update!(first_name: "=HYPERLINK", last_name: "+Injected")
    other_payment.update!(payable_to: "@SUM(1+1)", confirmation_number: "-cmd")

    get "/api/v1/admin/check_register/export", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    expect(response.body).to include("'=HYPERLINK +Injected")
    expect(response.body).to include("'@SUM(1+1)")
    expect(response.body).to include("'-cmd")
  end

  it "uses the Guam business date for standalone checks created near the UTC boundary" do
    standalone = create(:non_employee_check, company:, pay_period: nil, payment_period_type: "none",
      payment_method: "check", check_number: "8300", payment_date: nil, payable_to: "Boundary Vendor")
    standalone.update_column(:created_at, Time.utc(2026, 8, 31, 16, 30))

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-09-01", to: "2026-09-01" }

    row = response.parsed_body.dig("check_register", "rows").find { |candidate| candidate.fetch("check_number") == "8300" }
    expect(row.fetch("register_date")).to eq("2026-09-01")
  end

  it "reports every employee check in a voided pay period as voided" do
    period.update!(correction_status: "voided", void_reason: "Entire payroll run was reversed")

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    row = response.parsed_body.dig("check_register", "rows").find { |candidate| candidate.fetch("check_number") == "8200" }
    expect(row.fetch("status")).to eq("voided")
  end

  it "does not expose checks from another client or firm" do
    [ company.organization, create(:organization) ].each_with_index do |organization, index|
      other_company = create(:company, organization:)
      other_period = create(:pay_period, :committed, company: other_company, start_date: period.start_date,
        end_date: period.end_date, pay_date: period.pay_date)
      create(:payroll_item, :with_check, company: other_company, pay_period: other_period,
        employee: create(:employee, company: other_company), check_number: (9998 + index).to_s, net_pay: 200)
    end

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("check_register", "rows").pluck("check_number")).to match_array(%w[8200 8201])
  end

  it "shows an unpaid payment as planned, or printed, and only a paid one as issued" do
    planned = create(:non_employee_check, company:, pay_period: nil, payment_period_type: "none",
      payment_method: "check", check_number: "8202", payment_date: Date.new(2026, 8, 22), payable_to: "Planned Vendor")
    printed = create(:non_employee_check, company:, pay_period: nil, payment_period_type: "none",
      payment_method: "check", check_number: "8203", payment_date: Date.new(2026, 8, 23), payable_to: "Printed Vendor")
    printed.mark_printed!
    printed.update_column(:printed_at, Time.utc(2026, 8, 21, 20, 0))

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    rows = response.parsed_body.dig("check_register", "rows").index_by { |row| row.fetch("check_number") }
    expect(rows.fetch("8202")).to include("issue_state" => "planned", "issue_state_on" => "2026-08-22", "issued_on" => nil)
    expect(rows.fetch("8203")).to include("issue_state" => "printed", "issue_state_on" => "2026-08-22", "issued_on" => nil)
    expect(rows.fetch("8201")).to include("issue_state" => "issued", "issue_state_on" => "2026-08-20", "issued_on" => "2026-08-20")
    expect(rows.fetch("8200")).to include("issue_state" => "issued")

    get "/api/v1/admin/check_register/export", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    csv = CSV.parse(response.body, headers: true).index_by { |row| row["Check Number"] }
    expect(csv.fetch("8202")["Issue Status"]).to eq("Planned 2026-08-22")
    expect(csv.fetch("8202")["Issued On"]).to be_nil
    expect(csv.fetch("8203")["Issue Status"]).to eq("Printed 2026-08-22")
    expect(csv.fetch("8201")["Issue Status"]).to eq("Issued 2026-08-20")
  end

  it "shows a printed, undelivered paycheck as printed in the register and its CSV" do
    printed_item = create(:payroll_item, :with_check, company:, pay_period: period,
      employee: create(:employee, company:, first_name: "Printed", last_name: "Example"), check_number: "8210", net_pay: 900)
    printed_item.mark_printed!(user: actor)
    printed_item.update_column(:check_printed_at, Time.utc(2026, 8, 18, 20, 0))

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    row = response.parsed_body.dig("check_register", "rows").find { |candidate| candidate.fetch("check_number") == "8210" }
    expect(row).to include("issue_state" => "printed", "issue_state_on" => "2026-08-19", "issued_on" => nil)

    get "/api/v1/admin/check_register/export", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    csv = CSV.parse(response.body, headers: true).index_by { |csv_row| csv_row["Check Number"] }
    expect(csv.fetch("8210")["Issue Status"]).to eq("Printed 2026-08-19")
  end

  it "doesn't call a paycheck printed under its new number when only its old number was printed" do
    item = create(:payroll_item, :with_check, company:, pay_period: period,
      employee: create(:employee, company:, first_name: "Renumbered", last_name: "Example"), check_number: "8220", net_pay: 900)
    item.mark_printed!(user: actor)
    item.update_column(:check_printed_at, Time.utc(2026, 8, 18, 20, 0))
    # A correction to match the stock keeps check_printed_at from #8220.
    item.update_column(:check_number, "8221")
    item.check_events.create!(user: actor, event_type: "renumbered", check_number: "8221", reason: "Matched the check stock")

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    row = response.parsed_body.dig("check_register", "rows").find { |candidate| candidate.fetch("check_number") == "8221" }
    expect(row).to include("issue_state" => "planned", "issued_on" => nil)
    expect(row.fetch("previous_check_numbers")).to include("8220")

    get "/api/v1/admin/check_register/export", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    csv = CSV.parse(response.body, headers: true).index_by { |csv_row| csv_row["Check Number"] }
    expect(csv.fetch("8221")["Issue Status"]).to start_with("Planned")

    # Printed again, under the new number.
    item.check_events.create!(user: actor, event_type: "printed", check_number: "8221", created_at: Time.utc(2026, 8, 19, 22, 0))

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    row = response.parsed_body.dig("check_register", "rows").find { |candidate| candidate.fetch("check_number") == "8221" }
    expect(row).to include("issue_state" => "printed", "issue_state_on" => "2026-08-20")
  end

  it "doesn't call a legacy paycheck printed after it was renumbered, until its new number is printed" do
    legacy = create(:payroll_item, :with_check, company:, pay_period: period,
      employee: create(:employee, company:, first_name: "Legacy", last_name: "Renumber"), check_number: "1800", net_pay: 900)
    untouched = create(:payroll_item, :with_check, company:, pay_period: period,
      employee: create(:employee, company:, first_name: "Legacy", last_name: "Kept"), check_number: "1810", net_pay: 900)
    # Printed before print events were recorded: only check_printed_at.
    [ legacy, untouched ].each { |item| item.update_column(:check_printed_at, Time.utc(2026, 8, 18, 20, 0)) }
    expect(legacy.check_events.where(event_type: "printed")).to be_empty
    legacy.update_column(:check_number, "1900")
    legacy.check_events.create!(user: actor, event_type: "renumbered", check_number: "1900", reason: "Matched the check stock")

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    rows = response.parsed_body.dig("check_register", "rows").index_by { |row| row.fetch("check_number") }
    expect(rows.fetch("1900")).to include("issue_state" => "planned", "issued_on" => nil)
    expect(rows.fetch("1810")).to include("issue_state" => "printed", "issue_state_on" => "2026-08-19")

    legacy.check_events.create!(user: actor, event_type: "printed", check_number: "1900", created_at: Time.utc(2026, 8, 19, 22, 0))

    get "/api/v1/admin/check_register", headers:, params: { from: "2026-08-01", to: "2026-08-31" }

    row = response.parsed_body.dig("check_register", "rows").find { |candidate| candidate.fetch("check_number") == "1900" }
    expect(row).to include("issue_state" => "printed", "issue_state_on" => "2026-08-20")
  end

  %w[manager viewer].each do |level|
    it "rejects client users with #{level} access" do
      client = create(:user, :with_client_assignment, company:, role: "client", client_access_level: level)
      get "/api/v1/admin/check_register", headers: headers.merge("X-E2E-User-Email" => client.email),
        params: { from: "2026-08-01", to: "2026-08-31" }
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "rejects employees" do
    worker = create(:user, company:, organization: company.organization, role: "employee")
    get "/api/v1/admin/check_register", headers: headers.merge("X-E2E-User-Email" => worker.email),
      params: { from: "2026-08-01", to: "2026-08-31" }
    expect(response).to have_http_status(:forbidden)
  end
end
