# frozen_string_literal: true

require "rails_helper"
require "combine_pdf"
require "pdf/reader"

RSpec.describe "Api::V1::Admin::PayStubs", type: :request do
  let!(:company) { create(:company, name: "Staff HQ") }
  let!(:department) { create(:department, company: company) }
  let!(:employee) do
    create(
      :employee,
      company: company,
      department: department,
      first_name: "Pat",
      last_name: "Stub"
    )
  end
  let!(:pay_period) { create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 4, 15)) }
  let!(:payroll_item) do
    create(
      :payroll_item,
      pay_period: pay_period,
      employee: employee,
      gross_pay: 1200.0,
      net_pay: 960.0
    )
  end
  let!(:second_employee) do
    create(
      :employee,
      company: company,
      department: department,
      first_name: "Alex",
      last_name: "Ledger"
    )
  end
  let!(:second_payroll_item) do
    create(
      :payroll_item,
      pay_period: pay_period,
      employee: second_employee,
      gross_pay: 900.0,
      net_pay: 720.0
    )
  end
  let!(:admin_user) do
    User.create!(
      company: company,
      email: "paystubs-admin@example.com",
      name: "Pay Stubs Admin",
      role: "admin",
      active: true
    )
  end

  let(:storage) { instance_double(R2StorageService) }
  let(:new_key) do
    "paystubs/2026/company_#{company.id}/employee_#{employee.id}/payroll_item_#{payroll_item.id}_20260415.pdf"
  end
  let(:legacy_key) do
    "paystubs/2026/#{employee.id}/paystub_20260415.pdf"
  end

  let(:legacy_pdf) do
    period_text = "#{pay_period.start_date.strftime('%m/%d/%Y')} - #{pay_period.end_date.strftime('%m/%d/%Y')}"
    date_text = pay_period.pay_date.strftime("%m/%d/%Y")
    Prawn::Document.new do |pdf|
      pdf.text "Pay Period: #{period_text}"
      pdf.text "Pay Date: #{date_text}"
      pdf.text "Legacy archived statement"
    end.render
  end

  before do
    allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:current_user_id).and_return(admin_user.id)
    allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:r2_configured?).and_return(true)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:exists?) do |key|
      key == legacy_key
    end
    allow(storage).to receive(:download).with(legacy_key).and_return(legacy_pdf)
  end

  it "reconciles the plain-paper single and batch stub summaries with non-taxable pay" do
    allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:r2_configured?).and_return(false)
    payroll_item.update!(gross_pay: 100, non_taxable_pay: 20, withholding_tax: 5, social_security_tax: 6.20, medicare_tax: 1.45,
      total_deductions: 12.65, net_pay: 107.35)
    # An archived statement predating this repair must not keep the old summary.
    allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:r2_configured?).and_return(true)
    expect(storage).not_to receive(:download)
    get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
    expect(response).to have_http_status(:ok)
    single = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id, payroll_item_ids: [ payroll_item.id ] }
    expect(response).to have_http_status(:ok)
    batch = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    [ single, batch ].each do |text|
      summary = text.split("SUMMARY").first(2).last
      expect(summary).to include("Gross Pay", "Non-Taxable Pay", "Taxes", "Deductions", "NET PAY", "$100.00", "$20.00", "$12.65", "$107.35")
    end
  end

  describe "GET /api/v1/admin/pay_stubs/:id" do
    it "reports legacy-stored pay stubs as generated" do
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("pay_stub")).to include(
        "generated" => true,
        "storage_key" => legacy_key
      )
    end
  end

  describe "GET /api/v1/admin/pay_stubs/employee/:employee_id" do
    it "orders by the date each stub prints before applying the limit" do
      worker = create(:employee, company: company, department: department)
      january = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 1, 12), end_date: Date.new(2026, 1, 25), pay_date: Date.new(2026, 1, 31))
      february = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 1, 26), end_date: Date.new(2026, 2, 8), pay_date: Date.new(2026, 2, 15))
      late_check = create(:payroll_item, pay_period: january, employee: worker, gross_pay: 500, net_pay: 400, check_date: Date.new(2026, 2, 20))
      on_time = create(:payroll_item, pay_period: february, employee: worker, gross_pay: 500, net_pay: 400)

      get "/api/v1/admin/pay_stubs/employee/#{worker.id}"
      expect(response.parsed_body.fetch("pay_stubs").map { |stub| stub.values_at("payroll_item_id", "pay_date") })
        .to eq([ [ late_check.id, "2026-02-20" ], [ on_time.id, "2026-02-15" ] ])

      get "/api/v1/admin/pay_stubs/employee/#{worker.id}", params: { limit: 1 }
      expect(response.parsed_body.fetch("pay_stubs").pluck("payroll_item_id")).to eq([ late_check.id ])
    end
  end

  describe "GET /api/v1/admin/pay_stubs/:id/download" do
    it "downloads the legacy R2 object when the new key is absent" do
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"

      expect(response).to have_http_status(:ok)
      expect(response.body).to eq(legacy_pdf)
      expect(response.headers["Content-Type"]).to include("application/pdf")
    end

    it "does not reuse a run-date archive after a check-date override is saved, while keeping unaffected archives intact" do
      override_date = Date.new(2026, 4, 20)
      override_key = "paystubs/2026/company_#{company.id}/employee_#{employee.id}/payroll_item_#{payroll_item.id}_pay_date_20260420.pdf"
      second_unversioned_key = "paystubs/2026/company_#{company.id}/employee_#{second_employee.id}/payroll_item_#{second_payroll_item.id}_20260415.pdf"
      second_valid_pdf = PayStubGenerator.new(second_payroll_item).generate
      stored_keys = { new_key => "%PDF-stale-run-date", legacy_key => "%PDF-stale-legacy", second_unversioned_key => second_valid_pdf }

      allow(storage).to receive(:exists?) { |key| stored_keys.key?(key) }
      allow(storage).to receive(:download) { |key| stored_keys.fetch(key) }
      allow(storage).to receive(:upload) { |key, bytes, **| stored_keys[key] = bytes }

      payroll_item.update!(check_date: override_date)

      # Metadata reports the override date and does not claim the stale run-date archive is current.
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("pay_stub")).to include(
        "pay_date" => "2026-04-20",
        "generated" => false,
        "storage_key" => override_key
      )

      # Download generates a fresh PDF with the override check date instead of serving the stale archive.
      expect(storage).not_to receive(:download).with(new_key)
      expect(storage).not_to receive(:download).with(legacy_key)
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).to include("04/20/2026")
      expect(text).not_to include("04/15/2026")

      # An unaffected item in the same run still reuses its valid pre-patch run-date archive without rewriting it.
      expect(storage).not_to receive(:upload).with(second_unversioned_key, anything, anything)
      get "/api/v1/admin/pay_stubs/#{second_payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq(second_valid_pdf)

      # Generating after the override stores under the distinct override-date key, which show and download then reuse.
      post "/api/v1/admin/pay_stubs/#{payroll_item.id}/generate"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("pay_stub")).to include("generated" => true, "storage_key" => override_key)
      expect(stored_keys[override_key]).to be_present

      get "/api/v1/admin/pay_stubs/#{payroll_item.id}"
      expect(response.parsed_body.fetch("pay_stub")).to include("generated" => true, "storage_key" => override_key)

      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq(stored_keys[override_key])
      expect(response.headers["Content-Disposition"]).to include("paystub_Stub_2026-04-20.pdf")

      # Updating check_date again invalidates reuse of the earlier override archive.
      payroll_item.update!(check_date: Date.new(2026, 4, 25))
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      updated_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(updated_text).to include("04/25/2026")
      expect(updated_text).not_to include("04/20/2026")
    end

    it "rejects a pre-patch unversioned run-date archive printing an old override date after the override is cleared, while reusing valid archives" do
      payroll_item.update!(check_date: Date.new(2026, 4, 20))
      stale_override_pdf = PayStubGenerator.new(payroll_item).generate
      valid_run_date_pdf = PayStubGenerator.new(second_payroll_item).generate
      second_unversioned_key = "paystubs/2026/company_#{company.id}/employee_#{second_employee.id}/payroll_item_#{second_payroll_item.id}_20260415.pdf"
      versioned_run_date_key = "paystubs/2026/company_#{company.id}/employee_#{employee.id}/payroll_item_#{payroll_item.id}_pay_date_20260415.pdf"

      stored_keys = {
        new_key => stale_override_pdf,
        second_unversioned_key => valid_run_date_pdf
      }
      allow(storage).to receive(:exists?) { |key| stored_keys.key?(key) }
      allow(storage).to receive(:download) { |key| stored_keys.fetch(key) }

      # Clearing the override back to nil (and resetting to April 15) must reject the April 20 PDF in both show and download.
      [ nil, Date.new(2026, 4, 15) ].each do |reset_date|
        payroll_item.update!(check_date: reset_date)

        get "/api/v1/admin/pay_stubs/#{payroll_item.id}"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("pay_stub")).to include(
          "pay_date" => "2026-04-15",
          "generated" => false,
          "storage_key" => versioned_run_date_key
        )

        get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
        expect(response).to have_http_status(:ok)
        expect(response.headers["Content-Disposition"]).to include("paystub_Stub_2026-04-15.pdf")
        text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
        expect(text).to include("04/15/2026")
        expect(text).not_to include("04/20/2026")
      end

      # Valid pre-patch archive matching the run date is still reused directly without rewriting.
      expect(storage).not_to receive(:upload)
      get "/api/v1/admin/pay_stubs/#{second_payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq(valid_run_date_pdf)

      # Spoofed Pay Date text in a department name, multiline check number, page-2 pay-date row, or missing pay-date row
      # must not trick the unversioned archive check into reusing a stale or unverified PDF.
      period_text = "#{pay_period.start_date.strftime('%m/%d/%Y')} - #{pay_period.end_date.strftime('%m/%d/%Y')}"
      payroll_item.update!(check_date: Date.new(2026, 4, 20))
      department.update!(name: "Pay Date: 04/15/2026")
      spoofed_dept_pdf = PayStubGenerator.new(payroll_item.reload).generate
      department.update!(name: "Operations")
      payroll_item.update!(check_number: "1001\nPay Period: #{period_text}\nPay Date: 04/15/2026")
      spoofed_check_pdf = PayStubGenerator.new(payroll_item.reload).generate
      payroll_item.update!(check_number: nil)
      page_two_stale_pdf = Prawn::Document.new do |pdf|
        pdf.text "Header"
        pdf.start_new_page
        pdf.text "Pay Period: #{period_text}"
        pdf.text "Pay Date: 04/15/2026"
        pdf.text "Page two decoy archive"
      end.render
      dateless_pdf = Prawn::Document.new { |pdf| pdf.text "Unverified archive without pay date row" }.render
      conflicting_dates_pdf = Prawn::Document.new do |pdf|
        pdf.text "EARNINGS STATEMENT"
        pdf.text "Pay Period: #{period_text}"
        pdf.text "Pay Date: 04/15/2026"
        pdf.text "Pay Date: 04/20/2026"
        pdf.text "EARNINGS"
      end.render

      payroll_item.update!(check_date: nil)
      [ spoofed_dept_pdf, spoofed_check_pdf, page_two_stale_pdf, dateless_pdf, conflicting_dates_pdf ].each do |bad_pdf|
        stored_keys[new_key] = bad_pdf
        get "/api/v1/admin/pay_stubs/#{payroll_item.id}"
        expect(response.parsed_body.fetch("pay_stub")).to include("generated" => false, "storage_key" => versioned_run_date_key)

        get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
        expect(response).to have_http_status(:ok)
        text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
        expect(text).to include("04/15/2026")
        expect(text).not_to include("04/20/2026", "Unverified archive without pay date row", "Page two decoy archive")
      end

      # A company literally named "EARNINGS" before "EARNINGS STATEMENT" must still allow valid archive reuse.
      company.update!(name: "EARNINGS")
      earnings_company_pdf = Prawn::Document.new do |pdf|
        pdf.text "EARNINGS"
        pdf.text "EARNINGS STATEMENT"
        pdf.text "Pay Period: #{period_text}"
        pdf.text "Pay Date: 04/15/2026"
        pdf.text "EARNINGS"
        pdf.text "Archived EARNINGS company stub"
      end.render
      stored_keys[new_key] = earnings_company_pdf
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}"
      expect(response.parsed_body.fetch("pay_stub")).to include("generated" => true, "storage_key" => new_key)
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq(earnings_company_pdf)
      company.update!(name: "Staff HQ")

      # Stale staging-prefixed unversioned archive must not block reuse of a valid production unversioned archive,
      # and when only the stale staging-prefixed archive exists, download regenerates with April 15.
      old_env = ENV["DEPLOYMENT_ENV"]
      old_shared_storage = ENV["STAGING_SHARES_PRODUCTION_STORAGE"]
      old_shared_clerk = ENV["STAGING_SHARES_PRODUCTION_CLERK"]
      old_prefix = ENV["STAGING_STORAGE_WRITE_PREFIX"]
      begin
        ENV["DEPLOYMENT_ENV"] = "staging"
        ENV["STAGING_SHARES_PRODUCTION_STORAGE"] = "true"
        ENV["STAGING_SHARES_PRODUCTION_CLERK"] = "true"
        ENV["STAGING_STORAGE_WRITE_PREFIX"] = "staging/2026-04-20/"
        staging_unversioned_key = StagingStoragePolicy.new_key(new_key)

        valid_prod_pdf = Prawn::Document.new do |pdf|
          pdf.text "Pay Period: #{period_text}"
          pdf.text "Pay Date: 04/15/2026"
          pdf.text "Valid production fallback archive"
        end.render
        stored_keys[staging_unversioned_key] = stale_override_pdf
        stored_keys[new_key] = valid_prod_pdf

        get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
        expect(response).to have_http_status(:ok)
        fallback_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
        expect(fallback_text).to include("Valid production fallback archive", "04/15/2026")
        expect(fallback_text).not_to include("04/20/2026")

        stored_keys.delete(new_key)
        get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
        expect(response).to have_http_status(:ok)
        staging_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
        expect(staging_text).to include("04/15/2026")
        expect(staging_text).not_to include("04/20/2026")
      ensure
        old_env.nil? ? ENV.delete("DEPLOYMENT_ENV") : ENV["DEPLOYMENT_ENV"] = old_env
        old_shared_storage.nil? ? ENV.delete("STAGING_SHARES_PRODUCTION_STORAGE") : ENV["STAGING_SHARES_PRODUCTION_STORAGE"] = old_shared_storage
        old_shared_clerk.nil? ? ENV.delete("STAGING_SHARES_PRODUCTION_CLERK") : ENV["STAGING_SHARES_PRODUCTION_CLERK"] = old_shared_clerk
        old_prefix.nil? ? ENV.delete("STAGING_STORAGE_WRITE_PREFIX") : ENV["STAGING_STORAGE_WRITE_PREFIX"] = old_prefix
      end
    end

    it "continues to the next archive candidate when a storage download raises a transient error" do
      # Unversioned lookup: transient read error on new_key falls through to legacy_key.
      allow(storage).to receive(:exists?) { |key| [ new_key, legacy_key ].include?(key) }
      allow(storage).to receive(:download).with(new_key).and_raise(R2StorageService::DownloadError, "transient R2 error")
      allow(storage).to receive(:download).with(legacy_key).and_return(legacy_pdf)

      get "/api/v1/admin/pay_stubs/#{payroll_item.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("pay_stub")).to include("generated" => true, "storage_key" => legacy_key)

      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq(legacy_pdf)

      # Versioned lookup: transient read error on the staging-prefixed key falls through to the production versioned key.
      old_env = ENV["DEPLOYMENT_ENV"]
      old_shared_storage = ENV["STAGING_SHARES_PRODUCTION_STORAGE"]
      old_shared_clerk = ENV["STAGING_SHARES_PRODUCTION_CLERK"]
      old_prefix = ENV["STAGING_STORAGE_WRITE_PREFIX"]
      begin
        ENV["DEPLOYMENT_ENV"] = "staging"
        ENV["STAGING_SHARES_PRODUCTION_STORAGE"] = "true"
        ENV["STAGING_SHARES_PRODUCTION_CLERK"] = "true"
        ENV["STAGING_STORAGE_WRITE_PREFIX"] = "staging/2026-04-20/"

        prod_versioned_key = "paystubs/2026/company_#{company.id}/employee_#{employee.id}/payroll_item_#{payroll_item.id}_pay_date_20260415.pdf"
        staging_versioned_key = StagingStoragePolicy.new_key(prod_versioned_key)
        preserved_versioned_pdf = Prawn::Document.new do |pdf|
          pdf.text "Preserved production versioned statement"
        end.render

        allow(storage).to receive(:exists?) { |key| [ staging_versioned_key, prod_versioned_key ].include?(key) }
        allow(storage).to receive(:download).with(staging_versioned_key).and_raise(R2StorageService::DownloadError, "transient R2 error")
        allow(storage).to receive(:download).with(prod_versioned_key).and_return(preserved_versioned_pdf)

        get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
        expect(response).to have_http_status(:ok)
        page_text = PDF::Reader.new(StringIO.new(response.body)).pages.first.text
        expect(page_text).to include(StagingOutboundPolicy::LABEL, "Preserved production versioned statement")
      ensure
        old_env.nil? ? ENV.delete("DEPLOYMENT_ENV") : ENV["DEPLOYMENT_ENV"] = old_env
        old_shared_storage.nil? ? ENV.delete("STAGING_SHARES_PRODUCTION_STORAGE") : ENV["STAGING_SHARES_PRODUCTION_STORAGE"] = old_shared_storage
        old_shared_clerk.nil? ? ENV.delete("STAGING_SHARES_PRODUCTION_CLERK") : ENV["STAGING_SHARES_PRODUCTION_CLERK"] = old_shared_clerk
        old_prefix.nil? ? ENV.delete("STAGING_STORAGE_WRITE_PREFIX") : ENV["STAGING_STORAGE_WRITE_PREFIX"] = old_prefix
      end
    end

    it "ignores a matching Pay Date row on page two when validating an unversioned archive" do
      period_text = "#{pay_period.start_date.strftime('%m/%d/%Y')} - #{pay_period.end_date.strftime('%m/%d/%Y')}"
      versioned_run_date_key = "paystubs/2026/company_#{company.id}/employee_#{employee.id}/payroll_item_#{payroll_item.id}_pay_date_20260415.pdf"
      page_two_only_pdf = Prawn::Document.new do |pdf|
        pdf.text "EARNINGS STATEMENT"
        pdf.start_new_page
        pdf.text "Pay Period: #{period_text}"
        pdf.text "Pay Date: 04/15/2026"
        pdf.text "Page two decoy archive"
      end.render

      allow(storage).to receive(:exists?) { |key| key == new_key }
      allow(storage).to receive(:download).with(new_key).and_return(page_two_only_pdf)

      get "/api/v1/admin/pay_stubs/#{payroll_item.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("pay_stub")).to include(
        "generated" => false,
        "storage_key" => versioned_run_date_key
      )

      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).to include("04/15/2026")
      expect(text).not_to include("Page two decoy archive")
    end
  end

  describe "current statement eligibility for individual downloads" do
    it "generates a fresh zero-net statement instead of reusing an old cached payment label" do
      payroll_item.update!(net_pay: 0)
      expect(storage).not_to receive(:download)

      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"

      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ")
      expect(text).to include("Earnings statement only - no payment issued")
    end

    it "does not generate a current statement for financially reversed or no-activity records" do
      payroll_item.update!(voided: true, **payroll_reversal_fixture, voided_at: Time.current, void_reason: "Cancelled test payroll")
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Reversed payroll")

      payroll_item.update!(voided: false, payroll_reversed_at: nil, payroll_reversed_by_id: nil, payroll_reversal_reason: nil, gross_pay: 0, net_pay: 0)
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("no earnings-statement activity")
    end
  end

  describe "POST /api/v1/admin/pay_stubs/batch_generate" do
    before do
      allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:r2_configured?).and_return(false)
    end

    it "generates retired-check wage statements, skips no activity and excludes financial reversals" do
      unpaid_employee = create(:employee, company: company, department: department, first_name: "Una", last_name: "Paid")
      voided_employee = create(:employee, company: company, department: department, first_name: "Vera", last_name: "Voided")
      create(:payroll_item, pay_period: pay_period, employee: unpaid_employee, gross_pay: 0, net_pay: 0, check_number: nil)
      create(:payroll_item, :voided, **payroll_reversal_fixture, pay_period: pay_period, employee: voided_employee, gross_pay: 1200, net_pay: 960)
      retired_employee = create(:employee, company: company, department: department, first_name: "Retained", last_name: "Wages")
      retired = create(:payroll_item, :voided, pay_period: pay_period, employee: retired_employee, gross_pay: 500, net_pay: 400)

      post "/api/v1/admin/pay_stubs/batch_generate", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("total")).to eq(4)
      expect(response.parsed_body.fetch("generated")).to eq(3)
      expect(response.parsed_body.fetch("skipped")).to eq(1)
      expect(response.parsed_body.fetch("errors")).to eq(0)
      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id, payroll_item_ids: [ retired.id ] }
      expect(response).to have_http_status(:ok)
      expect(CombinePDF.parse(response.body).pages.count).to eq(1)
    end
  end

  describe "POST /api/v1/admin/pay_stubs/batch_pdf" do
    before do
      allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:r2_configured?).and_return(false)
    end

    it "downloads one combined plain-paper pay stub PDF for a pay period" do
      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Type"]).to include("application/pdf")
      expect(response.headers["Content-Disposition"]).to include("paystubs_2026-04-15.pdf")
      expect(response.body).to start_with("%PDF")
      expect(CombinePDF.parse(response.body).pages.count).to eq(2)
    end

    it "reads the CJK font at most once for a 20-stub batch" do
      employee.update!(last_name: "王")
      second_employee.update!(last_name: "王")
      18.times do
        worker = create(:employee, company: company, department: department, last_name: "王")
        create(:payroll_item, pay_period: pay_period, employee: worker, gross_pay: 500, net_pay: 400)
      end

      previous_bytes = PdfUnicodeFont.instance_variable_get(:@cjk_font_bytes)
      PdfUnicodeFont.instance_variable_set(:@cjk_font_bytes, nil)
      allow(File).to receive(:binread).and_call_original
      expect(File).to receive(:binread).with(PdfUnicodeFont::CJK_FILE).once.and_call_original
      allow(TTFunk::File).to receive(:open).and_call_original
      expect(TTFunk::File).not_to receive(:open).with(PdfUnicodeFont::CJK_FILE)

      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      pages = PDF::Reader.new(StringIO.new(response.body)).pages
      expect(pages.size).to eq(20)
      expect(pages.map(&:text)).to all(include("王"))
    ensure
      PdfUnicodeFont.instance_variable_set(:@cjk_font_bytes, previous_bytes)
    end

    it "skips payroll items with no pay activity when printing all pay stubs" do
      unpaid_employee = create(:employee, company: company, department: department, first_name: "Una", last_name: "Paid")
      create(:payroll_item, pay_period: pay_period, employee: unpaid_employee, gross_pay: 0, net_pay: 0, check_number: nil)

      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Pay-Stubs-Generated"]).to eq("2")
      expect(response.headers["X-Pay-Stubs-Skipped"]).to eq("1")
      expect(CombinePDF.parse(response.body).pages.count).to eq(2)
    end

    it "includes wage-positive zero-net and reimbursement-only statements exactly once without issuing payments" do
      zero_employee = create(:employee, company: company, department: department, first_name: "Avery", last_name: "Example")
      zero_item = create(:payroll_item, pay_period: pay_period, employee: zero_employee,
        hours_worked: 21.37, gross_pay: 197.67, total_deductions: 197.67,
        social_security_tax: 12.26, medicare_tax: 2.87, loan_payment: 182.54, net_pay: 0)
      reimb_employee = create(:employee, company: company, department: department, first_name: "Casey", last_name: "Reimbursement")
      create(:payroll_item, pay_period: pay_period, employee: reimb_employee,
        gross_pay: 0, non_taxable_pay: 75, net_pay: 75, payment_delivery_method: "direct_deposit")
      previous_attributes = zero_item.attributes
      next_number = company.next_check_number

      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Pay-Stubs-Generated"]).to eq("4")
      pdf_pages = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text)
      expect(pdf_pages.count { |text| text.include?("Avery Example") }).to eq(1)
      zero_text = pdf_pages.find { |text| text.include?("Avery Example") }
      expect(zero_text).to include("197.67", "182.54", "21.37", "$0.00")
      expect(zero_item.reload.attributes).to eq(previous_attributes)
      expect(company.reload.next_check_number).to eq(next_number)
    end

    it "prints a selected statement-only row and negative correction activity" do
      payroll_item.update!(net_pay: 0)
      correction_employee = create(:employee, company: company, department: department, first_name: "Casey", last_name: "Correction")
      correction = create(:payroll_item, pay_period: pay_period, employee: correction_employee,
        correction_for_payroll_item: payroll_item, hours_worked: 0, gross_pay: -100, net_pay: -80,
        total_deductions: -20, withholding_tax: -20)

      post "/api/v1/admin/pay_stubs/batch_pdf", params: {
        pay_period_id: pay_period.id, payroll_item_ids: [ payroll_item.id, correction.id, payroll_item.id ]
      }

      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Pay-Stubs-Generated"]).to eq("2")
      expect(CombinePDF.parse(response.body).pages.count).to eq(2)
      expect(PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ")).to include("Casey Correction", "-$100.00")
    end

    it "does not expose a legacy-excluded row through an explicit selection" do
      empty_employee = create(:employee, company: company, department: department)
      empty = create(:payroll_item, pay_period: pay_period, employee: empty_employee, hours_worked: 0)
      PayrollItemLegacyDisposition.create!(payroll_item: empty, company: company,
        created_by: admin_user, reason: "verified_empty_legacy_item", evidence_digest: "a" * 64)

      post "/api/v1/admin/pay_stubs/batch_pdf", params: {
        pay_period_id: pay_period.id, payroll_item_ids: [ empty.id ]
      }

      expect(response).to have_http_status(:not_found)
    end

    it "limits the combined PDF to selected payroll items" do
      post "/api/v1/admin/pay_stubs/batch_pdf", params: {
        pay_period_id: pay_period.id,
        payroll_item_ids: [ second_payroll_item.id ]
      }

      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include("selected_paystubs_2026-04-15.pdf")
      expect(CombinePDF.parse(response.body).pages.count).to eq(1)
    end

    it "rejects selected payroll items outside the pay period" do
      other_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 4, 30))
      other_item = create(:payroll_item, pay_period: other_period, employee: employee)

      post "/api/v1/admin/pay_stubs/batch_pdf", params: {
        pay_period_id: pay_period.id,
        payroll_item_ids: [ other_item.id ]
      }

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body.fetch("error")).to eq("One or more selected pay stubs were not found")
    end

    it "reports selected unpaid payroll items clearly" do
      unpaid_employee = create(:employee, company: company, department: department, first_name: "Una", last_name: "Paid")
      unpaid_item = create(:payroll_item, pay_period: pay_period, employee: unpaid_employee, gross_pay: 0, net_pay: 0, check_number: nil)

      post "/api/v1/admin/pay_stubs/batch_pdf", params: {
        pay_period_id: pay_period.id,
        payroll_item_ids: [ unpaid_item.id ]
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Selected employees have no earnings-statement activity in this pay period")
      expect(response.parsed_body.fetch("details")).to include(unpaid_employee.full_name)
    end

    it "reports selected financially reversed payroll items clearly" do
      voided_employee = create(
        :employee,
        company: company,
        department: department,
        first_name: "Vera",
        last_name: "Voided"
      )
      voided_item = create(
        :payroll_item,
        :voided,
        **payroll_reversal_fixture,
        pay_period: pay_period,
        employee: voided_employee,
        gross_pay: 1200.0,
        net_pay: 960.0
      )

      post "/api/v1/admin/pay_stubs/batch_pdf", params: {
        pay_period_id: pay_period.id,
        payroll_item_ids: [ voided_item.id ]
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Reversed payroll does not have printable pay stubs")
      expect(response.parsed_body.fetch("details")).to include(voided_employee.full_name)
    end
  end

  describe "POST /api/v1/admin/pay_stubs/direct_deposit_stubs_pdf" do
    let!(:deposit_employee) { create(:employee, company: company, department: department, first_name: "Dina", last_name: "Deposit", payment_delivery_method: "direct_deposit") }
    let!(:deposit_item) do
      create(:payroll_item, pay_period: pay_period, employee: deposit_employee,
        payment_delivery_method: "direct_deposit", check_number: nil, gross_pay: 600, net_pay: 500)
    end

    it "retains voided paper-check wages in explicit all statements while non-check defaults follow the run method" do
      payroll_item.update!(voided: true, check_number: "8101")
      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id, non_check_only: true }
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join
      expect(text).not_to include(employee.full_name)
      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id }
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join
      expect(text).to include(employee.full_name, deposit_employee.full_name)
    end

    it "includes deposits and zero-net activity in non-check statements using this run's method" do
      zero = create(:payroll_item, pay_period: pay_period,
        employee: create(:employee, company: company, first_name: "Zoe", last_name: "Zero"),
        payment_delivery_method: "paper_check", gross_pay: 50, net_pay: 0)
      deposit_employee.update!(payment_delivery_method: "paper_check")
      post "/api/v1/admin/pay_stubs/batch_pdf", params: { pay_period_id: pay_period.id, non_check_only: true }
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join
      expect(text).to include(deposit_employee.full_name, zero.employee.full_name)
      expect(text).not_to include("Pat Stub", "Alex Ledger")
      expect(response.headers["Content-Disposition"]).to include("non_check_statements_2026-04-15.pdf")
      expect(response.headers["X-Pay-Stubs-Generated"]).to eq("2")
    end

    it "prints only direct-deposit employees on the existing earnings stub" do
      post "/api/v1/admin/pay_stubs/direct_deposit_stubs_pdf", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include("direct_deposit_stubs_2026-04-15.pdf")
      expect(CombinePDF.parse(response.body).pages.count).to eq(1)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ")
      expect(text).to include("EARNINGS STATEMENT", "Dina Deposit", "Direct deposit")
      expect(text).not_to include("Pat Stub", "Alex Ledger")
    end

    it "keeps statement-only deposits in all statements, separate from positive-net deposit printing" do
      deposit_item.update!(net_pay: 0)

      post "/api/v1/admin/pay_stubs/direct_deposit_stubs_pdf", params: { pay_period_id: pay_period.id }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("No direct-deposit")

      post "/api/v1/admin/pay_stubs/batch_pdf", params: {
        pay_period_id: pay_period.id, payroll_item_ids: [ deposit_item.id ]
      }
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Pay-Stubs-Generated"]).to eq("1")
    end

    it "names each incompatible selection and explains how to print their statements" do
      deposit_item.update!(net_pay: 0)

      post "/api/v1/admin/pay_stubs/direct_deposit_stubs_pdf", params: {
        pay_period_id: pay_period.id, payroll_item_ids: [ deposit_item.id, payroll_item.id ]
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Select only direct-deposit employees with a positive payment")
      expect(response.parsed_body.fetch("details")).to include("Dina Deposit", "Pat Stub", "Remove", "use all earnings statements")
      expect(response.parsed_body.fetch("details")).not_to include("Alex Ledger")
    end

    it "rejects a paper-check item in an explicit stub selection" do
      post "/api/v1/admin/pay_stubs/direct_deposit_stubs_pdf", params: {
        pay_period_id: pay_period.id, payroll_item_ids: [ deposit_item.id, payroll_item.id ]
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("only direct-deposit")
    end
  end
  it "marks a stored staging PDF through the real pay-stub route" do
    period_text = "#{pay_period.start_date.strftime('%m/%d/%Y')} - #{pay_period.end_date.strftime('%m/%d/%Y')}"
    date_text = pay_period.pay_date.strftime("%m/%d/%Y")
    original = Prawn::Document.new do |pdf|
      pdf.text "Pay Period: #{period_text}"
      pdf.text "Pay Date: #{date_text}"
      pdf.text "Synthetic preserved statement"
    end.render
    allow(storage).to receive(:download).with(legacy_key).and_return(original)
    old = ENV["DEPLOYMENT_ENV"]
    begin
      ENV["DEPLOYMENT_ENV"] = "staging"
      get "/api/v1/admin/pay_stubs/#{payroll_item.id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include("STAGING_")
      page_text = PDF::Reader.new(StringIO.new(response.body)).pages.first.text
      expect(page_text).to include(StagingOutboundPolicy::LABEL, "Synthetic preserved statement")
    ensure
      old.nil? ? ENV.delete("DEPLOYMENT_ENV") : ENV["DEPLOYMENT_ENV"] = old
    end
  end
end
