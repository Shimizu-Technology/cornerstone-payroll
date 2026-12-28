# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Check print runs", :check_write_guard, type: :request do
  include PayrollSourceFreshnessFixture

  let(:company) { create(:company) }
  let(:admin_user) { create(:user, company: company, organization: company.organization) }
  let(:pay_period) { create(:pay_period, :committed, company: company) }
  let(:print_run) do
    CheckPrintRun.create!(
      company: company,
      pay_period: pay_period,
      created_by: admin_user,
      status: "generated",
      check_stock_type: company.check_stock_type,
      starting_slot: 1,
      selected_count: 1,
      manifest: [ { "source_type" => "payroll_item", "source_id" => 123 } ],
      storage_key: "check-print-runs/spec-package.pdf",
      filename: "spec-package.pdf",
      sha256: "a" * 64,
      byte_size: 100,
      generated_at: Time.current
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::CheckPrintRunsController)
      .to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::CheckPrintRunsController)
      .to receive(:current_user).and_return(admin_user)
  end

  it "returns a structured conflict when the pay period is no longer printable" do
    pay_period.update!(status: "calculated", committed_at: nil)

    get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_queue"

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to eq(
      "error" => "Checks are only available for committed pay periods"
    )
  end

  it "lists saved packages for the current pay period without exposing another client" do
    print_run.update!(
      status: "confirmed",
      confirmed_at: Time.current,
      confirmed_by: admin_user
    )
    other_company = create(:company)
    other_period = create(:pay_period, :committed, company: other_company)
    CheckPrintRun.create!(
      company: other_company,
      pay_period: other_period,
      status: "confirmed",
      check_stock_type: other_company.check_stock_type,
      starting_slot: 1,
      selected_count: 1,
      manifest: [ { "source_type" => "payroll_item", "source_id" => 999 } ],
      storage_key: "check-print-runs/other-package.pdf",
      filename: "other-package.pdf",
      sha256: "b" * 64,
      byte_size: 100,
      generated_at: Time.current,
      confirmed_at: Time.current
    )

    get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("check_print_runs").sole).to include(
      "id" => print_run.id,
      "confirmation_state" => "confirmed",
      "confirmation_issue" => nil
    )
  end

  it "keeps a prepared package downloadable as an immutable record" do
    bytes = "%PDF-1.4 saved package"
    print_run.update_columns(
      status: "prepared",
      sha256: Digest::SHA256.hexdigest(bytes),
      byte_size: bytes.bytesize
    )
    allow_any_instance_of(R2StorageService).to receive(:download).and_return(bytes)
    allow(CheckPackagePreparation).to receive(:current_run?).and_return(true)

    get "/api/v1/admin/check_print_runs/#{print_run.id}/pdf"

    expect(response).to have_http_status(:ok)
    expect(response.body).to eq(bytes)
  end

  it "refuses an outdated prepared PDF before downloading it" do
    print_run.update_column(:status, "prepared")
    allow(R2StorageService).to receive(:new).and_call_original

    get "/api/v1/admin/check_print_runs/#{print_run.id}/pdf"

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to include("no longer match")
    expect(R2StorageService).not_to have_received(:new)
  end

  context "with the payment hold rule on" do
    let(:company) { native_company!(organization: create(:organization)) }

    around do |example|
      setting = PayrollSourceFreshness::HOLD_RULE_ENV
      previous = ENV[setting]
      ENV[setting] = "on"
      example.run
    ensure
      ENV[setting] = previous
    end

    it "refuses an employee-only package when time starts during the storage download" do
      allow(Timekeeping::Retirement::DetachedCheckCorrectionGate).to receive(:eligible_scope?).and_return(false)
      employee = native_employee!(company)
      activation = native_activation!(company, admin_user)
      item = create(:payroll_item, :with_check, company: company, pay_period: pay_period, employee: employee)
      bytes = "%PDF-1.4 saved package"
      print_run.update_columns(
        manifest: [ { "source_type" => "payroll_item", "source_id" => item.id } ],
        sha256: Digest::SHA256.hexdigest(bytes), byte_size: bytes.bytesize)
      print_run.update!(status: "confirmed", confirmed_at: Time.current, confirmed_by: admin_user)
      storage = instance_double(R2StorageService)
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(storage).to receive(:download).with(print_run.storage_key) do
        native_shift!(company: company, subject: clock_subject!(company, employee), activation: activation,
          work_date: pay_period.start_date)
        bytes
      end

      get "/api/v1/admin/check_print_runs/#{print_run.id}/pdf"

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to eq(PayrollSourceFreshness::UNCONFIRMED_RELEASE_MESSAGE)
    end
  end

  [ 0, 20 ].each do |non_taxable_pay|
    it "invalidates the old summary digest with #{non_taxable_pay} non-taxable pay while preserving confirmed PDFs" do
      company.update!(check_stock_type: "bottom_check")
      item = create(:payroll_item, :with_check, company: company, pay_period: pay_period,
        employee: create(:employee, company: company), non_taxable_pay: non_taxable_pay)
      payload = CheckGenerator.new(item).render_input_payload
      expect(payload.fetch("summary")).to include("non_taxable_pay" => format("%.2f", non_taxable_pay), "ytd_non_taxable_pay" => format("%.2f", non_taxable_pay))
      payload.fetch("summary").except!("non_taxable_pay", "ytd_non_taxable_pay")
      bytes = "%PDF-1.4 original saved check"
      run = CheckPrintRun.create!(company: company, pay_period: pay_period, created_by: admin_user,
        status: "prepared", check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 1,
        storage_key: "check-print-runs/old-summary.pdf", filename: "old-summary.pdf", generated_at: Time.current,
        sha256: Digest::SHA256.hexdigest(bytes), byte_size: bytes.bytesize,
        manifest: [ {
          "key" => "payroll_item:#{item.id}", "source_type" => "payroll_item", "source_id" => item.id,
          "check_number" => item.check_number, "payee" => item.employee.full_name,
          "amount" => format("%.2f", item.net_pay), "source_updated_at" => item.updated_at.iso8601(6),
          "printed_at" => nil, "print_count" => 0,
          "render_input_digest" => CheckPrintRenderFingerprint.for_payload(payload)
        } ])
      storage = instance_double(R2StorageService)
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(storage).to receive(:download).and_return(bytes)

      get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs"
      expect(response.parsed_body.fetch("check_print_runs").sole.fetch("confirmation_state")).to eq("outdated")
      get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
      expect(response).to have_http_status(:conflict)
      expect(storage).not_to have_received(:download)

      run.update!(status: "confirmed", confirmed_at: Time.current, confirmed_by: admin_user)
      get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
      expect(response).to have_http_status(:ok)
      expect(response.body).to eq(bytes)
      expect(storage).to have_received(:download).with(run.storage_key).once
    end
  end

  it "forbids client-portal users from listing saved packages" do
    client_user = create(:user, company: company, organization: company.organization, role: "client")
    allow_any_instance_of(Api::V1::Admin::CheckPrintRunsController)
      .to receive(:current_user).and_return(client_user)

    get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs"

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to eq("error" => "Staff access required")
  end

  it "bulk-loads referenced records once per model while verifying package history" do
    employee = create(:employee, company: company)
    item = create(
      :payroll_item,
      company: company,
      pay_period: pay_period,
      employee: employee,
      net_pay: 500,
      check_number: "4101",
      check_print_count: 0,
      check_printed_at: nil
    )
    manifest = [ {
      "key" => "payroll_item:#{item.id}",
      "source_type" => "payroll_item",
      "source_id" => item.id,
      "check_number" => item.check_number,
      "payee" => employee.full_name,
      "amount" => "500.00",
      "source_updated_at" => item.updated_at.iso8601(6),
      "printed_at" => nil,
      "print_count" => 0,
      "render_input_digest" => "d" * 64
    } ]
    2.times do |index|
      CheckPrintRun.create!(
        company: company,
        pay_period: pay_period,
        created_by: admin_user,
        status: "generated",
        check_stock_type: company.check_stock_type,
        starting_slot: 1,
        selected_count: 1,
        manifest: manifest,
        storage_key: "check-print-runs/history-package-#{index}.pdf",
        filename: "history-package-#{index}.pdf",
        sha256: (index + 1).to_s * 64,
        byte_size: 100,
        generated_at: Time.current
      )
    end
    allow(PayrollItem).to receive(:where).and_call_original
    allow(NonEmployeeCheck).to receive(:where).and_call_original
    allow(CheckPrintRenderFingerprint).to receive(:for_record).and_call_original

    get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs"

    expect(response).to have_http_status(:ok)
    history_packages = response.parsed_body.fetch("check_print_runs").select do |saved|
      saved.fetch("filename").start_with?("history-package-")
    end
    expect(history_packages.pluck("confirmation_state")).to all(eq("legacy"))
    expect(PayrollItem).to have_received(:where).once
    expect(NonEmployeeCheck).to have_received(:where).once
    expect(CheckPrintRenderFingerprint).not_to have_received(:for_record)
  end

  it "does not report a digest-bearing package ready before related render inputs are verified" do
    employee = create(:employee, company: company, address_line1: "1 Original Street")
    item = create(
      :payroll_item,
      company: company,
      pay_period: pay_period,
      employee: employee,
      net_pay: 500,
      check_number: "4102",
      check_print_count: 0,
      check_printed_at: nil
    )
    digest = CheckPrintRenderFingerprint.for_record(
      item,
      company: company,
      check_stock_type: company.check_stock_type
    )
    run = CheckPrintRun.create!(
      company: company,
      pay_period: pay_period,
      created_by: admin_user,
      status: "generated",
      check_stock_type: company.check_stock_type,
      starting_slot: 1,
      selected_count: 1,
      manifest: [ {
        "key" => "payroll_item:#{item.id}",
        "source_type" => "payroll_item",
        "source_id" => item.id,
        "check_number" => item.check_number,
        "payee" => employee.full_name,
        "amount" => "500.00",
        "source_updated_at" => item.updated_at.iso8601(6),
        "printed_at" => nil,
        "print_count" => 0,
        "render_input_digest" => digest
      } ],
      storage_key: "check-print-runs/render-input-change.pdf",
      filename: "render-input-change.pdf",
      sha256: "f" * 64,
      byte_size: 100,
      generated_at: Time.current
    )
    employee.update!(address_line1: "2 Changed Avenue")

    get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs"

    payload = response.parsed_body.fetch("check_print_runs").find { |saved| saved.fetch("id") == run.id }
    expect(payload).to include(
      "confirmation_state" => "legacy",
      "confirmation_issue" => "This package predates automatic preparation. Generate a new package to prepare these checks."
    )
  end

  it "marks legacy packages with missing source references outdated" do
    print_run.update_column(:manifest, [ { "source_id" => 123 } ])

    get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs"

    payload = response.parsed_body.fetch("check_print_runs").sole
    expect(payload).to include("confirmation_state" => "outdated")
    expect(payload.fetch("confirmation_issue")).to include("invalid check reference")
  end

  it "marks an unconfirmed saved package outdated when its check data changed" do
    employee = create(:employee, company: company)
    item = create(
      :payroll_item,
      company: company,
      pay_period: pay_period,
      employee: employee,
      net_pay: 500,
      check_number: "4101",
      check_print_count: 0,
      check_printed_at: nil
    )
    run = CheckPrintRun.create!(
      company: company,
      pay_period: pay_period,
      created_by: admin_user,
      status: "generated",
      check_stock_type: company.check_stock_type,
      starting_slot: 1,
      selected_count: 1,
      manifest: [ {
        "key" => "payroll_item:#{item.id}",
        "source_type" => "payroll_item",
        "source_id" => item.id,
        "check_number" => item.check_number,
        "payee" => employee.full_name,
        "amount" => "500.00",
        "source_updated_at" => item.updated_at.iso8601(6),
        "printed_at" => nil,
        "print_count" => 0
      } ],
      storage_key: "check-print-runs/stale-package.pdf",
      filename: "stale-package.pdf",
      sha256: "c" * 64,
      byte_size: 100,
      generated_at: Time.current
    )
    item.update_columns(net_pay: 501, updated_at: Time.current)

    get "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs"

    payload = response.parsed_body.fetch("check_print_runs").find { |saved| saved.fetch("id") == run.id }
    expect(payload).to include("confirmation_state" => "outdated")
    expect(payload.fetch("confirmation_issue")).to include("different amount")

    get "/api/v1/admin/check_print_runs/#{run.id}/pdf"

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to include("different amount")
  end

  it "returns a structured retryable response when package generation has an infrastructure failure" do
    service = instance_double(CheckPrintRunGenerationService)
    allow(CheckPrintRunGenerationService).to receive(:new).and_return(service)
    allow(service).to receive(:call).and_raise(R2StorageService::UploadError, "private storage detail")
    allow(Rails.logger).to receive(:error)

    post "/api/v1/admin/pay_periods/#{pay_period.id}/check_print_runs",
      params: { payroll_item_ids: [ 123 ], non_employee_check_ids: [], starting_slot: 1 }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq(
      "error" => "The check package could not be generated. No checks were prepared. Please try again."
    )
    expect(response.body).not_to include("private storage detail")
    expect(Rails.logger).to have_received(:error).with(include(
      "[check_print_runs#create]",
      "R2StorageService::UploadError: private storage detail"
    ))
  end

  it "answers a PDF download whose organization changed under the lock with the organization-changed conflict" do
    print_run.update!(status: "confirmed", confirmed_at: Time.current, confirmed_by: admin_user)
    allow_any_instance_of(Api::V1::Admin::CheckPrintRunsController)
      .to receive(:release_ready!).and_raise(CheckWriteLock::OrganizationChanged, "moved")
    allow(R2StorageService).to receive(:new).and_call_original

    get "/api/v1/admin/check_print_runs/#{print_run.id}/pdf"

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "organization_changed")
    expect(R2StorageService).not_to have_received(:new)
  end

  it "does not expose storage details when a generated package download fails" do
    print_run.update!(status: "confirmed", confirmed_at: Time.current, confirmed_by: admin_user)
    allow_any_instance_of(R2StorageService)
      .to receive(:download).and_raise(R2StorageService::DownloadError, "private R2 endpoint detail")
    allow(Rails.logger).to receive(:error)

    get "/api/v1/admin/check_print_runs/#{print_run.id}/pdf"

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq(
      "error" => "The generated check package could not be downloaded. Please try again."
    )
    expect(response.body).not_to include("private R2 endpoint detail")
    expect(Rails.logger).to have_received(:error).with(include(
      "[check_print_runs#pdf]",
      "R2StorageService::DownloadError: private R2 endpoint detail"
    ))
  end

  it "returns the same sanitized response for an unexpected package download failure" do
    print_run.update!(status: "confirmed", confirmed_at: Time.current, confirmed_by: admin_user)
    allow_any_instance_of(R2StorageService)
      .to receive(:download).and_raise(NoMethodError, "unexpected private implementation detail")
    allow(Rails.logger).to receive(:error)

    get "/api/v1/admin/check_print_runs/#{print_run.id}/pdf"

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq(
      "error" => "The generated check package could not be downloaded. Please try again."
    )
    expect(response.body).not_to include("unexpected private implementation detail")
    expect(Rails.logger).to have_received(:error).with(include(
      "[check_print_runs#pdf]",
      "NoMethodError: unexpected private implementation detail"
    ))
  end

  it "does not expose a print-confirmation action" do
    post "/api/v1/admin/check_print_runs/#{print_run.id}/confirm"
    expect(response).to have_http_status(:not_found)
  end
end
