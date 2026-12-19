# frozen_string_literal: true

require "rails_helper"
require "csv"

# Phase C of Checks & payments: the Payments list, the check register and
# Taxes owed page on the server (filters, search, newest first, pages), with
# count, total and CSV for the whole filtered set, never one page.
RSpec.describe "Checks & payments lists", :check_write_guard, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:company) { create(:company) }
  let!(:other_company) { create(:company) }
  let!(:staff) { create(:user, company:, organization: company.organization, role: "admin", name: "Example Preparer") }
  let!(:second_staff) { create(:user, company:, organization: company.organization, role: "admin", name: "Example Printer") }
  let(:headers) { { "X-E2E-User-Email" => staff.email, "X-Company-Id" => company.id.to_s } }
  let(:printer_headers) { { "X-E2E-User-Email" => second_staff.email, "X-Company-Id" => company.id.to_s } }

  around do |example|
    original = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    example.run
  ensure
    original.nil? ? ENV.delete("E2E_TEST_MODE") : ENV["E2E_TEST_MODE"] = original
  end

  def payment(**attrs)
    create(:non_employee_check, { company:, payment_method: "check", payment_period_type: "none",
      tax_year: nil, tax_month: nil }.merge(attrs))
  end

  def reviewed(check)
    { expected_check_number: check.check_number, expected_version: check.reload.review_version }
  end

  def list(**params)
    get "/api/v1/admin/non_employee_checks", headers:, params: { page: 1, **params }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  describe "GET /api/v1/admin/non_employee_checks with pages" do
    let!(:grt_nov) { payment(payable_to: "Treasurer of Guam", check_type: "grt", check_number: "03145", amount: 300, payment_date: Date.new(2026, 12, 10), memo: "November 2026 GRT") }
    let!(:grt_oct) { payment(payable_to: "Treasurer of Guam", check_type: "grt", check_number: "3101", amount: 200, payment_date: Date.new(2026, 11, 10), memo: "October 2026 GRT") }
    let!(:vendor) { payment(payable_to: "Harbor Supply Co", check_type: "vendor", check_number: "3050", amount: 75, payment_date: Date.new(2026, 10, 1)) }
    let!(:voided) { payment(payable_to: "Harbor Supply Co", check_type: "vendor", check_number: "3040", amount: 999, payment_date: Date.new(2026, 9, 1), voided: true, voided_at: Time.current, void_reason: "Spoiled") }
    let!(:draft) { payment(payable_to: "Reef Repairs", check_type: "vendor", check_number: nil, amount: 50, payment_date: Date.new(2026, 8, 1)) }
    let!(:foreign) { create(:non_employee_check, company: other_company, payable_to: "Treasurer of Guam", check_number: "03145", payment_date: Date.new(2026, 12, 11)) }

    it "returns newest first, one page at a time, with the count and total of the whole filtered set" do
      body = list(per_page: 2)

      expect(body.fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id, grt_oct.id ])
      expect(body.fetch("pagination")).to include("page" => 1, "per_page" => 2, "total_count" => 5, "total_pages" => 3, "next_page" => 2)
      # The voided check is listed and counted, but its amount isn't totaled.
      expect(body.fetch("summary")).to eq("count" => 5, "active_count" => 4, "active_amount" => 625.0)

      last = list(per_page: 2, page: 3)
      expect(last.fetch("non_employee_checks").pluck("id")).to eq([ draft.id ])
      expect(last.dig("pagination", "next_page")).to be_nil
      expect(last.fetch("summary")).to eq(body.fetch("summary"))
    end

    it "pages within the filters and totals the filtered set, not the page" do
      body = list(check_type: "grt", per_page: 1)
      expect(body.fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id ])
      expect(body.fetch("summary")).to eq("count" => 2, "active_count" => 2, "active_amount" => 500.0)
      expect(body.dig("pagination", "total_pages")).to eq(2)

      second = list(check_type: "grt", per_page: 1, page: 2)
      expect(second.fetch("non_employee_checks").pluck("id")).to eq([ grt_oct.id ])

      dated = list(from: "2026-10-01", to: "2026-11-30", per_page: 1)
      expect(dated.fetch("non_employee_checks").pluck("id")).to eq([ grt_oct.id ])
      expect(dated.fetch("summary")).to eq("count" => 2, "active_count" => 2, "active_amount" => 275.0)
    end

    it "searches payee, memo, type label and check number without leading zeros" do
      expect(list(q: "GRT").fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id, grt_oct.id ])
      expect(list(q: "3145").fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id ])
      expect(list(q: "#03145").fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id ])
      expect(list(q: "harbor").fetch("non_employee_checks").pluck("id")).to eq([ vendor.id, voided.id ])
      expect(list(q: "november").fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id ])
      expect(list(q: "100%").fetch("non_employee_checks")).to be_empty
    end

    it "filters by the page's status vocabulary" do
      grt_oct.mark_printed!
      vendor.mark_printed!
      vendor.mark_paid!(actor: staff, payment_date: "2026-10-02")

      expect(list(status: "draft").fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id, draft.id ])
      expect(list(status: "printed").fetch("non_employee_checks").pluck("id")).to eq([ grt_oct.id ])
      expect(list(status: "paid").fetch("non_employee_checks").pluck("id")).to eq([ vendor.id ])
      expect(list(status: "voided").fetch("non_employee_checks").pluck("id")).to eq([ voided.id ])

      post "/api/v1/admin/check_register/events", headers:, params: { event: {
        source_type: "non_employee_check", source_id: vendor.id, event_type: "cleared", effective_on: "2026-10-20",
        evidence_type: "bank_statement", evidence_reference: "Statement Oct", idempotency_key: SecureRandom.uuid
      } }, as: :json
      expect(response).to have_http_status(:created), response.body

      expect(list(status: "paid").fetch("non_employee_checks")).to be_empty
      cleared = list(status: "cleared")
      expect(cleared.fetch("non_employee_checks").sole).to include("id" => vendor.id, "list_status" => "cleared")
      expect(cleared.dig("summary", "count")).to eq(1)
    end

    it "refuses an unknown status or a bad page" do
      get "/api/v1/admin/non_employee_checks", headers:, params: { page: 1, status: "pending" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("status must be one of")

      get "/api/v1/admin/non_employee_checks", headers:, params: { page: 0 }
      expect(response).to have_http_status(:unprocessable_entity)
      get "/api/v1/admin/non_employee_checks", headers:, params: { page: 1, per_page: "ten" }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "files a payment with no payment date under the Guam day it was saved, like the register" do
      # 08:30 on Dec 21 in Guam is 22:30 UTC on Dec 20.
      early = travel_to(Time.utc(2026, 12, 20, 22, 30)) do
        payment(payable_to: "Early Bird Co", check_type: "vendor", check_number: "3600", amount: 5, payment_date: nil)
      end
      late = payment(payable_to: "Late Co", check_type: "vendor", check_number: "3601", amount: 5, payment_date: Date.new(2026, 12, 20))

      expect(list(from: "2026-12-21", to: "2026-12-21").fetch("non_employee_checks").pluck("id")).to eq([ early.id ])
      expect(list(from: "2026-12-20", to: "2026-12-20").fetch("non_employee_checks").pluck("id")).to eq([ late.id ])
      ids = list(from: "2026-12-20", to: "2026-12-31").fetch("non_employee_checks").pluck("id")
      expect(ids.first(2)).to eq([ early.id, late.id ])
    end

    it "keeps the unpaged list for callers that read every payment" do
      get "/api/v1/admin/non_employee_checks", headers:, params: { active: "true" }
      body = response.parsed_body
      expect(body.fetch("non_employee_checks").pluck("id")).to eq([ grt_nov.id, grt_oct.id, vendor.id, draft.id ])
      expect(body).not_to have_key("pagination")
      expect(body).not_to have_key("summary")
    end

    it "opens one payment by id whatever the list's filters" do
      get "/api/v1/admin/non_employee_checks/#{voided.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("non_employee_check")).to include("id" => voided.id, "list_status" => "voided")

      get "/api/v1/admin/non_employee_checks/#{foreign.id}", headers: headers
      expect(response).to have_http_status(:not_found)
    end

    describe "GET /api/v1/admin/non_employee_checks/export" do
      it "exports every payment the filters match, newest first, ignoring the page" do
        get "/api/v1/admin/non_employee_checks/export", headers:, params: { check_type: "grt", page: 2, per_page: 1 }

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("text/csv")
        expect(response.headers["Content-Disposition"]).to include("checks_payments_")
        rows = CSV.parse(response.body, headers: true)
        expect(rows.map { |row| row["Check Number"] }).to eq(%w[03145 3101])
        expect(rows.first.to_h).to include("Payee" => "Treasurer of Guam", "Amount" => "300.00", "Type" => "GRT", "Status" => "Draft",
          "Payment Method" => "Paper check", "Memo" => "November 2026 GRT")
      end

      it "matches the list's search and status filters and never another company's rows" do
        get "/api/v1/admin/non_employee_checks/export", headers:, params: { q: "03145" }
        expect(CSV.parse(response.body, headers: true).map { |row| row["Check Number"] }).to eq([ "03145" ])

        get "/api/v1/admin/non_employee_checks/export", headers:, params: { status: "voided" }
        expect(CSV.parse(response.body, headers: true).map { |row| row["Status"] }).to eq([ "Voided" ])
      end

      it "neutralizes spreadsheet formulas" do
        payment(payable_to: "=HYPERLINK(\"x\")", check_number: "4100", payment_date: Date.new(2026, 12, 15))
        get "/api/v1/admin/non_employee_checks/export", headers: headers
        expect(CSV.parse(response.body, headers: true).first["Payee"]).to eq("'=HYPERLINK(\"x\")")
      end

      it "refuses an unknown status" do
        get "/api/v1/admin/non_employee_checks/export", headers:, params: { status: "nope" }
        expect(response).to have_http_status(:unprocessable_entity)
      end
    end
  end

  it "reads statuses only for the company asked about" do
    own = payment(payable_to: "Harbor Supply Co", check_number: "3500", amount: 10, payment_date: Date.new(2026, 12, 1))
    other = create(:non_employee_check, company: other_company, payment_method: "check", payment_period_type: "none",
      tax_year: nil, tax_month: nil, check_number: "3501", payable_to: "Reef Repairs")
    expect(NonEmployeeCheckListQuery.statuses_for([ own.id, other.id ], company_id: company.id)).to eq(own.id => "draft")
  end

  describe "who printed a payment" do
    let!(:check) { payment(payable_to: "Treasurer of Guam", check_number: "3201", amount: 120, payment_date: Date.new(2026, 12, 1)) }
    let!(:batch_one) { payment(payable_to: "Harbor Supply Co", check_number: "3202", amount: 40, payment_date: Date.new(2026, 12, 2)) }
    let!(:batch_two) { payment(payable_to: "Reef Repairs", check_number: "3203", amount: 60, payment_date: Date.new(2026, 12, 3)) }

    it "records the staff member on Mark Printed and shows them, apart from who recorded it paid" do
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed", headers: printer_headers, params: reviewed(check), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("non_employee_check", "printed_by_name")).to eq("Example Printer")

      log = AuditLog.where(action: "non_employee_checks#mark_printed", record_id: check.id).sole
      expect(log).to have_attributes(user_id: second_staff.id, company_id: company.id)
      expect(log.metadata).to include("check_number" => "3201", "batch" => false)

      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_paid", headers:, params: { payment_date: "2026-12-02", **reviewed(check) }, as: :json
      expect(response).to have_http_status(:ok), response.body
      row = list.fetch("non_employee_checks").find { |entry| entry["id"] == check.id }
      expect(row).to include("printed_by_name" => "Example Printer", "paid_by_name" => "Example Preparer", "payer" => nil, "list_status" => "paid")
    end

    it "records the staff member for each check of a batch print" do
      post "/api/v1/admin/non_employee_checks/mark_all_printed", headers: printer_headers, params: {
        ids: [ batch_one.id, batch_two.id ],
        reviewed: [ batch_one, batch_two ].map { |c| { id: c.id, check_number: c.check_number, version: c.review_version } }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("marked_printed")).to eq(2)

      logs = AuditLog.where(action: "non_employee_checks#mark_printed", record_id: [ batch_one.id, batch_two.id ])
      expect(logs.pluck(:record_id)).to contain_exactly(batch_one.id, batch_two.id)
      expect(logs.pluck(:user_id).uniq).to eq([ second_staff.id ])
      expect(logs.map { |entry| entry.metadata["batch"] }).to all(be(true))
      rows = list.fetch("non_employee_checks").index_by { |entry| entry["id"] }
      expect(rows.fetch(batch_one.id)["printed_by_name"]).to eq("Example Printer")
      expect(rows.fetch(batch_two.id)["printed_by_name"]).to eq("Example Printer")
    end

    it "says nothing about the printer when an older print left no record" do
      check.mark_printed!
      row = list.fetch("non_employee_checks").find { |entry| entry["id"] == check.id }
      expect(row).to include("printed_by_name" => nil, "list_status" => "printed")
      expect(row.fetch("printed_at")).to be_present
    end

    def legacy_print_log(check, at:, name: "Example Printer")
      AuditLog.create!(company_id: company.id, action: "non_employee_checks#mark_printed", record_type: "non_employee_checks",
        record_id: check.id, actor_name: name, user_id: second_staff.id, created_at: at, metadata: {})
    end

    def printed_by(check)
      list.fetch("non_employee_checks").find { |entry| entry["id"] == check.id }.fetch("printed_by_name")
    end

    it "credits an older request log only when it was written with the first print" do
      check.mark_printed!
      legacy_print_log(check, at: check.reload.printed_at + 2.seconds)
      expect(printed_by(check)).to eq("Example Printer")
    end

    it "never credits a later reprint's log with an unrecorded first print" do
      travel_to(Time.zone.parse("2026-12-01 09:00")) { check.mark_printed! }
      # An older reprint's request log, an hour later.
      legacy_print_log(check, at: Time.zone.parse("2026-12-01 10:00"))
      # A reprint recorded since prints log their actor.
      travel_to(Time.zone.parse("2026-12-01 11:00")) { check.reload.mark_printed!(actor: second_staff) }
      expect(AuditLog.where(record_id: check.id, action: "non_employee_checks#mark_printed").count).to eq(2)
      expect(printed_by(check)).to be_nil
    end

    it "records nothing when a print is refused" do
      check.update!(voided: true, voided_at: Time.current, void_reason: "Spoiled")
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed", headers: printer_headers, params: reviewed(check), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(AuditLog.where(action: "non_employee_checks#mark_printed", record_id: check.id)).to be_empty
    end
  end

  describe "a payment from a pay run" do
    let!(:period) { create(:pay_period, :committed, company:, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }

    it "carries the pay run's dates so the row can say why it exists" do
      check = payment(pay_period: period, payment_period_type: "pay_period", check_type: "tax_deposit", payment_date: Date.new(2026, 11, 20))
      row = list.fetch("non_employee_checks").find { |entry| entry["id"] == check.id }
      expect(row.fetch("pay_period")).to eq("id" => period.id, "start_date" => "2026-11-01", "end_date" => "2026-11-15", "pay_date" => "2026-11-20")
    end
  end

  describe "GET /api/v1/admin/check_register with pages" do
    let!(:checks) do
      (1..5).map do |n|
        payment(payable_to: n.odd? ? "Treasurer of Guam" : "Harbor Supply Co", check_number: "#{3300 + n}", amount: n * 10,
          payment_date: Date.new(2026, 12, n))
      end
    end

    def register(**params)
      get "/api/v1/admin/check_register", headers:, params: { from: "2026-12-01", to: "2026-12-31", **params }
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.fetch("check_register")
    end

    it "returns newest first, one page, with the summary of every matching row" do
      body = register(page: 1, per_page: 2)
      expect(body.fetch("rows").pluck("check_number")).to eq(%w[3305 3304])
      expect(body.fetch("pagination")).to include("total_count" => 5, "total_pages" => 3, "next_page" => 2)
      expect(body.dig("summary", "count")).to eq(5)
      expect(body.dig("summary", "amount")).to eq("150.0")

      expect(register(page: 3, per_page: 2).fetch("rows").pluck("check_number")).to eq(%w[3301])
    end

    it "searches payee and check number and pages within the search" do
      body = register(q: "treasurer", page: 1, per_page: 2)
      expect(body.fetch("rows").pluck("check_number")).to eq(%w[3305 3303])
      expect(body.dig("summary", "count")).to eq(3)
      expect(body.dig("pagination", "next_page")).to eq(2)
      expect(register(q: "#3302").fetch("rows").pluck("check_number")).to eq(%w[3302])
      expect(register(source: "payroll_item").fetch("rows")).to be_empty
    end

    it "shows Planned and Printed until a payment is issued" do
      checks.first.mark_printed!
      rows = register.fetch("rows").index_by { |row| row["check_number"] }
      expect(rows.fetch("3301")).to include("issue_state" => "printed")
      expect(rows.fetch("3302")).to include("issue_state" => "planned", "issue_state_on" => "2026-12-02")
    end

    it "files a printed check that isn't issued yet under prepared, not unprepared" do
      checks.first.mark_printed!
      expect(register(status: "prepared").fetch("rows").pluck("check_number")).to eq(%w[3301])
      expect(register(status: "unprepared").fetch("rows").pluck("check_number")).not_to include("3301")
    end

    it "totals every check except voided ones, so a void and its replacement count once" do
      checks.second.update!(voided: true, voided_at: Time.current, void_reason: "Spoiled in the printer")
      payment(payable_to: "Harbor Supply Co", check_number: "3306", amount: 20, payment_date: Date.new(2026, 12, 6))
      summary = register.fetch("summary")
      expect(summary).to include("count" => 6, "amount" => "170.0", "active_amount" => "150.0", "voided_count" => 1)
    end

    it "marks only checks recorded outside the app as issued outside the app" do
      checks.third.update_columns(paid_at: Time.current, paid_by_id: staff.id, issued_outside_app: true)
      checks.fourth.mark_printed!
      checks.fourth.reload.mark_paid!(actor: staff, payment_date: "2026-12-04")
      rows = register.fetch("rows").index_by { |row| row["check_number"] }
      expect(rows.fetch("3303")).to include("issued_outside_app" => true)
      expect(rows.fetch("3304")).to include("issued_outside_app" => false)
    end

    it "exports every matching row, newest first, ignoring the page" do
      get "/api/v1/admin/check_register/export", headers:, params: { from: "2026-12-01", to: "2026-12-31", q: "treasurer", page: 2, per_page: 1 }
      expect(response).to have_http_status(:ok)
      expect(CSV.parse(response.body, headers: true).map { |row| row["Check Number"] }).to eq(%w[3305 3303 3301])
    end

    it "refuses an unknown source or a bad page" do
      get "/api/v1/admin/check_register", headers:, params: { source: "elsewhere" }
      expect(response).to have_http_status(:unprocessable_entity)
      get "/api/v1/admin/check_register", headers:, params: { page: -1 }
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  # Taxes owed keeps every unpaid amount and every paid payroll in the data
  # Record payment reads, whatever year it is; the page's date control only
  # narrows the paid history it displays.
  describe "Taxes owed in the new year" do
    let(:employee) { create(:employee, company:) }

    def committed_payroll(start)
      period = create(:pay_period, :committed, company:, start_date: start, end_date: start + 13, pay_date: start + 16)
      create(:payroll_item, company:, employee:, pay_period: period,
        withholding_tax: 100, additional_withholding: 0, social_security_tax: 100, employer_social_security_tax: 100)
      PayrollLiabilityPostingService.post!(pay_period: period, actor: staff)
      period
    end

    it "keeps last December's unpaid taxes and proof-less paid checks available to Record payment" do
      unpaid_period = committed_payroll(Date.new(2026, 12, 1))
      paid_period = committed_payroll(Date.new(2026, 11, 1))
      entries = paid_period.payroll_liability_postings.first.entries.where(authority: PayrollLiabilityPostingService::GUAM_DRT)
      fit = payment(pay_period: paid_period, payment_period_type: "pay_period", check_type: "tax_deposit", payable_to: "Treasurer of Guam",
        amount: entries.sum(:amount), check_number: "3400", payment_date: Date.new(2026, 11, 20))
      PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: fit, entry_ids: entries.ids)
      fit.mark_printed!
      fit.mark_paid!(actor: staff, payment_date: "2026-11-20")
      ModuleSwitch.turn_on!(company, RemittanceSettlement::SWITCH_KEY, actor: staff, expected_id: nil,
        checks: { "payer" => "Synthetic payer approved" })

      travel_to Time.find_zone("Pacific/Guam").local(2027, 1, 12, 9) do
        get "/api/v1/admin/payroll_liability_center", headers: headers
        center = response.parsed_body.fetch("payroll_liability_center")
        obligations = center.fetch("obligations")
        unpaid = obligations.select { |row| row["pay_period_id"] == unpaid_period.id }
        expect(unpaid.map { |row| row["status"] }).to all(eq("unpaid"))
        expect(unpaid.size).to eq(2)
        paid_drt = obligations.find { |row| row["pay_period_id"] == paid_period.id && row["authority"] == PayrollLiabilityPostingService::GUAM_DRT }
        expect(paid_drt).to include("status" => "paid")
        expect(paid_drt.fetch("payments")).to eq([ {
          "id" => fit.id, "payable_to" => "Treasurer of Guam", "check_number" => "3400", "payment_method" => "check",
          "payment_date" => "2026-11-20", "paid_at" => fit.reload.paid_at.as_json, "status" => "paid", "amount" => entries.sum(:amount).to_f
        } ])
        legacy = center.fetch("payments").find { |row| row["id"] == fit.id }
        expect(legacy).to include("has_remittance_proof" => false, "voided" => false)
        expect(legacy.fetch("paid_at")).to be_present

        get "/api/v1/admin/remittance_recording", headers: headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.fetch("periods").pluck("id")).to include(unpaid_period.id, paid_period.id)

        # A linked check that needs replacement reads the same on both tabs.
        post "/api/v1/admin/check_register/events", headers:, params: { event: {
          source_type: "non_employee_check", source_id: fit.id, event_type: "replacement_required", effective_on: "2026-12-01",
          reason: "Lost in the mail", idempotency_key: SecureRandom.uuid
        } }, as: :json
        expect(response).to have_http_status(:created), response.body
        get "/api/v1/admin/payroll_liability_center", headers: headers
        linked = response.parsed_body.fetch("payroll_liability_center").fetch("obligations")
          .find { |row| row["pay_period_id"] == paid_period.id && row["authority"] == PayrollLiabilityPostingService::GUAM_DRT }
          .fetch("payments").sole
        expect(linked).to include("id" => fit.id, "status" => "replacement_needed")
        expect(list.fetch("non_employee_checks").find { |row| row["id"] == fit.id }).to include("list_status" => "replacement_needed")
      end
    end
  end
end
