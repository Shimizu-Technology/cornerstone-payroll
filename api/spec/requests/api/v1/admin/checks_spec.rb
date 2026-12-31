# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Api::V1::Admin::Checks", :check_write_guard, type: :request do
  before { ensure_verified_test_tax_years(2024, 2025, 2026) }
  let!(:company) do
    create(:company,
      name: "MoSa's Restaurant",
      next_check_number: 3000,
      check_stock_type: "bottom_check")
  end

  let!(:admin_user) do
    User.create!(
      company: company,
      email: "checks-admin@example.com",
      name: "Checks Admin",
      role: "admin",
      active: true
    )
  end

  let!(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 1),
      end_date: Date.new(2026, 3, 14),
      pay_date: Date.new(2026, 3, 19))
  end

  let!(:employee_a) { create(:employee, company: company, first_name: "Alice", last_name: "Reyes") }
  let!(:employee_b) { create(:employee, company: company, first_name: "Bob", last_name: "Santos") }

  let!(:item_a) do
    create(:payroll_item, :with_check,
      pay_period: pay_period,
      employee: employee_a,
      check_number: "3000",
      net_pay: 960.00,
      gross_pay: 1200.00,
      total_deductions: 240.00)
  end

  let!(:item_b) do
    create(:payroll_item, :with_check,
      pay_period: pay_period,
      employee: employee_b,
      check_number: "3001",
      net_pay: 840.00,
      gross_pay: 1050.00,
      total_deductions: 210.00)
  end

  let(:draft_period) { create(:pay_period, company: company, status: "draft") }
  let!(:draft_item) do
    create(:payroll_item, :with_check,
      pay_period: draft_period,
      employee: employee_a,
      check_number: "3999",
      net_pay: 500.00,
      gross_pay: 700.00,
      total_deductions: 200.00)
  end

  def reconcile_item!(item, status)
    item.mark_printed!(user: admin_user)
    item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay,
      user: admin_user,
      delivered_on: item.pay_period.pay_date,
      delivery_method: "hand_delivery",
      attestation: true
    )
    attributes = {
      source_type: "payroll_item",
      source_id: item.id,
      event_type: status,
      effective_on: database_guam_today,
      idempotency_key: SecureRandom.uuid
    }
    if status == "cleared"
      attributes.merge!(evidence_type: "bank_statement", evidence_reference: "Test statement line 12")
    else
      attributes[:reason] = "Employee reported the issued check lost"
    end
    CheckReconciliationEventService.new(company: company, actor: admin_user, attributes: attributes).call
  end

  # -----------------------------------------------------------------------
  # GET /checks (index)
  # -----------------------------------------------------------------------
  describe "GET /api/v1/admin/pay_periods/:pay_period_id/checks" do
    it "returns 200 with check list for a committed period" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"
      expect(response).to have_http_status(:ok)
      json = response.parsed_body
      expect(json["checks"].size).to eq(2)
    end

    it "includes check_status, voided, check_number fields" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"
      check = response.parsed_body["checks"].first
      expect(check).to include("check_number", "check_status", "voided", "net_pay")
    end

    it "returns meta counts" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"
      meta = response.parsed_body["meta"]
      expect(meta["total"]).to eq(2)
      expect(meta["unprinted"]).to eq(2)
      expect(meta["printed"]).to eq(0)
    end

    it "lists people, here and on the sign-off sheet, in the order their checks are numbered" do
      employee_a.update!(first_name: "Zoe", last_name: "de la Cruz")
      employee_b.update!(first_name: "Bob", last_name: "De la Cruz")
      create(:payroll_item, :with_check, pay_period: pay_period, check_number: nil,
        employee: create(:employee, company: company, first_name: "Ana", last_name: "Sanchez"))
      create(:payroll_item, :with_check, pay_period: pay_period, check_number: nil,
        employee: create(:employee, company: company, first_name: "Ivy", last_name: "Duenas"))
      items = pay_period.payroll_items.to_a
      items.each { |item| item.update_columns(check_number: nil) }
      company.assign_check_numbers!(items)

      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"
      numbers = response.parsed_body["checks"].map { |check| check["check_number"] }
      expect(numbers).to eq(numbers.sort).and have_attributes(size: 4)

      get "/api/v1/admin/reports/check_signoff_preview", params: { pay_period_id: pay_period.id }
      expect(response.parsed_body["entries"].map { |entry| entry["check_number"] }).to eq(numbers)
      expect(response.parsed_body["entries"].map { |entry| entry["name"] }).to eq([ "De la Cruz, Bob", "de la Cruz, Zoe", "Duenas, Ivy", "Sanchez, Ana" ])
    end

    it "lists direct-deposit stubs separately from paper checks" do
      deposit_employee = create(:employee, company: company, first_name: "Dina", last_name: "Deposit", payment_delivery_method: "direct_deposit")
      deposit_item = create(:payroll_item, pay_period: pay_period, employee: deposit_employee,
        payment_delivery_method: "direct_deposit", check_number: nil, gross_pay: 600, net_pay: 500)

      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("checks").map { |item| item.fetch("id") }).not_to include(deposit_item.id)
      expect(response.parsed_body.fetch("direct_deposit_items")).to include(
        a_hash_including("id" => deposit_item.id, "employee_name" => "Dina Deposit", "net_pay" => 500.0)
      )
      expect(response.parsed_body.dig("meta", "direct_deposit_count")).to eq(1)
    end

    it "serializes the effective run method after overrides in either direction" do
      employee_a.update!(payment_delivery_method: "direct_deposit")
      item_a.update!(payment_delivery_method: "paper_check")
      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"
      statement = response.parsed_body.fetch("earnings_statement_items").find { |row| row.fetch("id") == item_a.id }
      expect(statement.fetch("payment_delivery_method")).to eq("paper_check")

      employee_a.update!(payment_delivery_method: "paper_check")
      item_a.update!(payment_delivery_method: "direct_deposit", check_number: nil)
      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"
      statement = response.parsed_body.fetch("earnings_statement_items").find { |row| row.fetch("id") == item_a.id }
      expect(statement.fetch("payment_delivery_method")).to eq("direct_deposit")
    end

    it "lists zero-net wage statements without putting them in the payment queue" do
      zero_employee = create(:employee, company: company, first_name: "Avery", last_name: "Example")
      zero_item = create(:payroll_item, pay_period: pay_period, employee: zero_employee,
        gross_pay: 197.67, total_deductions: 197.67, net_pay: 0, check_number: nil)
      zero_deposit_employee = create(:employee, company: company, first_name: "Casey", last_name: "Example")
      zero_deposit = create(:payroll_item, pay_period: pay_period, employee: zero_deposit_employee,
        payment_delivery_method: "direct_deposit", gross_pay: 100, net_pay: 0, check_number: nil)
      blank_employee = create(:employee, company: company)
      blank = create(:payroll_item, pay_period: pay_period, employee: blank_employee,
        gross_pay: 0, net_pay: 0, check_number: nil)
      item_b.update!(voided: true, voided_at: Time.current, void_reason: "Cancelled test payroll")

      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"

      json = response.parsed_body
      expect(json.fetch("earnings_statement_items").map { |row| row.fetch("id") }).to contain_exactly(item_a.id, item_b.id, zero_item.id, zero_deposit.id)
      expect(json.fetch("earnings_statement_items")).to include(a_hash_including(
        "id" => zero_item.id, "gross_pay" => 197.67, "total_deductions" => 197.67,
        "net_pay" => 0.0, "statement_only" => true, "payment_delivery_method" => "paper_check"
      ))
      expect(json.fetch("checks").map { |row| row.fetch("id") }).not_to include(zero_item.id, zero_deposit.id, blank.id)
      expect(json.fetch("direct_deposit_items")).to be_empty
      expect(json.dig("meta", "earnings_statement_count")).to eq(4)
      expect(json.dig("meta", "statement_only_count")).to eq(2)
      expect(json.dig("meta", "direct_deposit_count")).to eq(0)
      expect(zero_item.reload.check_number).to be_nil
    end

    it "keeps a stable employee order instead of re-sorting by edited check number" do
      item_a.update!(check_number: "9999")

      get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"

      names = response.parsed_body["checks"].map { |check| check["employee_name"] }
      expect(names).to eq([ "Alice Reyes", "Bob Santos" ])
    end

    it "returns 422 for a draft pay period" do
      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks"
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  # -----------------------------------------------------------------------
  # POST /checks/batch_pdf
  # -----------------------------------------------------------------------
  describe "POST /api/v1/admin/pay_periods/:pay_period_id/checks/batch_pdf" do
    it "returns a combined PDF when check merging is available" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/checks/batch_pdf"
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
    end

    it "returns 422 for draft periods" do
      post "/api/v1/admin/pay_periods/#{draft_period.id}/checks/batch_pdf"
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "logs batch_downloaded events for each printable check" do
      ApplicationRecord.connection.execute("ALTER TABLE check_events DISABLE TRIGGER fill_check_events_company_id")
      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/checks/batch_pdf"
      }.to change { CheckEvent.where(event_type: "batch_downloaded").count }.by(2)
      expect(CheckEvent.where(event_type: "batch_downloaded").pluck(:company_id)).to eq([ pay_period.company_id ] * 2)
    end

    it "loads scheduled loan stub lines for every check in one query" do
      loan_line_queries = 0
      counter = lambda do |*, payload|
        next if payload[:cached] || payload[:name] == "SCHEMA"

        loan_line_queries += 1 if payload[:sql].match?(/FROM "payroll_item_loan_schedule_lines"/)
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        post "/api/v1/admin/pay_periods/#{pay_period.id}/checks/batch_pdf"
      end
      expect(response).to have_http_status(:ok)
      expect(loan_line_queries).to eq(1)
    end
  end

  describe "GET /api/v1/admin/pay_periods/:pay_period_id/checks/rehearsal_preview_pdf" do
    before do
      source_company = create(:company, organization: company.organization)
      source_batch = create(:historical_import_batch, company: source_company, status: "locked")
      company.update_columns(
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "migration_rehearsal",
        migration_source_company_id: source_company.id,
        migration_source_batch_id: source_batch.id,
        migration_rehearsal_status: "ready"
      )
      draft_period.update_columns(status: "calculated")
      draft_item.update_columns(check_number: nil)
    end

    it "renders a VOID rehearsal check without allocating a number or recording a print" do
      original_number = company.reload.next_check_number
      original_item = draft_item.reload.attributes.slice("check_number", "check_status", "check_printed_at", "check_print_count")
      void_draws = capture_void_draws

      expect {
        get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"
      }.not_to change(CheckEvent, :count)

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.headers.fetch("Cache-Control")).to eq("private, no-store")
      expect(response.headers.fetch("Content-Disposition")).to include("void_rehearsal_checks")
      expect(void_draws).to contain_exactly(*Array.new(3, hash_including(style: :bold)))
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).to include("Alice Reyes", "500.00")
      expect(text).not_to include("TEST ONLY", "NOT NEGOTIABLE", "VOID - TEST")
      expect(company.reload.next_check_number).to eq(original_number)
      expect(draft_item.reload.attributes.slice(*original_item.keys)).to eq(original_item)
      expect(draft_period.reload.status).to eq("calculated")
    end

    it "keeps every page's VOID font resources together in a multi-check preview" do
      create(:payroll_item, pay_period: draft_period, employee: employee_b, check_number: nil,
        gross_pay: 400, net_pay: 350, payment_delivery_method: "paper_check")
      void_draws = capture_void_draws

      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"

      expect(response).to have_http_status(:ok)
      pages = PDF::Reader.new(StringIO.new(response.body)).pages
      expect(pages.size).to eq(2)
      expect(pages[0].text).to include("Alice Reyes")
      expect(pages[1].text).to include("Bob Santos")
      expect(void_draws.size).to eq(6)
      expect(pages.map { |page| page.attributes.fetch(:Resources).fetch(:Font) }.uniq.size).to eq(1)
      expect(draft_period.payroll_items.where.not(check_number: nil)).to be_empty
    end

    it "allows an approved rehearsal run but never a draft or live client" do
      draft_period.update_columns(status: "approved")
      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"
      expect(response).to have_http_status(:ok)

      draft_period.update_columns(status: "draft")
      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"
      expect(response).to have_http_status(:unprocessable_entity)

      company.update_columns(payroll_environment: "live", migration_source_company_id: nil,
        migration_source_batch_id: nil, migration_rehearsal_status: nil, test_workspace_purpose: nil)
      draft_period.update_columns(status: "calculated")
      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "includes every eligible employee as a separate standard-layout PDF page" do
      create(:payroll_item, pay_period: draft_period, employee: employee_b,
        gross_pay: 800, net_pay: 600, total_deductions: 200)
      void_draws = capture_void_draws

      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"

      expect(response).to have_http_status(:ok)
      expect(void_draws).to contain_exactly(*Array.new(6, hash_including(style: :bold)))
      pages = PDF::Reader.new(StringIO.new(response.body)).pages
      expect(pages.size).to eq(2)
      expect(pages.map(&:text).join("\n")).to include("Alice Reyes", "Bob Santos")
      expect(pages.map(&:text).none? { |text| text.match?(/TEST ONLY|NOT NEGOTIABLE|VOID - TEST/) }).to be(true)
    end

    it "marks every occupied First Hawaiian slot as a rehearsal preview" do
      company.update_columns(check_stock_type: "first_hawaiian_4up")
      create(:payroll_item, pay_period: draft_period, employee: employee_b,
        gross_pay: 800, net_pay: 600, total_deductions: 200)
      void_draws = capture_void_draws

      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"

      expect(response).to have_http_status(:ok)
      expect(void_draws).to contain_exactly(*Array.new(2, hash_including(style: :bold)))
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).not_to match(/TEST ONLY|NOT NEGOTIABLE|VOID - TEST/)
      expect(text).to include("Alice Reyes", "Bob Santos")
    end

    it "excludes direct deposit and refuses an empty paper-check preview" do
      deposit_employee = create(:employee, company: company, first_name: "Dina", last_name: "Deposit",
        payment_delivery_method: "direct_deposit")
      create(:payroll_item, pay_period: draft_period, employee: deposit_employee,
        payment_delivery_method: "direct_deposit", gross_pay: 600, net_pay: 500)

      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).to include("Alice Reyes")
      expect(text).not_to include("Dina Deposit")

      draft_item.update_columns(net_pay: 0)
      get "/api/v1/admin/pay_periods/#{draft_period.id}/checks/rehearsal_preview_pdf"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("No positive-net paper checks")
    end
  end

  # -----------------------------------------------------------------------
  # POST /checks/mark_all_printed
  # -----------------------------------------------------------------------
  describe "POST /api/v1/admin/pay_periods/:pay_period_id/checks/mark_all_printed" do
    it "marks all unprinted checks as printed" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/checks/mark_all_printed"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["marked_printed"]).to eq(2)
    end

    it "sets check_printed_at on each item" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/checks/mark_all_printed"
      expect(item_a.reload.check_printed_at).to be_present
      expect(item_b.reload.check_printed_at).to be_present
    end

    it "does not double-mark already printed items" do
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/checks/mark_all_printed"
      expect(response.parsed_body["marked_printed"]).to eq(1)
    end
  end

  # -----------------------------------------------------------------------
  # GET /payroll_items/:id/check (single PDF)
  # -----------------------------------------------------------------------
  describe "GET /api/v1/admin/payroll_items/:payroll_item_id/check" do
    it "returns a PDF" do
      get "/api/v1/admin/payroll_items/#{item_a.id}/check"
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
    end

    it "returns a PDF for a voided item too" do
      item_a.update!(voided: true, voided_at: Time.current, void_reason: "Test void reason here")
      get "/api/v1/admin/payroll_items/#{item_a.id}/check"
      expect(response).to have_http_status(:ok)
    end

    it "explains which name to fix when the check can't print it" do
      item_a.employee.update!(first_name: "Test", last_name: "🦄")
      get "/api/v1/admin/payroll_items/#{item_a.id}/check"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "unprintable_name")
      expect(response.parsed_body["error"]).to include("Test 🦄", "Latin letters")
    end

    it "returns 422 for an uncommitted pay period" do
      get "/api/v1/admin/payroll_items/#{draft_item.id}/check"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/committed pay periods/)
    end
  end

  # -----------------------------------------------------------------------
  # POST /payroll_items/:id/check/mark_printed
  # -----------------------------------------------------------------------
  describe "POST /api/v1/admin/payroll_items/:payroll_item_id/check/mark_printed" do
    it "returns 200 and sets check_printed_at" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_printed"
      expect(response).to have_http_status(:ok)
      expect(item_a.reload.check_printed_at).to be_present
    end

    it "flags already_printed: false on first print" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_printed"
      expect(response.parsed_body["already_printed"]).to be false
    end

    it "flags already_printed: true on subsequent print" do
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_printed"
      expect(response.parsed_body["already_printed"]).to be true
    end

    it "returns 422 for voided items" do
      item_a.update!(voided: true, voided_at: Time.current, void_reason: "Paper jam in printer tray")
      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_printed"
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "returns 422 for uncommitted pay periods" do
      post "/api/v1/admin/payroll_items/#{draft_item.id}/check/mark_printed"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/committed pay periods/)
    end
  end

  describe "POST /api/v1/admin/payroll_items/:payroll_item_id/check/mark_delivered" do
    it "returns the delivered item in the standard data and meta envelope" do
      item_a.mark_printed!(user: admin_user)

      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_delivered", params: {
        delivered_on: "2026-03-19",
        delivery_method: "hand_delivery",
        attestation: true,
        expected_check_number: "3000",
        expected_net_pay: "960.00",
        expected_fingerprint: item_a.issue_fingerprint,
        evidence_reference: "Front desk log 18"
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "payroll_item", "check_status")).to eq("delivered")
      expect(response.parsed_body.dig("meta", "already_delivered")).to be(false)
      expect(item_a.check_events.deliveries.last).to have_attributes(
        effective_on: Date.new(2026, 3, 19),
        evidence_type: "hand_delivery",
        evidence_reference: "Front desk log 18"
      )
    end

    it "returns the standard error envelope when delivery is not allowed" do
      post "/api/v1/admin/payroll_items/#{draft_item.id}/check/mark_delivered", params: {
        delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("error" => match(/committed/), "details" => include("base"))
    end

    it "requires the reviewed number, so an old screen can't record a reissued check" do
      item_b.mark_printed!(user: admin_user)
      fingerprint_before_reissue = item_b.reload.issue_fingerprint
      post "/api/v1/admin/payroll_items/#{item_b.id}/reprint", params: { expected_check_number: item_b.check_number, reason: "Lost check, stop payment requested", replacement_check_number: "3789" }
      expect(response).to have_http_status(:created)
      expect(item_b.reload.check_number).to eq("3789")
      item_b.mark_printed!(user: admin_user)
      old_screen = { delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true }
      path = "/api/v1/admin/payroll_items/#{item_b.id}/check/mark_delivered"

      post path, params: old_screen
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Refresh and review the check before recording it as issued")

      post path, params: old_screen.merge(expected_check_number: "3789")
      expect(response.parsed_body["error"]).to eq("Refresh and review the check before recording it as issued")

      post path, params: old_screen.merge(expected_check_number: "3001", expected_net_pay: "840.00", expected_fingerprint: item_b.reload.issue_fingerprint)
      expect(response.parsed_body["code"]).to eq("check_changed")
      post path, params: old_screen.merge(expected_check_number: "3789", expected_net_pay: "839.99", expected_fingerprint: item_b.reload.issue_fingerprint)
      expect(response.parsed_body["code"]).to eq("check_changed")
      post path, params: old_screen.merge(expected_check_number: "3789", expected_net_pay: "840.00")
      expect(response.parsed_body["error"]).to eq("Refresh and review the check before recording it as issued")
      post path, params: old_screen.merge(expected_check_number: "3789", expected_net_pay: "840.00", expected_fingerprint: fingerprint_before_reissue)
      expect(response.parsed_body["code"]).to eq("check_changed")
      expect(item_b.check_events.deliveries).to be_empty

      post path, params: old_screen.merge(expected_check_number: "3789", expected_net_pay: "840.00", expected_fingerprint: item_b.reload.issue_fingerprint)
      expect(response).to have_http_status(:ok)
      expect(item_b.check_events.deliveries.sole.check_number).to eq("3789")
    end

    it "never gives a voided check's number back, so an old request can't record the reissued check" do
      retired = "Check number 3000 belongs to a check that was voided or replaced. Use a new number."
      item_a.mark_printed!(user: admin_user)
      old_request = { delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true,
                      expected_check_number: "3000", expected_net_pay: "960.00", expected_fingerprint: item_a.reload.issue_fingerprint }
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check, stop payment requested", replacement_check_number: "3789" }
      expect(response).to have_http_status(:created)

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number", params: { check_number: "3000", reason: "Back to the old number" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(retired)
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers",
        params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "3000" } ] }
      expect(response).to have_http_status(:unprocessable_entity)
      # The worksheet names the voided check (Checks & payments Phase B).
      expect(response.parsed_body["error"]).to start_with("Check number 3000 belongs to voided check #3000")
      post "/api/v1/admin/payroll_items/#{item_b.id}/reprint", params: { expected_check_number: item_b.check_number, reason: "Damaged in the printer tray", replacement_check_number: "3000" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(retired)
      expect(item_a.reload.check_number).to eq("3789")

      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_delivered", params: old_request
      expect(response.parsed_body["code"]).to eq("check_changed")

      # Older data that already carries the dead number is refused under the delivery lock.
      item_a.update_columns(check_number: "3000")
      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_delivered", params: old_request.merge(expected_fingerprint: item_a.reload.issue_fingerprint)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(retired)
      expect(item_a.check_events.deliveries).to be_empty
    end

    it "compares check numbers as numbers, so leading zeros can't bring back a voided number or slip past another check" do
      retired = "Check number 03000 belongs to a check that was voided or replaced. Use a new number."
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check, stop payment requested", replacement_check_number: "3789" }
      expect(response).to have_http_status(:created)

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number", params: { check_number: "03000", reason: "Back to the old number" }
      expect(response.parsed_body["error"]).to eq(retired)
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers",
        params: { changes: [ { source_type: "payroll_item", source_id: item_a.id, check_number: "03000" } ] }
      # The worksheet names the voided check (Checks & payments Phase B).
      expect(response.parsed_body["error"]).to start_with("Check number 03000 belongs to voided check #3000")
      post "/api/v1/admin/payroll_items/#{item_b.id}/reprint", params: { expected_check_number: item_b.check_number, reason: "Damaged in the printer tray", replacement_check_number: "003000" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(item_a.reload.check_number).to eq("3789")

      # Printed and recorded with a padded copy of the voided number (older data): refused under the lock.
      item_a.update_columns(check_number: "03000")
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_delivered", params: {
        delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true,
        expected_check_number: "03000", expected_net_pay: "960.00", expected_fingerprint: item_a.reload.issue_fingerprint
      }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(retired)
      expect(item_a.check_events.deliveries).to be_empty

      # A standalone check numbered 03128 holds 3128 for payroll too, and the other way round.
      standalone = create(:non_employee_check, company: company, pay_period: pay_period, check_number: "03128")
      patch "/api/v1/admin/payroll_items/#{item_b.id}/check_number", params: { check_number: "3128", reason: "Match the stock" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/already used by a non-employee check/)
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers",
        params: { changes: [ { source_type: "payroll_item", source_id: item_b.id, check_number: "3128" } ] }
      expect(response).to have_http_status(:unprocessable_entity)
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers",
        params: { changes: [ { source_type: "non_employee_check", source_id: standalone.id, **reviewed_worksheet_row(standalone), check_number: "3001" } ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(item_b.reload.check_number).to eq("3001")
      expect(standalone.reload.check_number).to eq("03128")

      # The next number handed out skips a replaced check's number, written with padding.
      company.update_columns(next_check_number: 3790)
      item_b.update_columns(replaced_check_number: "03790")
      expect(company.reload.next_check_number!).to eq("3791")
    end

    it "recognizes a retried delivery before checking the number, and after the payee's address changed" do
      item_b.mark_printed!(user: admin_user)
      request = { delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true,
                  expected_check_number: "3001", expected_net_pay: "840.00", expected_fingerprint: item_b.reload.issue_fingerprint }
      path = "/api/v1/admin/payroll_items/#{item_b.id}/check/mark_delivered"
      post path, params: request
      expect(response).to have_http_status(:ok)
      expect(item_b.check_events.deliveries.sole.details).to include("reviewed_fingerprint" => request[:expected_fingerprint])

      # The payee moved after the check went out, and older data marks 3001 voided elsewhere.
      item_b.employee.update_columns(address_line1: "12 Later Move Rd")
      CheckEvent.create!(payroll_item: item_a, event_type: "voided", check_number: "03001", effective_on: pay_period.pay_date,
        reason: "Older padded void")
      post path, params: request
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("meta", "already_delivered")).to be(true)
      expect(item_b.check_events.deliveries.count).to eq(1)

      # A request reviewed against something else is still refused.
      post path, params: request.merge(expected_fingerprint: "0" * 64)
      expect(response.parsed_body["code"]).to eq("check_changed")
    end

    it "records a check whose real number has a leading zero, and records it again as the same delivery" do
      item_b.update_columns(check_number: "03127")
      item_b.mark_printed!(user: admin_user)
      request = { delivered_on: "2026-03-19", delivery_method: "hand_delivery", attestation: true,
                  expected_check_number: "03127", expected_net_pay: "840.00", expected_fingerprint: item_b.reload.issue_fingerprint }
      path = "/api/v1/admin/payroll_items/#{item_b.id}/check/mark_delivered"

      post path, params: request
      expect(response).to have_http_status(:ok)
      post path, params: request
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("meta", "already_delivered")).to be(true)
      expect(item_b.check_events.deliveries.sole.check_number).to eq("03127")
    end

    it "keeps a voided or used number off a draft paycheck, padded or not" do
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check, stop payment requested", replacement_check_number: "3789" }
      expect(response).to have_http_status(:created)

      patch "/api/v1/admin/pay_periods/#{draft_period.id}/payroll_items/#{draft_item.id}",
        params: { payroll_item: { check_number: "03000" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Check number 03000 belongs to a check that was voided or replaced. Use a new number.")
      patch "/api/v1/admin/pay_periods/#{draft_period.id}/payroll_items/#{draft_item.id}",
        params: { payroll_item: { check_number: "03001" } }, as: :json
      expect(response.parsed_body["error"]).to eq("Check number 03001 is already used by another check")
      expect(draft_item.reload.check_number).to eq("3999")

      # A free number is stored as the check will print it, without padding spaces.
      patch "/api/v1/admin/pay_periods/#{draft_period.id}/payroll_items/#{draft_item.id}",
        params: { payroll_item: { check_number: " 3998 " } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft_item.reload.check_number).to eq("3998")
    end

    it "applies the same rules, under the check write lock, to a number typed on a new draft paycheck" do
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check, stop payment requested", replacement_check_number: "3789" }
      expect(response).to have_http_status(:created)
      path = "/api/v1/admin/pay_periods/#{draft_period.id}/payroll_items"

      post path, params: { employee_id: employee_b.id, payroll_item: { hours_worked: 8, check_number: "03000" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Check number 03000 belongs to a check that was voided or replaced. Use a new number.")
      post path, params: { employee_id: employee_b.id, payroll_item: { hours_worked: 8, check_number: "03001" } }, as: :json
      expect(response.parsed_body["error"]).to eq("Check number 03001 is already used by another check")
      expect(draft_period.payroll_items.where(employee: employee_b)).to be_empty

      locked = []
      allow(CheckWriteLock).to receive(:lock!).and_wrap_original { |original, **kwargs| locked << kwargs; original.call(**kwargs) }
      post path, params: { employee_id: employee_b.id, payroll_item: { hours_worked: 8, check_number: " 3997 " } }, as: :json
      expect(response).to have_http_status(:created), response.body
      expect(draft_period.payroll_items.find_by!(employee: employee_b).check_number).to eq("3997")
      expect(locked).to include(company_id: company.id, pay_period_ids: [ draft_period.id ])
    end

    it "treats only true, \"true\" and \"1\" as an attestation" do
      item_a.mark_printed!(user: admin_user)
      path = "/api/v1/admin/payroll_items/#{item_a.id}/check/mark_delivered"
      base = { delivered_on: "2026-03-19", delivery_method: "hand_delivery", expected_check_number: "3000", expected_net_pay: "960",
               expected_fingerprint: item_a.issue_fingerprint }

      [ base.merge(attestation: "no"), base.merge(attestation: "false"), base.merge(attestation: "0"), base ].each do |params|
        post path, params: params
        expect(response.parsed_body["error"]).to eq("Confirm the delivery attestation")
      end
      expect(item_a.check_events.deliveries).to be_empty
    end
  end

  describe "GET /api/v1/admin/pay_periods/:pay_period_id/checks/issue_review" do
    let(:review_path) { "/api/v1/admin/pay_periods/#{pay_period.id}/checks/issue_review" }

    it "shows each check's number, amount, legal payee and mailing address, with the fingerprint that records it" do
      get review_path, params: { payroll_item_ids: [ item_b.id, item_a.id ] }

      expect(response).to have_http_status(:ok)
      rows = response.parsed_body.dig("data", "checks")
      expect(rows.map { |row| row["payroll_item_id"] }).to eq([ item_a.id, item_b.id ])
      expect(rows.first).to include("check_number" => "3000", "net_pay" => "960.0", "payee" => item_a.employee.legal_name,
        "payee_address" => item_a.employee.full_address.presence, "fingerprint" => item_a.issue_fingerprint)
    end

    it "refuses a check from another pay period or too many at once" do
      other_period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 17))
      other = create(:payroll_item, :with_check, pay_period: other_period, employee: item_a.employee, check_number: "3900", net_pay: 100, gross_pay: 120, total_deductions: 20)
      get review_path, params: { payroll_item_ids: [ item_a.id, other.id ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Some of these checks are not part of this pay period. Refresh and try again.")

      get review_path, params: { payroll_item_ids: (1..(CheckDeliveryBatch::MAX_CHECKS + 1)).to_a }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Review #{CheckDeliveryBatch::MAX_CHECKS} checks or fewer at a time")
    end
  end

  describe "POST /api/v1/admin/pay_periods/:pay_period_id/checks/mark_all_delivered" do
    let(:batch_path) { "/api/v1/admin/pay_periods/#{pay_period.id}/checks/mark_all_delivered" }
    let(:handoff) do
      { delivered_on: "2026-03-19", delivery_method: "mail", attestation: true, evidence_reference: "USPS receipt 44", note: "Mailed to the office" }
    end

    def reviewed(*items)
      items.map { |item| { payroll_item_id: item.id, check_number: item.check_number, net_pay: item.net_pay.to_s, fingerprint: item.reload.issue_fingerprint } }
    end

    def delivery_audits
      AuditLog.where(action: "checks#mark_delivered")
    end

    before do
      # Renumbering here stays below the next check number, so no counter
      # confirmation is asked.
      company.update_columns(next_check_number: 3200)
      item_a.mark_printed!(user: admin_user)
      item_b.mark_printed!(user: admin_user)
    end

    it "records one handoff for every selected check, with the same event and activity entry as one at a time" do
      expect {
        post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))
      }.to change { delivery_audits.count }.by(2)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["meta"]).to eq("recorded_count" => 2, "already_delivered_count" => 0)
      expect(response.parsed_body.dig("data", "payroll_items").map { |item| item["check_status"] }).to eq(%w[delivered delivered])
      [ item_a, item_b ].each do |item|
        expect(item.check_events.deliveries.sole).to have_attributes(
          check_number: item.check_number,
          effective_on: Date.new(2026, 3, 19),
          evidence_type: "mail",
          evidence_reference: "USPS receipt 44",
          reason: "Mailed to the office",
          user_id: admin_user.id,
          details: include("attested" => true, "reviewed_fingerprint" => a_string_matching(/\A\h{64}\z/))
        )
        expect(item.reload.check_status).to eq("delivered")
      end
      logs = delivery_audits.order(:id)
      expect(logs.map { |log| log.metadata["payroll_item_id"] }).to contain_exactly(item_a.id, item_b.id)
      expect(logs.map(&:subject_name)).to contain_exactly("Alice Reyes", "Bob Santos")
      expect(logs.map { |log| log.metadata["pay_period_id"] }.uniq).to eq([ pay_period.id ])
    end

    it "refuses the whole batch when a check was renumbered after it was reviewed" do
      reviewed_before = reviewed(item_a, item_b)
      patch "/api/v1/admin/payroll_items/#{item_b.id}/check_number", params: { check_number: "3175", reason: "Matched the printed stock" }
      expect(response).to have_http_status(:ok)
      expect(item_b.reload.check_number).to eq("3175")

      expect {
        post batch_path, params: handoff.merge(checks: reviewed_before)
      }.not_to change(CheckEvent.deliveries, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include(
        "error" => "A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.",
        "code" => "check_changed"
      )
      expect(delivery_audits).to be_empty
      expect(item_a.reload.check_status).to eq("printed")
    end

    it "says the numbers changed, not that the package is old, when a prepared check was renumbered" do
      item_c = create(:payroll_item, :with_check, pay_period: pay_period,
        employee: create(:employee, company: company, first_name: "Carmen", last_name: "Diaz"),
        check_number: "3002", net_pay: 500.00, gross_pay: 600.00, total_deductions: 100.00)
      item_c.mark_package_prepared!(user: admin_user)
      reviewed_before = reviewed(item_a, item_c)
      patch "/api/v1/admin/payroll_items/#{item_c.id}/check_number", params: { check_number: "3176", reason: "Matched the printed stock" }
      expect(response).to have_http_status(:ok)

      post batch_path, params: handoff.merge(checks: reviewed_before)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include(
        "error" => "A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.", "code" => "check_changed"
      )
      expect(CheckEvent.deliveries).to be_empty
    end

    it "refuses malformed check rows with a plain message" do
      [ [ 123 ], [ "3000" ], { "0" => "x" } ].each do |rows|
        post batch_path, params: handoff.merge(checks: rows), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq("Each check needs its payroll item, check number, amount and review fingerprint")
      end
      expect(CheckEvent.deliveries).to be_empty
    end

    it "treats only true, \"true\" and \"1\" as yes" do
      %w[no false 0 yes].each do |answer|
        post batch_path, params: handoff.merge(attestation: answer, checks: reviewed(item_a))
        expect(response.parsed_body["error"]).to eq("Confirm the delivery attestation")
      end
      post batch_path, params: handoff.except(:attestation).merge(checks: reviewed(item_a))
      expect(response.parsed_body["error"]).to eq("Confirm the delivery attestation")
      expect(CheckEvent.deliveries).to be_empty

      post batch_path, params: handoff.merge(attestation: "1", checks: reviewed(item_a))
      expect(response).to have_http_status(:ok)
    end

    it "refuses a check sent without the number, amount or fingerprint that was reviewed" do
      fingerprint = item_a.issue_fingerprint
      [ { check_number: "", net_pay: "960.00", fingerprint: fingerprint }, { check_number: "3000", fingerprint: fingerprint },
        { check_number: "3000", net_pay: "abc", fingerprint: fingerprint }, { check_number: "3000", net_pay: "", fingerprint: fingerprint },
        { check_number: "3000", net_pay: "960.00" }, { check_number: "3000", net_pay: "960.00", fingerprint: " " } ].each do |fields|
        post batch_path, params: handoff.merge(checks: [ { payroll_item_id: item_a.id }.merge(fields) ])

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq("Refresh and review the check before recording it as issued")
      end
      expect(CheckEvent.deliveries).to be_empty
    end

    it "refuses the whole batch when a payee's legal name or mailing address changed after it was reviewed, on every check stock" do
      # First Hawaiian four-up stock prints no mailing address, so the review binds it on its own.
      %w[first_hawaiian_4up bottom_check].product(%i[legal_name address]).each_with_index do |(stock, change), index|
        company.update_columns(check_stock_type: stock)
        reviewed_before = reviewed(item_a, item_b)
        employee = item_b.employee
        if change == :legal_name
          employee.update_columns(last_name: "Santos-Cruz#{index}")
        else
          employee.update_columns(address_line1: "#{88 + index} New Mailing Rd")
        end

        post batch_path, params: handoff.merge(checks: reviewed_before)

        expect(response.parsed_body).to include("error" => "A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.", "code" => "check_changed"), "#{stock} #{change}"
        expect(CheckEvent.deliveries).to be_empty
      end

      post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))
      expect(response).to have_http_status(:ok)
    end

    it "refuses a check renumbered away and back after it was reviewed, though its number and amount match again" do
      item_a.mark_printed!(user: admin_user)
      reviewed_before = reviewed(item_a)
      [ "3175", "3000" ].each do |number|
        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number", params: { check_number: number, reason: "Matched the printed stock" }
        expect(response).to have_http_status(:ok)
      end

      post batch_path, params: handoff.merge(checks: reviewed_before)

      expect(response.parsed_body["code"]).to eq("check_changed")
      expect(CheckEvent.deliveries).to be_empty
    end

    it "refuses the whole batch when a check's amount changed after it was reviewed" do
      reviewed_before = reviewed(item_a, item_b)
      item_b.update_columns(net_pay: 841.00)

      post batch_path, params: handoff.merge(checks: reviewed_before)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include(
        "error" => "A check changed since you opened this (its number, amount, payee or address, or it was reissued). Review and try again.", "code" => "check_changed"
      )
      expect(CheckEvent.deliveries).to be_empty
    end

    it "refuses the whole batch when a check was reissued after it was reviewed" do
      reviewed_before = reviewed(item_a, item_b)
      post "/api/v1/admin/payroll_items/#{item_b.id}/reprint", params: { expected_check_number: item_b.check_number, reason: "Lost check, stop payment requested", replacement_check_number: "3789" }
      expect(response).to have_http_status(:created)
      item_b.reload.mark_printed!(user: admin_user)

      post batch_path, params: handoff.merge(checks: reviewed_before)

      expect(response.parsed_body["code"]).to eq("check_changed")
      expect(CheckEvent.deliveries).to be_empty

      post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b.reload))
      expect(response).to have_http_status(:ok)
      expect(item_b.check_events.deliveries.sole.check_number).to eq("3789")
    end

    it "takes the release locks once and keeps the query count flat for a 20-check batch" do
      more = 18.times.map do |index|
        create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company),
          check_number: (3100 + index).to_s, net_pay: 500.00, gross_pay: 600.00, total_deductions: 100.00)
          .tap { |item| item.mark_printed!(user: admin_user) }
      end
      checks = reviewed(item_a, item_b, *more)
      company_locks = 0
      queries = 0
      counter = lambda do |*, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]

        queries += 1
        company_locks += 1 if payload[:sql].match?(/FROM "companies".*FOR UPDATE/m)
      end

      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        post batch_path, params: handoff.merge(checks: checks)
      end

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("meta", "recorded_count")).to eq(20)
      # Measured at 349: about 15 per check (its own row lock, delivered event, activity entry,
      # the rendered inputs its fingerprint covers, time-tracking evidence and the cutover
      # fence read of LegacyContinuityGuard) plus a fixed cost. The parent locks are taken
      # once. Prepared checks: check_delivery_batch_budget_spec.rb.
      expect(company_locks).to eq(1)
      expect(queries).to be <= 360
    end

    it "is safe to send again: checks already recorded are left alone and nothing is added" do
      post batch_path, params: handoff.merge(checks: reviewed(item_a))
      expect(response).to have_http_status(:ok)

      expect {
        post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))
      }.to change { delivery_audits.count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["meta"]).to eq("recorded_count" => 1, "already_delivered_count" => 1)
      expect(item_a.check_events.deliveries.count).to eq(1)
      expect(item_b.check_events.deliveries.count).to eq(1)

      post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))
      expect(response.parsed_body["meta"]).to eq("recorded_count" => 0, "already_delivered_count" => 2)
    end

    it "keeps one issued event per check when batches and single records overlap" do
      item_c = create(:payroll_item, :with_check, pay_period: pay_period,
        employee: create(:employee, company: company, first_name: "Carmen", last_name: "Diaz"),
        check_number: "3002", net_pay: 500.00, gross_pay: 600.00, total_deductions: 100.00)
      item_c.mark_printed!(user: admin_user)

      post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))
      post "/api/v1/admin/payroll_items/#{item_b.id}/check/mark_delivered", params: handoff.merge(expected_check_number: "3001", expected_net_pay: "840.0", expected_fingerprint: item_b.reload.issue_fingerprint)
      expect(response.parsed_body.dig("meta", "already_delivered")).to be(true)
      post batch_path, params: handoff.merge(checks: reviewed(item_b, item_c))
      expect(response.parsed_body["meta"]).to eq("recorded_count" => 1, "already_delivered_count" => 1)

      expect([ item_a, item_b, item_c ].map { |item| item.check_events.deliveries.count }).to eq([ 1, 1, 1 ])
    end

    it "records nothing when one check cannot be recorded, and names that check" do
      unprepared = create(:payroll_item, :with_check, pay_period: pay_period,
        employee: create(:employee, company: company, first_name: "Carmen", last_name: "Diaz"),
        check_number: "3002", net_pay: 500.00, gross_pay: 600.00, total_deductions: 100.00)

      expect {
        post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b, unprepared))
      }.not_to change(CheckEvent.deliveries, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        "Check #3002 for Carmen Diaz: Generate a current check package before marking it delivered. Nothing was recorded."
      )
      expect(delivery_audits).to be_empty
      expect(item_a.reload.check_status).to eq("printed")
    end

    it "refuses a voided check inside the batch without recording the others" do
      item_b.void!(user: admin_user, reason: "Printer jam destroyed this check")

      post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/Check #3001 for Bob Santos: Cannot mark a voided check as delivered/)
      expect(item_a.check_events.deliveries).to be_empty
    end

    it "checks the shared handoff details once before touching any check" do
      [
        [ handoff.merge(attestation: false), "Confirm the delivery attestation" ],
        [ handoff.merge(delivery_method: "carrier_pigeon"), "Select how the check was delivered" ],
        [ handoff.merge(delivered_on: (PayrollBusinessClock.today + 2).iso8601), "Issue date cannot be in the future" ],
        [ handoff.merge(delivered_on: "03/19/2026"), "Delivery date is invalid" ],
        [ handoff.merge(delivered_on: "2026-02-28"), "Issue date cannot be before the pay period starts (Mar 1, 2026)" ]
      ].each do |params, message|
        post batch_path, params: params.merge(checks: reviewed(item_a, item_b))
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq(message)
      end
      expect(CheckEvent.deliveries).to be_empty
    end

    it "refuses checks from another pay period or company, and empty selections" do
      draft_item
      other_company = create(:company, name: "Other Client")
      other_period = create(:pay_period, :committed, company: other_company,
        start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
      other_item = create(:payroll_item, :with_check, pay_period: other_period,
        employee: create(:employee, company: other_company), check_number: "7000", net_pay: 100, gross_pay: 120, total_deductions: 20)

      [ draft_item, other_item ].each do |foreign|
        post batch_path, params: handoff.merge(checks: reviewed(item_a) + [ { payroll_item_id: foreign.id, check_number: foreign.check_number, net_pay: foreign.net_pay.to_s, fingerprint: "f" * 64 } ])
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to match(/not part of this pay period/)
      end

      post "/api/v1/admin/pay_periods/#{other_period.id}/checks/mark_all_delivered",
        params: handoff.merge(checks: [ { payroll_item_id: other_item.id, check_number: "7000", net_pay: "100", fingerprint: "f" * 64 } ])
      expect(response).to have_http_status(:not_found)

      post batch_path, params: handoff.merge(checks: [ { payroll_item_id: "", check_number: "3000", net_pay: "960", fingerprint: "f" * 64 } ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Each check needs its payroll item, check number, amount and review fingerprint")
      expect(CheckEvent.deliveries).to be_empty
    end

    it "refuses a pay period that is not committed" do
      post "/api/v1/admin/pay_periods/#{draft_period.id}/checks/mark_all_delivered",
        params: handoff.merge(checks: reviewed(draft_item))

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("error" => match(/committed pay periods/), "details" => include("base"))
    end

    context "with linked time tracking hours" do
      let!(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
      let!(:time_tracking_import) do
        create(:time_tracking_import, :finalized_aire_batch, pay_period: pay_period, time_tracking_source: source,
          status: "applied", applied_at: Time.current)
      end
      let!(:manual_allocation) do
        TimeTrackingManualAllocation.create!(company: company, time_tracking_source: source,
          pay_period: pay_period, payroll_item: item_b, employee: employee_b, created_by: admin_user,
          source_user_uuid: SecureRandom.uuid, source_time_entry_id: "41", source_time_entry_version: 2,
          original_work_date: pay_period.start_date, regular_hours: 5, overtime_hours: 0,
          reconciliation_note: "Synthetic committed source hours", status: "committed", remote_allocation_id: "501", remote_version: 0)
      end

      before do
        allow(AirePayrollEntryStatusSyncJob).to receive(:perform_later).and_return(true)
        allow(AireManualAllocationSyncJob).to receive(:perform_later).and_return(true)
        allow(AirePayrollEntryAcknowledgement).to receive(:dispatch_pending!).and_call_original
        TimeTrackingEntryAllocation.create!(
          company: company, time_tracking_source: source, time_tracking_import: time_tracking_import,
          pay_period: pay_period, payroll_item: item_a, employee: employee_a,
          source_user_id: "aire-user-1", source_user_uuid: SecureRandom.uuid, source_time_entry_id: "1508",
          line_key: "flight:3000", source_kind: "current", original_work_date: pay_period.start_date,
          category_snapshot: { "name" => "Flight Hours" }, total_hours: 8, regular_hours: 8, overtime_hours: 0
        )
      end

      def issued_receipt_ids
        AirePayrollEntryAcknowledgement.where(payroll_item: item_a, status: "payment_issued").pluck(:id)
      end

      it "marks the linked hours paid and sends both syncs exactly as recording the checks alone does" do
        post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))

        expect(response).to have_http_status(:ok)
        expect(item_a.aire_payroll_entry_acknowledgements.where(status: "payment_issued").sole).to have_attributes(
          payment_method: "paper_check",
          payment_reference: "3000",
          source_time_entry_id: "1508"
        )
        expect(AirePayrollEntryAcknowledgement).to have_received(:dispatch_pending!).with(ids: issued_receipt_ids).once
        expect(AireManualAllocationSyncJob).to have_received(:perform_later).with(manual_allocation.id).once
      end

      it "sends no further sync on a resend" do
        post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))
        post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))

        expect(response.parsed_body["meta"]).to eq("recorded_count" => 0, "already_delivered_count" => 2)
        expect(AirePayrollEntryAcknowledgement).to have_received(:dispatch_pending!).once
        expect(AireManualAllocationSyncJob).to have_received(:perform_later).once
      end

      it "sends nothing when the batch is rolled back after an earlier check was recorded" do
        # Item A (3000) is recorded first, then item B (3001) is refused and the batch rolls back.
        allocation_a = TimeTrackingManualAllocation.create!(company: company, time_tracking_source: source,
          pay_period: pay_period, payroll_item: item_a, employee: employee_a, created_by: admin_user,
          source_user_uuid: SecureRandom.uuid, source_time_entry_id: "42", source_time_entry_version: 2,
          original_work_date: pay_period.start_date, regular_hours: 3, overtime_hours: 0,
          reconciliation_note: "Synthetic committed source hours", status: "committed", remote_allocation_id: "502", remote_version: 0)
        item_b.update_columns(check_printed_at: nil, check_prepared_at: nil)

        post batch_path, params: handoff.merge(checks: reviewed(item_a, item_b))

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to start_with("Check #3001 for Bob Santos:")
        expect(issued_receipt_ids).to be_empty
        expect(AirePayrollEntryAcknowledgement).not_to have_received(:dispatch_pending!)
        expect(AireManualAllocationSyncJob).not_to have_received(:perform_later).with(allocation_a.id)
        expect(AireManualAllocationSyncJob).not_to have_received(:perform_later)
      end
    end

    describe "who may record" do
      def sign_in_as(user)
        user.update!(clerk_id: "user_#{SecureRandom.hex(6)}")
        allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
        allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token)
          .and_return({ "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
        { "Authorization" => "Bearer fake.jwt.token" }
      end

      it "refuses client portal users, managers and viewers alike, as staff-only" do
        %w[manager viewer].each do |level|
          client = create(:user, company: company, role: "client", client_access_level: level)
          CompanyAssignment.create!(user: client, company: company)
          post batch_path, params: handoff.merge(checks: reviewed(item_a)), headers: sign_in_as(client).merge("X-Company-Id" => company.id.to_s)
          expect(response).to have_http_status(:forbidden)
          expect(response.parsed_body["error"]).to eq("Staff access required")
        end
        expect(CheckEvent.deliveries).to be_empty
      end

      context "in a test workspace" do
        let(:workspace) do
          create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
            test_workspace_purpose: "training_replay", migration_source_company: company, migration_rehearsal_status: "ready")
        end

        def post_in_workspace(level)
          user = create(:user, company: company, organization: company.organization, role: "accountant")
          CompanyAssignment.create!(user: user, company: workspace, workspace_access_level: level)
          post batch_path, params: handoff.merge(checks: reviewed(item_a)), headers: sign_in_as(user).merge("X-Company-Id" => workspace.id.to_s)
        end

        it "refuses a QA Viewer by its read-only access" do
          post_in_workspace("reviewer")

          expect(response).to have_http_status(:forbidden)
          expect(response.parsed_body["error"]).to eq("Your test workspace access does not allow this action")
          expect(CheckEvent.deliveries).to be_empty
        end

        it "refuses an operator too, because test workspaces never issue checks" do
          post_in_workspace("operator")

          expect(response).to have_http_status(:forbidden)
          expect(response.parsed_body["code"]).to eq(Company::CONTAINED_COMPANY_RESTRICTED_CODE)
          expect(CheckEvent.deliveries).to be_empty
        end
      end
    end
  end

  describe "issue date rules shared by one check and a batch" do
    let!(:december_period) do
      create(:pay_period, :committed, company: company,
        start_date: Date.new(2025, 12, 14), end_date: Date.new(2025, 12, 27), pay_date: Date.new(2025, 12, 31))
    end
    let!(:december_item) do
      create(:payroll_item, :with_check, pay_period: december_period, employee: employee_a,
        check_number: "2950", net_pay: 900.00, gross_pay: 1100.00, total_deductions: 200.00)
    end
    let(:january_handoff) { { delivered_on: "2026-01-05", delivery_method: "hand_delivery", attestation: true } }

    before { december_item.mark_printed!(user: admin_user) }

    {
      "one check" => ->(spec, item, params) { spec.post "/api/v1/admin/payroll_items/#{item.id}/check/mark_delivered", params: params.merge(expected_check_number: item.check_number, expected_net_pay: item.net_pay.to_s, expected_fingerprint: item.reload.issue_fingerprint) },
      "a batch" => ->(spec, item, params) {
        spec.post "/api/v1/admin/pay_periods/#{item.pay_period_id}/checks/mark_all_delivered",
          params: params.merge(checks: [ { payroll_item_id: item.id, check_number: item.check_number, net_pay: item.net_pay.to_s, fingerprint: item.reload.issue_fingerprint } ])
      }
    }.each do |path, record|
      it "asks #{path} to confirm a release in a later year, then records the confirmation" do
        record.call(self, december_item, january_handoff)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to include(
          "error" => "This check is dated 2025 but was released in 2026. Confirm the date is right.",
          "code" => "issue_year_confirmation_required"
        )
        expect(december_item.check_events.deliveries).to be_empty

        %w[no false 0].each do |answer|
          record.call(self, december_item, january_handoff.merge(year_change_confirmed: answer))
          expect(response.parsed_body["code"]).to eq("issue_year_confirmation_required")
        end
        expect(december_item.check_events.deliveries).to be_empty

        record.call(self, december_item, january_handoff.merge(year_change_confirmed: true))
        expect(response).to have_http_status(:ok)
        expect(december_item.check_events.deliveries.sole).to have_attributes(
          effective_on: Date.new(2026, 1, 5),
          details: include("attested" => true, "issue_year_confirmed" => true)
        )
      end

      it "refuses #{path} with an issue date before the pay period starts or in the future" do
        record.call(self, december_item, january_handoff.merge(delivered_on: "2025-12-01", year_change_confirmed: true))
        expect(response.parsed_body["error"]).to eq("Issue date cannot be before the pay period starts (Dec 14, 2025)")

        record.call(self, december_item, january_handoff.merge(delivered_on: (PayrollBusinessClock.today + 1).iso8601, year_change_confirmed: true))
        expect(response.parsed_body["error"]).to eq("Issue date cannot be in the future")
        expect(december_item.check_events.deliveries).to be_empty
      end
    end

    it "needs no confirmation for a release in the check's own year" do
      post "/api/v1/admin/payroll_items/#{december_item.id}/check/mark_delivered",
        params: january_handoff.merge(delivered_on: "2025-12-31", expected_check_number: "2950", expected_net_pay: "900", expected_fingerprint: december_item.issue_fingerprint)

      expect(response).to have_http_status(:ok)
      expect(december_item.check_events.deliveries.sole.details).to include("attested" => true)
      expect(december_item.check_events.deliveries.sole.details).not_to have_key("issue_year_confirmed")
    end
  end

  # -----------------------------------------------------------------------
  # POST /payroll_items/:id/void
  # -----------------------------------------------------------------------
  describe "POST /api/v1/admin/payroll_items/:payroll_item_id/void" do
    let(:valid_reason) { "Paper jam — physical check destroyed during print run" }

    it "voids the check and returns 200" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/void", params: { expected_check_number: item_a.check_number, reason: valid_reason }
      expect(response).to have_http_status(:ok)
      expect(item_a.reload.voided).to be true
    end

    it "includes the voided item in the response" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/void", params: { expected_check_number: item_a.check_number, reason: valid_reason }
      expect(response.parsed_body["payroll_item"]["voided"]).to be true
    end

    it "returns 422 without a reason" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/void", params: { expected_check_number: item_a.check_number, reason: "" }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "returns 422 with a too-short reason" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/void", params: { expected_check_number: item_a.check_number, reason: "short" }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "returns 422 when voiding an already-voided check" do
      item_a.update!(voided: true, voided_at: Time.current, void_reason: valid_reason)
      post "/api/v1/admin/payroll_items/#{item_a.id}/void", params: { expected_check_number: item_a.check_number, reason: valid_reason }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "creates a voided check_event" do
      expect {
        post "/api/v1/admin/payroll_items/#{item_a.id}/void", params: { expected_check_number: item_a.check_number, reason: valid_reason }
      }.to change { CheckEvent.where(event_type: "voided").count }.by(1)
    end

    it "returns 422 for uncommitted pay periods" do
      post "/api/v1/admin/payroll_items/#{draft_item.id}/void", params: { expected_check_number: draft_item.check_number, reason: valid_reason }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/committed pay periods/)
    end

    it "records IP address on voided audit event" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/void", params: { expected_check_number: item_a.check_number, reason: valid_reason }
      event = CheckEvent.where(event_type: "voided", payroll_item_id: item_a.id).order(:created_at).last
      expect(event.ip_address).to be_present
    end
  end

  # -----------------------------------------------------------------------
  # POST /payroll_items/:id/reprint
  # In-place reassignment: same item, new check number, audit trail.
  # -----------------------------------------------------------------------
  describe "POST /api/v1/admin/payroll_items/:payroll_item_id/reprint" do
    before { company.update!(next_check_number: 3002) }

    it "returns 201 with original_check_number and reprint data" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check — stop payment requested" }
      expect(response).to have_http_status(:created)
      json = response.parsed_body
      expect(json["original_check_number"]).to eq("3000")
      expect(json["reprint"]).to be_present
    end

    it "does NOT void the payroll item (payroll obligation stays active)" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check" }
      expect(item_a.reload.voided).to be false
    end

    it "assigns a new check number from the sequence" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check" }
      expect(item_a.reload.check_number).to eq("3002")
    end

    it "allows the operator to specify the replacement check number" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint",
        params: { expected_check_number: item_a.check_number, reason: "Lost check — stop payment requested", replacement_check_number: "3105" }

      expect(response).to have_http_status(:created)
      expect(response.parsed_body["replacement_check_number"]).to eq("3105")
      expect(item_a.reload.check_number).to eq("3105")
      expect(company.reload.next_check_number).to eq(3106)
    end

    it "rejects a replacement check number that is already used" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint",
        params: { expected_check_number: item_a.check_number, reason: "Lost check", replacement_check_number: item_b.check_number }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("already in use")
      expect(item_a.reload.check_number).to eq("3000")
    end

    it "stores reprint_of_check_number on the item" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check" }
      expect(item_a.reload.reprint_of_check_number).to eq("3000")
    end

    it "clears check_printed_at so item is ready for printing again" do
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Damaged check stock" }
      expect(item_a.reload.check_printed_at).to be_nil
    end

    it "advances the company next_check_number" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check" }
      expect(company.reload.next_check_number).to eq(3003)
    end

    it "creates a reprinted check_event" do
      expect {
        post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check" }
      }.to change { CheckEvent.where(event_type: "reprinted").count }.by(1)
    end

    it "creates a voided check_event for the old check number" do
      expect {
        post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check — stop payment requested" }
      }.to change { CheckEvent.where(event_type: "voided", check_number: "3000").count }.by(1)
      expect(CheckEvent.where(event_type: "voided", check_number: "3000").last.reason).to eq("Lost check — stop payment requested")
    end

    it "does not report the active replacement obligation as payment_voided" do
      item_a.mark_printed!(user: admin_user)
      allow(AirePayrollEntryAcknowledgement).to receive(:record_for_check_event!).and_call_original

      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check — stop payment requested" }

      expect(response).to have_http_status(:created)
      expect(item_a.reload).not_to be_voided
      expect(AirePayrollEntryAcknowledgement).not_to have_received(:record_for_check_event!).with(
        check_event: kind_of(CheckEvent),
        status: "payment_voided"
      )
    end

    it "returns 422 when the reissue reason is blank" do
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("A reason is required to reissue a check")
    end

    it "reissues a retired check without creating duplicate earned wages" do
      item_a.update!(voided: true, voided_at: Time.current, void_reason: "Was already voided before test")
      expect { post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check" } }.not_to change(PayrollItem, :count)
      expect(response).to have_http_status(:created)
      expect(item_a.reload).to have_attributes(voided: false, gross_pay: 1200, net_pay: 960)
    end
  end

  # -----------------------------------------------------------------------
  # PATCH /payroll_items/:id/check_number
  # Corrects an already-assigned check number and syncs report drafts.
  # -----------------------------------------------------------------------
  describe "PATCH /api/v1/admin/payroll_items/:payroll_item_id/check_number" do
    # Corrections below the next check number save without a counter confirmation.
    before { company.update_columns(next_check_number: 5000) }

    it "refuses when the check's number changed between opening it and taking its lock" do
      opened = PayrollItem.find(item_a.id)
      PayrollItem.where(id: item_a.id).update_all(check_number: "3500")

      expect {
        CheckNumberCorrectionService.new(payroll_item: opened, new_check_number: "3600", actor: admin_user, reason: "Matched the stock").call
      }.to raise_error(CheckNumberCorrectionService::Error, "This check's number changed to #3500 since it was opened. Refresh and try again.")
      expect(item_a.reload.check_number).to eq("3500")
      expect(item_a.check_events.where(event_type: "renumbered")).to be_empty
    end

    it "updates the payroll item check number" do
      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010", reason: "Actual physical check stock used" }

      expect(response).to have_http_status(:ok)
      expect(item_a.reload.check_number).to eq("3010")
    end

    it "allows a prepared check number to be corrected before issuance" do
      item_a.mark_printed!(user: admin_user)

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010", reason: "Wrong stock was loaded" }

      expect(response).to have_http_status(:ok)
      expect(item_a.reload.check_number).to eq("3010")
      expect(item_a.check_printed_at).to be_present
    end

    it "requires the reissue workflow after a check has been issued" do
      item_a.mark_printed!(user: admin_user)
      item_a.mark_delivered!(expected_fingerprint: item_a.issue_fingerprint, expected_check_number: item_a.check_number, expected_net_pay: item_a.net_pay,
        user: admin_user,
        delivered_on: item_a.pay_period.pay_date,
        delivery_method: "hand_delivery",
        attestation: true
      )

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010", reason: "Wrong stock was loaded" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("cannot be changed after")
      expect(item_a.reload.check_number).to eq("3000")
    end

    %w[cleared replacement_required].each do |status|
      it "rejects corrections for #{status.humanize.downcase} checks without writing audits" do
        reconcile_item!(item_a, status)
        renumbered_event_count = CheckEvent.where(event_type: "renumbered").count
        correction_audit_count = AuditLog.where(action: "checks#check_number_updated").count

        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
          params: { check_number: "3010", reason: "Wrong stock was loaded" }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to include("cannot be changed after")
        expect(item_a.reload.check_number).to eq("3000")
        expect(CheckEvent.where(event_type: "renumbered").count).to eq(renumbered_event_count)
        expect(AuditLog.where(action: "checks#check_number_updated").count).to eq(correction_audit_count)
      end
    end

    it "records a renumbered audit event" do
      expect {
        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
          params: { check_number: "3010", reason: "Actual physical check stock used" }
      }.to change { CheckEvent.where(event_type: "renumbered").count }.by(1)

      event = CheckEvent.where(event_type: "renumbered").last
      expect(event.check_number).to eq("3010")
      expect(event.reason).to include("3000")
    end

    it "records the exact before and after check numbers in the organization audit log" do
      expect {
        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
          params: { check_number: "3010", reason: "Actual physical check stock used" }
      }.to change { AuditLog.where(action: "checks#check_number_updated").count }.by(1)

      log = AuditLog.where(action: "checks#check_number_updated").last
      expect(log.subject_name).to eq("Alice Reyes")
      expect(log.metadata).to include(
        "changed_fields" => [ "check_number" ],
        "before_values" => { "check_number" => "3000" },
        "after_values" => { "check_number" => "3010" },
        "reason" => "Actual physical check stock used"
      )
    end

    it "asks to confirm before a corrected number ahead of the sequence moves the next check number" do
      expect {
        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
          params: { check_number: "05100", reason: "Loaded a higher-numbered check sheet" }
      }.not_to change { [ AuditLog.count, CheckEvent.count ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq(
        "code" => "next_check_number_advance_confirmation_required",
        "error" => "Next check number will change from 5000 to 5101. Confirm to save these check numbers.",
        "current_next_check_number" => 5000,
        "proposed_next_check_number" => 5101
      )
      expect(item_a.reload.check_number).to eq("3000")
      expect(company.reload.next_check_number).to eq(5000)
    end

    it "advances next_check_number once the move is confirmed from the current number" do
      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "5100", reason: "Loaded a higher-numbered check sheet",
                  confirm_next_check_number_advance: true, expected_next_check_number: 5000, confirmed_next_check_number: 5101 }

      expect(response).to have_http_status(:ok)
      expect(item_a.reload.check_number).to eq("5100")
      expect(company.reload.next_check_number).to eq(5101)
      log = AuditLog.find_by!(action: "checks#next_check_number_advanced")
      expect(log.metadata).to include("next_check_number_before" => 5000, "next_check_number_after" => 5101, "confirmed" => true,
        "pay_period_id" => pay_period.id)
    end

    {
      "a \"no\" answer" => { confirm_next_check_number_advance: "no", expected_next_check_number: 5000, confirmed_next_check_number: 5101 },
      "an empty object for the answer" => { confirm_next_check_number_advance: {}, expected_next_check_number: 5000, confirmed_next_check_number: 5101 },
      "a new number with letters in it" => { confirm_next_check_number_advance: true, expected_next_check_number: 5000, confirmed_next_check_number: "5101abc" },
      "no new number" => { confirm_next_check_number_advance: true, expected_next_check_number: 5000 }
    }.each do |label, confirmation|
      it "does not take #{label} as a confirmation" do
        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number", params: { check_number: "5100", **confirmation }, as: :json

        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "next_check_number_advance_confirmation_required",
          "current_next_check_number" => 5000, "proposed_next_check_number" => 5101)
        expect(item_a.reload.check_number).to eq("3000")
        expect(company.reload.next_check_number).to eq(5000)
      end
    end

    it "refuses a confirmation made before someone else moved the number past what this correction needs" do
      company.update_columns(next_check_number: 6000)

      expect {
        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
          params: { check_number: "5100", confirm_next_check_number_advance: true, expected_next_check_number: 5000, confirmed_next_check_number: 5101 }
      }.not_to change { [ AuditLog.count, CheckEvent.count ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "next_check_number_changed", "current_next_check_number" => 6000,
        "proposed_next_check_number" => nil)
      expect(response.parsed_body["error"]).to start_with("This client's next check number changed to 6000 before you confirmed.")
      expect(item_a.reload.check_number).to eq("3000")
      expect(company.reload.next_check_number).to eq(6000)
    end

    it "refuses a stale confirmation even when the check already has the number and nothing would be written" do
      item_a.update_columns(check_number: "5004")
      company.update_columns(next_check_number: 6000)

      expect {
        patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
          params: { check_number: "5004", confirm_next_check_number_advance: true, expected_next_check_number: 1041, confirmed_next_check_number: 5005 }
      }.not_to change { [ AuditLog.count, CheckEvent.count, item_a.reload.updated_at ] }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "next_check_number_changed", "current_next_check_number" => 6000,
        "proposed_next_check_number" => nil)
      expect(company.reload.next_check_number).to eq(6000)

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number", params: { check_number: "5004" }
      expect(response).to have_http_status(:ok)
    end

    it "stops the next check number at 9,999,999, the highest check number" do
      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number", params: { check_number: "9999999" }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("current_next_check_number" => 5000, "proposed_next_check_number" => 9_999_999)

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "9999999", confirm_next_check_number_advance: "true", expected_next_check_number: "5000", confirmed_next_check_number: "9999999" }
      expect(response).to have_http_status(:ok)
      expect(item_a.reload.check_number).to eq("9999999")
      expect(company.reload.next_check_number).to eq(9_999_999)
    end

    it "asks again when the next check number moved after the person confirmed" do
      company.update_columns(next_check_number: 5050)

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "5100", confirm_next_check_number_advance: true, expected_next_check_number: 5000, confirmed_next_check_number: 5101 }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("current_next_check_number" => 5050, "proposed_next_check_number" => 5101)
      expect(item_a.reload.check_number).to eq("3000")
      expect(company.reload.next_check_number).to eq(5050)
    end

    it "rejects duplicate payroll check numbers" do
      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: item_b.check_number }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("already used")
      expect(item_a.reload.check_number).to eq("3000")
    end

    it "rejects numbers already used by non-employee checks" do
      NonEmployeeCheck.create!(
        company: company,
        pay_period: pay_period,
        payable_to: "Treasurer of Guam",
        check_type: "tax_deposit",
        amount: 50.52,
        check_number: "3500"
      )

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3500" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("non-employee check")
    end

    it "syncs saved transmittal and check sign-off sheet entries" do
      Transmittal.create!(
        pay_period: pay_period,
        company: company,
        check_number_first: "2019",
        check_number_last: "2026",
        non_employee_check_numbers: {}
      )
      non_employee_check = NonEmployeeCheck.create!(
        pay_period: pay_period,
        company: company,
        payable_to: "Treasurer of Guam",
        amount: 50.52,
        check_type: "tax_deposit",
        check_number: "3011"
      )
      CheckSignoffSheet.create!(
        pay_period: pay_period,
        company: company,
        entries: [
          { name: "Reyes, Alice", check_number: "3000" },
          { name: "Santos, Bob", check_number: "3001" }
        ]
      )

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010", reason: "Corrected after print test" }

      expect(response).to have_http_status(:ok)
      expect(pay_period.transmittal.reload.check_number_first).to eq("3001")
      expect(pay_period.transmittal.check_number_last).to eq("3011")
      expect(pay_period.transmittal.payroll_check_numbers).to eq(%w[3001 3010])
      expect(pay_period.transmittal.non_employee_check_numbers[non_employee_check.id.to_s]).to eq("3011")
      synced_entry = pay_period.check_signoff_sheet.reload.entries.find { |entry| entry["name"] == "Reyes, Alice" }
      expect(synced_entry["check_number"]).to eq("3010")
    end

    it "surgically updates customized transmittal payroll check lists" do
      Transmittal.create!(
        pay_period: pay_period,
        company: company,
        payroll_check_numbers: %w[custom-a 3000 3999],
        non_employee_check_numbers: {}
      )

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010", reason: "Corrected after print test" }

      expect(response).to have_http_status(:ok)
      expect(pay_period.transmittal.reload.payroll_check_numbers).to eq(%w[custom-a 3010 3999])
    end

    it "preserves explicitly empty transmittal payroll check lists during correction" do
      Transmittal.create!(
        pay_period: pay_period,
        company: company,
        payroll_check_numbers: [],
        non_employee_check_numbers: {}
      )

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010", reason: "Corrected after print test" }

      expect(response).to have_http_status(:ok)
      expect(pay_period.transmittal.reload.payroll_check_numbers).to eq([])
    end

    it "only syncs the matching sign-off row when names repeat" do
      CheckSignoffSheet.create!(
        pay_period: pay_period,
        company: company,
        entries: [
          { name: "Reyes, Alice", check_number: "3000" },
          { name: "Reyes, Alice", check_number: "3999" },
          { name: "Someone Else", check_number: "3000" }
        ]
      )

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010", reason: "Corrected after print test" }

      expect(response).to have_http_status(:ok)
      entries = pay_period.check_signoff_sheet.reload.entries
      expect(entries).to include({ "name" => "Reyes, Alice", "check_number" => "3010" })
      expect(entries).to include({ "name" => "Reyes, Alice", "check_number" => "3999" })
      expect(entries).to include({ "name" => "Someone Else", "check_number" => "3000" })
    end

    it "returns 422 for non-numeric check numbers" do
      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "ABC123" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("numeric")
    end

    it "returns 422 for voided checks" do
      item_a.update!(voided: true, voided_at: Time.current, void_reason: "Already voided before correction")

      patch "/api/v1/admin/payroll_items/#{item_a.id}/check_number",
        params: { check_number: "3010" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("voided")
    end
  end

  # -----------------------------------------------------------------------
  # Company check settings
  # -----------------------------------------------------------------------
  describe "GET /api/v1/admin/companies/check_settings" do
    it "returns check settings" do
      get "/api/v1/admin/companies/check_settings"
      expect(response).to have_http_status(:ok)
      json = response.parsed_body["check_settings"]
      expect(json).to include(
        "next_check_number",
        "check_stock_type",
        "check_offset_x",
        "check_offset_y",
        "check_layout_config",
        "active_printer_profile_id",
        "active_printer_profile_name"
      )
    end

    it "says where the next check number came from" do
      NonEmployeeCheck.create!(company:, payable_to: "Treasurer of Guam", amount: 25, check_type: "grt",
        payment_method: "check", payment_period_type: "month", tax_year: 2026, tax_month: 11, check_number: "9200")
      AuditLog.record!(user: admin_user, organization_id: company.organization_id, company_id: company.id,
        action: "checks#update_next_check_number", record_type: "Company", record_id: company.id, subject_name: company.name,
        metadata: { before_values: { "next_check_number" => 9300 }, after_values: { "next_check_number" => 9201 } },
        event_category: "activity")

      get "/api/v1/admin/companies/check_settings"

      source = response.parsed_body.dig("check_settings", "next_check_number_source")
      expect(source).to include("highest_used_check_number" => "9200",
        "highest_used_description" => "the GRT check for November 2026 (#9200)")
      expect(source.fetch("last_change")).to include("before" => 9300, "after" => 9201, "how" => "set_in_check_printing_setup",
        "by" => admin_user.name)
    end

    it "leaves out who changed the counter and why for staff without audit history access" do
      AuditLog.record!(user: admin_user, organization_id: company.organization_id, company_id: company.id,
        action: "checks#next_check_number_advanced", record_type: "Company", record_id: company.id, subject_name: company.name,
        metadata: { before_values: { "next_check_number" => 3000 }, after_values: { "next_check_number" => 3001 },
                    reason: "Used the suggested check number 3000 on a payment" },
        event_category: "activity")
      manager_user = User.create!(company:, email: "checks-manager@example.com", name: "Checks Manager",
        role: "manager", active: true)
      expect(StaffRolePolicy.allowed?(manager_user, :manage_client_check_settings)).to be(true)
      expect(StaffRolePolicy.allowed?(manager_user, :view_audit_history)).to be(false)
      allow_any_instance_of(Api::V1::Admin::ChecksController).to receive(:current_user).and_return(manager_user)

      get "/api/v1/admin/companies/check_settings"
      expect(response).to have_http_status(:ok)
      change = response.parsed_body.dig("check_settings", "next_check_number_source", "last_change")
      expect(change).to include("before" => 3000, "after" => 3001, "how" => "confirmed_while_saving_a_check")
      expect(change.keys).not_to include("by", "reason")

      patch "/api/v1/admin/companies/check_settings", params: { check_offset_x: 0 }
      expect(response).to have_http_status(:ok)
      change = response.parsed_body.dig("check_settings", "next_check_number_source", "last_change")
      expect(change.keys).not_to include("by", "reason")
      expect(response.parsed_body.dig("check_settings", "next_check_number")).to eq(3000)
    end

    it "includes the active printer profile when one is selected" do
      profile = PrinterProfile.create!(
        organization: company.organization,
        name: "Front Desk Printer",
        check_stock_type: "bottom_check",
        check_offset_x: 0,
        check_offset_y: 0
      )
      UserPrinterProfileSelection.create!(
        user: admin_user,
        organization: company.organization,
        check_stock_type: company.check_stock_type,
        printer_profile: profile
      )

      get "/api/v1/admin/companies/check_settings"

      expect(response).to have_http_status(:ok)
      json = response.parsed_body.fetch("check_settings")
      expect(json.fetch("active_printer_profile_id")).to eq(profile.id)
      expect(json.fetch("active_printer_profile_name")).to eq("Front Desk Printer")
    end
  end

  describe "GET /api/v1/admin/companies/check_layout" do
    it "returns the resolved layout used by the check PDF generator" do
      company.update!(
        check_offset_x: 0.125,
        check_offset_y: -0.025,
        check_layout_config: {
          check_face: {
            date: { x: 481.5 }
          }
        }
      )

      get "/api/v1/admin/companies/check_layout"

      expect(response).to have_http_status(:ok)
      layout = response.parsed_body.fetch("check_layout")

      expect(layout).to include("check_stock_type" => "bottom_check")
      expect(layout).to include("default_layout_config", "resolved_layout_config", "page")
      expect(layout.dig("resolved_layout_config", "check_face", "date", "x")).to eq(481.5)
      expect(layout.dig("resolved_layout_config", "check_face", "amount", "x")).to eq(CheckGenerator.default_layout_config.dig("check_face", "amount", "x"))
      expect(layout.dig("page", "check_section_bottom")).to eq(0)
      expect(layout.dig("page", "offset_x_points")).to be_within(0.001).of(9.0)
    end

    it "returns First Hawaiian 4-up layout metadata for 4-up stock" do
      company.update!(check_stock_type: "first_hawaiian_4up")

      get "/api/v1/admin/companies/check_layout"

      expect(response).to have_http_status(:ok)
      layout = response.parsed_body.fetch("check_layout")

      expect(layout.fetch("check_stock_type")).to eq("first_hawaiian_4up")
      expect(layout.dig("resolved_layout_config", "register", "payee", "x")).to be_present
      expect(layout.dig("page", "slot_count")).to eq(4)
    end

    it "can preview a selected stock type without saving the company" do
      company.update!(check_stock_type: "bottom_check")

      get "/api/v1/admin/companies/check_layout", params: { check_stock_type: "first_hawaiian_4up" }

      expect(response).to have_http_status(:ok)
      layout = response.parsed_body.fetch("check_layout")
      expect(layout.fetch("check_stock_type")).to eq("first_hawaiian_4up")
      expect(layout.dig("page", "slot_count")).to eq(4)
      expect(company.reload.check_stock_type).to eq("bottom_check")
    end
  end

  describe "POST /api/v1/admin/companies/test_check_pdf" do
    it "renders a payroll test PDF from draft settings without saving them" do
      company.update!(
        check_stock_type: "bottom_check",
        check_offset_x: 0,
        check_offset_y: 0,
        check_layout_config: {}
      )

      post "/api/v1/admin/companies/test_check_pdf",
        params: {
          sample_type: "payroll",
          check_settings: {
            check_stock_type: "top_check",
            check_offset_x: 0.25,
            check_offset_y: -0.125,
            bank_name: "Draft Bank",
            bank_address: "Draft Bank Address",
            check_memo_template: "Draft memo",
            check_layout_config: {
              check_face: {
                payee: { x: 72.5 }
              }
            }
          }
        }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.body).to start_with("%PDF")

      company.reload
      expect(company.check_stock_type).to eq("bottom_check")
      expect(company.check_offset_x.to_f).to eq(0.0)
      expect(company.check_offset_y.to_f).to eq(0.0)
      expect(company.bank_name).not_to eq("Draft Bank")
      expect(company.check_layout_config).to eq({})
    end

    it "renders non-employee test PDFs from draft settings without saving them" do
      post "/api/v1/admin/companies/test_check_pdf",
        params: {
          sample_type: "grt",
          check_settings: {
            check_stock_type: "bottom_check",
            check_offset_x: 0.1,
            check_offset_y: 0.2,
            check_layout_config: {
              check_face: {
                memo: { x: 48.0, width: 300.0 }
              }
            }
          }
        }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.body).to start_with("%PDF")
      expect(company.reload.check_layout_config).to eq({})
    end

    it "rejects unknown test check types" do
      post "/api/v1/admin/companies/test_check_pdf",
        params: { sample_type: "unknown", check_settings: {} }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Unknown test check type")
    end
  end

  describe "PATCH /api/v1/admin/companies/check_settings" do
    it "updates offset, stock type, and layout overrides" do
      profile = PrinterProfile.create!(
        organization: company.organization,
        name: "Saved Printer",
        check_stock_type: "bottom_check",
        check_offset_x: 0,
        check_offset_y: 0
      )
      company.update!(active_printer_profile: profile)

      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_offset_x: 0.1,
          check_offset_y: -0.05,
          check_stock_type: "top_check",
          check_layout_config: {
            check_face: {
              date: { x: 480.0 }
            }
          }
        }
      expect(response).to have_http_status(:ok)
      expect(company.reload.check_offset_x).to be_within(0.001).of(0.1)
      expect(company.reload.check_stock_type).to eq("top_check")
      expect(company.reload.check_layout_config.dig("check_face", "date", "x")).to eq(480.0)
      expect(company.active_printer_profile_id).to be_nil
      expect(response.parsed_body.dig("check_settings", "active_printer_profile_id")).to be_nil
    end

    it "keeps the active printer profile when saving unrelated settings" do
      profile = PrinterProfile.create!(
        organization: company.organization,
        name: "Saved Printer",
        check_stock_type: "bottom_check",
        check_offset_x: 0,
        check_offset_y: 0,
        check_layout_config: {}
      )
      UserPrinterProfileSelection.create!(
        user: admin_user,
        organization: company.organization,
        check_stock_type: profile.check_stock_type,
        printer_profile: profile
      )

      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_offset_x: "0.000",
          check_offset_y: "0.000",
          check_stock_type: "bottom_check",
          check_layout_config: {},
          printer_profile_lock_version: profile.lock_version,
          bank_name: "Bank of Guam",
          auto_create_fit_check: true
        }

      expect(response).to have_http_status(:ok)
      expect(company.reload.active_printer_profile_id).to be_nil
      expect(profile.reload.check_offset_x.to_d).to eq(0.to_d)
      expect(response.parsed_body.dig("check_settings", "active_printer_profile_id")).to eq(profile.id)
    end

    it "saves calibration to the current operator profile instead of the client" do
      profile = PrinterProfile.create!(
        organization: company.organization,
        name: "Payroll Room Printer",
        check_stock_type: company.check_stock_type,
        check_offset_x: 0,
        check_offset_y: 0,
        check_layout_config: {}
      )
      UserPrinterProfileSelection.create!(
        user: admin_user,
        organization: company.organization,
        check_stock_type: company.check_stock_type,
        printer_profile: profile
      )

      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_offset_x: "0.125",
          check_offset_y: "-0.050",
          check_layout_config: { check_face: { date: { x: 481.0 } } },
          printer_profile_lock_version: profile.lock_version
        }

      expect(response).to have_http_status(:ok)
      expect(profile.reload.check_offset_x.to_d).to eq(0.125.to_d)
      expect(profile.check_offset_y.to_d).to eq(-0.05.to_d)
      expect(profile.check_layout_config.dig("check_face", "date", "x")).to eq(481.0)
      expect(company.reload.check_offset_x.to_d).to eq(0.to_d)
      expect(response.parsed_body.dig("check_settings", "check_offset_x").to_d).to eq(0.125.to_d)
    end

    it "requires the reviewed profile version before saving shared calibration" do
      profile = PrinterProfile.create!(
        organization: company.organization,
        name: "Versioned Printer",
        check_stock_type: company.check_stock_type,
        check_offset_x: 0,
        check_offset_y: 0
      )
      UserPrinterProfileSelection.create!(user: admin_user, organization: company.organization,
        check_stock_type: company.check_stock_type, printer_profile: profile)

      patch "/api/v1/admin/companies/check_settings",
        params: { check_offset_x: "0.125", check_offset_y: "0.000", check_layout_config: {} }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").join).to include("Reload the selected printer profile")
      expect(profile.reload.check_offset_x.to_d).to eq(0.to_d)
    end

    it "rejects calibration saved against an outdated shared profile" do
      profile = PrinterProfile.create!(
        organization: company.organization,
        name: "Shared Printer",
        check_stock_type: company.check_stock_type,
        check_offset_x: 0,
        check_offset_y: 0
      )
      UserPrinterProfileSelection.create!(user: admin_user, organization: company.organization,
        check_stock_type: company.check_stock_type, printer_profile: profile)
      reviewed_version = profile.lock_version
      profile.update!(check_offset_x: 0.25)

      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_offset_x: "0.125",
          check_offset_y: "0.000",
          check_layout_config: {},
          printer_profile_lock_version: reviewed_version
        }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to include("changed while you were editing")
      expect(profile.reload.check_offset_x.to_d).to eq(0.25.to_d)
    end

    it "returns validation errors instead of 500s for malformed offset values" do
      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_offset_x: "not-a-number"
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"].join).to include("check_offset_x must be a number")
    end

    it "keeps accountants from changing check configuration for assigned companies" do
      accountant_user = User.create!(
        company: company,
        email: "checks-accountant@example.com",
        name: "Checks Accountant",
        role: "accountant",
        active: true
      )
      CompanyAssignment.create!(user: accountant_user, company: company)
      allow_any_instance_of(Api::V1::Admin::ChecksController).to receive(:current_user).and_return(accountant_user)

      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_offset_x: 0.1
        }

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to eq("Manager, admin, or Client management access required")
      expect(company.reload.check_offset_x).not_to eq(0.1)
    end

    it "accepts JSON layout payloads from the visual check editor" do
      visual_editor_payload = {
        check_stock_type: "first_hawaiian_4up",
        check_offset_x: 0,
        check_offset_y: 0,
        bank_name: nil,
        bank_address: nil,
        check_memo_template: nil,
        auto_create_fit_check: true,
        check_layout_config: {
          check_face: {
            memo: { x: 285.6, y: 58 }
          }
        }
      }

      patch "/api/v1/admin/companies/check_settings",
        params: visual_editor_payload.merge(check: visual_editor_payload),
        as: :json

      expect(response).to have_http_status(:ok)
      expect(company.reload.check_layout_config.dig("check_face", "memo", "x")).to eq(285.6)
    end

    it "accepts wrapped visual-editor params without converting the wrapper to a hash" do
      visual_editor_payload = {
        check_stock_type: "first_hawaiian_4up",
        check_offset_x: 0,
        check_offset_y: 0,
        bank_name: nil,
        bank_address: nil,
        check_memo_template: nil,
        auto_create_fit_check: true,
        check_layout_config: {
          check_face: {
            memo: { x: 281.6, y: 58 }
          }
        }
      }

      patch "/api/v1/admin/companies/check_settings",
        params: visual_editor_payload.merge(check: visual_editor_payload)

      expect(response).to have_http_status(:ok)
      expect(company.reload.check_layout_config.dig("check_face", "memo", "x")).to eq(281.6)
    end

    it "saves First Hawaiian lower-slot drift correction" do
      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_stock_type: "first_hawaiian_4up",
          check_layout_config: {
            calibration: { slot_pitch_adjustment: 7.2 }
          }
        },
        as: :json

      expect(response).to have_http_status(:ok)
      expect(company.reload.check_layout_config.dig("calibration", "slot_pitch_adjustment")).to eq(7.2)
      expect(response.parsed_body.dig("check_settings", "check_layout_config", "calibration", "slot_pitch_adjustment")).to eq(7.2)
    end

    it "sanitizes stale top-check overrides when saving First Hawaiian 4-up settings" do
      patch "/api/v1/admin/companies/check_settings",
        params: {
          check_stock_type: "first_hawaiian_4up",
          check_offset_x: 0,
          check_offset_y: 0,
          bank_name: nil,
          bank_address: nil,
          check_memo_template: nil,
          auto_create_fit_check: true,
          check_layout_config: {
            check_face: {
              date: { x: 474, y: 245 },
              memo: { x: 205.4, y: 56.1 },
              payee: { x: 202.6, y: 135.2 },
              amount: { x: 494, y: 134.4 },
              amount_words: { x: 204.4, y: 96.7 },
              payee_address: { x: 64, y: 130 }
            },
            register: {
              date: { x: 64, y: 170 }
            }
          }
        }

      expect(response).to have_http_status(:ok)
      company.reload
      expect(company.check_stock_type).to eq("first_hawaiian_4up")
      expect(company.check_layout_config.dig("check_face", "payee", "x")).to eq(202.6)
      expect(company.check_layout_config.dig("check_face", "date")).to be_nil
      expect(company.check_layout_config.dig("check_face", "payee_address")).to be_nil
      expect(response.parsed_body.dig("check_settings", "check_layout_config", "check_face", "date")).to be_nil
    end

    it "returns a visible First Hawaiian date anchor when stale top-check date overrides exist" do
      company.update!(
        check_stock_type: "first_hawaiian_4up",
        check_layout_config: {
          "check_face" => {
            "date" => { "x" => 474, "y" => 245 },
            "payee" => { "x" => 202.6, "y" => 135.2 }
          }
        }
      )

      get "/api/v1/admin/companies/check_layout"

      expect(response).to have_http_status(:ok)
      layout = response.parsed_body.fetch("check_layout")
      expect(layout.dig("resolved_layout_config", "check_face", "date", "y")).to eq(FirstHawaiianFourUpCheckGenerator.default_layout_config.dig("check_face", "date", "y"))
      expect(layout.dig("resolved_layout_config", "check_face", "payee", "x")).to eq(202.6)
    end
  end

  describe "PATCH /api/v1/admin/companies/next_check_number" do
    # A client whose next number was moved to 5005 by a mistaken renumber of
    # 1037..1040 to 5001..5004 that was then put back.
    def mistaken_renumber_put_back!
      draft_item.update_columns(check_number: "1038")
      item_a.update_columns(check_number: "1039")
      item_b.update_columns(check_number: "1040")
      create(:check_event, payroll_item: item_a, user: admin_user, event_type: "renumbered", check_number: "5001")
      create(:check_event, payroll_item: item_b, user: admin_user, event_type: "renumbered", check_number: "05004")
      company.update_columns(next_check_number: 5005)
    end

    it "rejects a number at or below the highest issued check number" do
      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 3001 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        "Next check number must be higher than the highest issued, used, or retired check number (3999). Enter 4000 or higher."
      )
    end

    it "sets the next check number back down above every used number, though renumber history went higher" do
      mistaken_renumber_put_back!

      expect {
        patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 1041 }
      }.to change { AuditLog.where(action: "checks#update_next_check_number").count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("next_check_number_before" => 5005, "next_check_number_after" => 1041)
      expect(response.parsed_body.dig("check_settings", "next_check_number")).to eq(1041)
      expect(company.reload.next_check_number).to eq(1041)
      log = AuditLog.where(action: "checks#update_next_check_number").sole
      expect(log).to have_attributes(record_type: "Company", record_id: company.id, user_id: admin_user.id)
      expect(log.metadata).to include(
        "before_values" => { "next_check_number" => 5005 },
        "after_values" => { "next_check_number" => 1041 },
        "direction" => "lowered"
      )
      # The next check the client prints takes 1041; the renumber history
      # numbers (5001, and 5004 recorded as "05004") are skipped when the
      # counter reaches them.
      expect(company.next_check_number!).to eq("1041")
      company.update_columns(next_check_number: 5001)
      expect(company.next_check_number!).to eq("5002")
      company.update_columns(next_check_number: 5004)
      expect(company.next_check_number!).to eq("5005")
    end

    it "refuses the change when someone else changed the number after this person loaded it" do
      company.update_columns(next_check_number: 4200)

      expect {
        patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4100, expected_next_check_number: 4000 }
      }.not_to change { AuditLog.count }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq(
        "code" => "next_check_number_changed",
        "error" => "Someone changed this client's next check number to 4200 while you were working. Nothing was saved. Review the number, then update it again.",
        "current_next_check_number" => 4200
      )
      expect(company.reload.next_check_number).to eq(4200)

      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4100, expected_next_check_number: 4200 }
      expect(response).to have_http_status(:ok)
      expect(company.reload.next_check_number).to eq(4100)
    end

    [ "3000abc", "abc", "", "   " ].each do |expected|
      it "rejects #{expected.inspect} sent as the starting number" do
        patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4100, expected_next_check_number: expected }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq("The next check number this change started from isn't a whole number. Reload the page and try again.")
        expect(company.reload.next_check_number).to eq(3000)
      end
    end

    it "rejects a null starting number, and treats one never sent as an older caller" do
      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4100, expected_next_check_number: nil }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(company.reload.next_check_number).to eq(3000)

      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4100 }, as: :json
      expect(response).to have_http_status(:ok)
      expect(company.reload.next_check_number).to eq(4100)
    end

    it "judges access on the client as it is once locked: a practice workspace sealed meanwhile is refused" do
      source_company = create(:company, organization: company.organization)
      company.update_columns(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
        migration_source_company_id: source_company.id, migration_rehearsal_status: "ready")
      allow(CheckWriteLock).to receive(:lock!).and_wrap_original do |original, **options|
        Company.where(id: company.id).update_all(test_workspace_sealed_at: Time.current)
        original.call(**options)
      end

      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4000 }

      expect(response).to have_http_status(:forbidden)
      expect(company.reload.next_check_number).to eq(3000)
      expect(AuditLog.where(action: "checks#update_next_check_number")).to be_empty
    end

    {
      "an issued payroll check, padded" => -> { item_b.update_columns(check_number: "03005") },
      "a non-employee check" => -> { create(:non_employee_check, company: company, pay_period: pay_period, payment_period_type: "pay_period", check_number: "3005") },
      "a voided check" => -> { create(:check_event, payroll_item: item_a, user: admin_user, event_type: "voided", check_number: "3005") },
      "a reissued check's old number" => -> { item_a.update_columns(reprint_of_check_number: "3005") },
      "a replaced check's old number" => -> { item_a.update_columns(replaced_check_number: "3005") }
    }.each do |source, setup|
      it "refuses to set the number back down to or below #{source}" do
        mistaken_renumber_put_back!
        instance_exec(&setup)

        [ 3005, 1041 ].each do |number|
          expect {
            patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: number }
          }.not_to change { AuditLog.count }

          expect(response).to have_http_status(:unprocessable_entity)
          expect(response.parsed_body["error"]).to eq(
            "Next check number must be higher than the highest issued, used, or retired check number (3005). Enter 3006 or higher."
          )
        end
        expect(company.reload.next_check_number).to eq(5005)

        patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 3006 }
        expect(response).to have_http_status(:ok)
        expect(company.reload.next_check_number).to eq(3006)
      end

      it "reports #{source} as the number to stay above, so the page can say so before asking to confirm" do
        mistaken_renumber_put_back!
        instance_exec(&setup)

        get "/api/v1/admin/companies/check_settings"

        expect(response).to have_http_status(:ok)
        source = response.parsed_body.dig("check_settings", "next_check_number_source")
        expect(source["highest_blocked_check_number"]).to eq("3005")
      end
    end

    it "allows moving the next check number forward after checks exist, and audits it" do
      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4000 }
      expect(response).to have_http_status(:ok)
      expect(company.reload.next_check_number).to eq(4000)
      log = AuditLog.where(action: "checks#update_next_check_number").sole
      expect(log.metadata).to include("before_values" => { "next_check_number" => 3000 }, "after_values" => { "next_check_number" => 4000 },
        "direction" => "raised")
    end

    it "takes the check write lock before changing the number" do
      expect(CheckWriteLock).to receive(:lock!).with(company_id: company.id).at_least(:once).and_call_original

      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4000 }

      expect(response).to have_http_status(:ok)
    end

    it "requires check-settings access" do
      accountant_user = User.create!(company: company, email: "next-number-accountant@example.com", name: "Next Number Accountant",
        role: "accountant", active: true)
      CompanyAssignment.create!(user: accountant_user, company: company)
      allow_any_instance_of(Api::V1::Admin::ChecksController).to receive(:current_user).and_return(accountant_user)

      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 4000 }

      expect(response).to have_http_status(:forbidden)
      expect(company.reload.next_check_number).to eq(3000)
    end

    it "ignores non-numeric historical check numbers when finding the highest issued number" do
      draft_item.update_columns(check_number: "VOID-3999")

      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 3002 }

      expect(response).to have_http_status(:ok)
      expect(company.reload.next_check_number).to eq(3002)
    end

    [ "", "abc", "12.5", "1041abc", "-3", 0 ].each do |value|
      it "rejects #{value.inspect} as the next check number" do
        patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: value }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(company.reload.next_check_number).to eq(3000)
      end
    end

    it "rejects values above the integer safety bound" do
      patch "/api/v1/admin/companies/next_check_number", params: { next_check_number: 10_000_000 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("cannot exceed")
    end
  end

  describe "GET /api/v1/admin/companies/alignment_test_pdf" do
    it "returns a PDF" do
      get "/api/v1/admin/companies/alignment_test_pdf"
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
    end
  end

  # -----------------------------------------------------------------------
  # Check number auto-assignment at commit
  # Uses the same company as admin_user so current_company_id resolves correctly.
  # -----------------------------------------------------------------------
  describe "check number assignment at commit" do
    let!(:emp_x)    { create(:employee, company: company, first_name: "Carlos", last_name: "Cruz") }
    let!(:emp_y)    { create(:employee, company: company, first_name: "Diana",  last_name: "Dela Cruz") }
    let!(:approved_period) do
      create(:pay_period, :approved, company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 19))
    end
    let!(:item_x) do
      create(:payroll_item, pay_period: approved_period, employee: emp_x,
        gross_pay: 800, net_pay: 660, withholding_tax: 80, social_security_tax: 49.60,
        medicare_tax: 11.60, total_deductions: 141.20, check_number: nil)
    end
    let!(:item_y) do
      create(:payroll_item, pay_period: approved_period, employee: emp_y,
        gross_pay: 1000, net_pay: 820, withholding_tax: 100, social_security_tax: 62.00,
        medicare_tax: 14.50, total_deductions: 176.50, check_number: nil)
    end

    before { company.update!(next_check_number: 7000) }

    it "assigns check numbers when period is committed" do
      post "/api/v1/admin/pay_periods/#{approved_period.id}/commit"
      expect(response).to have_http_status(:ok)
      expect(item_x.reload.check_number).to be_present
      expect(item_y.reload.check_number).to be_present
    end

    it "assigns unique sequential numbers starting from next_check_number" do
      post "/api/v1/admin/pay_periods/#{approved_period.id}/commit"
      numbers = [ item_x.reload.check_number.to_i, item_y.reload.check_number.to_i ]
      expect(numbers.uniq.size).to eq(2)
      expect(numbers.sort).to eq([ 7000, 7001 ])
    end

    it "advances company next_check_number" do
      post "/api/v1/admin/pay_periods/#{approved_period.id}/commit"
      expect(company.reload.next_check_number).to eq(7002)
    end

    it "refuses a typed number that is voided, repeated or already used, padded or not" do
      item_a.mark_printed!(user: admin_user)
      post "/api/v1/admin/payroll_items/#{item_a.id}/reprint", params: { expected_check_number: item_a.check_number, reason: "Lost check, stop payment requested", replacement_check_number: "3789" }
      expect(response).to have_http_status(:created)

      [ [ "3000", nil, "Check number 3000 belongs to a check that was voided or replaced. Use a new number." ],
        [ "03001", nil, "Check number 03001 is already used by another check. Change it before committing." ],
        [ "7100", "07100", "Check number 7100 is on more than one paycheck in this payroll" ] ].each do |x_number, y_number, message|
        item_x.update_columns(check_number: x_number)
        item_y.update_columns(check_number: y_number)
        post "/api/v1/admin/pay_periods/#{approved_period.id}/commit"
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq(message)
        expect(approved_period.reload.status).to eq("approved")
      end

      item_y.update_columns(check_number: nil)
      item_x.update_columns(check_number: "07100")
      post "/api/v1/admin/pay_periods/#{approved_period.id}/commit"
      expect(response).to have_http_status(:ok)
      expect(item_x.reload.check_number).to eq("07100")
    end
  end

  def capture_void_draws
    void_draws = []
    allow_any_instance_of(Prawn::Document).to receive(:draw_text).and_wrap_original do |method, text, options|
      void_draws << options if text == "VOID"
      method.call(text, options)
    end
    void_draws
  end
end
