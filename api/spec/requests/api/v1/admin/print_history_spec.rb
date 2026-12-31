# frozen_string_literal: true

require "rails_helper"

# Who opened, saved or printed a pay run's files, and when.
RSpec.describe "Print history", :check_write_guard, type: :request do
  let!(:organization) { create(:organization, name: "Print Firm") }
  let!(:company) { create(:company, organization: organization, name: "Print Client") }
  let!(:other_company) { create(:company, organization: organization, name: "Other Print Client") }
  let!(:staff) { create(:user, organization: organization, company: company, role: :admin, name: "Dana Cruz") }
  let!(:coworker) { create(:user, organization: organization, company: company, role: :admin, name: "Riley Santos") }
  let!(:pay_period) { create(:pay_period, :committed, company: company) }
  let!(:other_run) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 10, 19), end_date: Date.new(2026, 11, 1),
      pay_date: Date.new(2026, 11, 5))
  end
  let!(:avery) { create(:employee, company: company, first_name: "Avery", last_name: "Monroe") }
  let!(:nadine) { create(:employee, company: company, first_name: "Nadine", last_name: "Robles") }
  let!(:avery_item) { create(:payroll_item, :with_check, pay_period: pay_period, employee: avery, gross_pay: 1234, net_pay: 987) }
  let!(:nadine_item) { create(:payroll_item, pay_period: pay_period, employee: nadine, gross_pay: 1234, net_pay: 987) }

  let(:history_url) { "/api/v1/admin/pay_periods/#{pay_period.id}/print_history" }
  let(:bytes) { "%PDF-1.4 saved package" }

  before do
    with_audit_log_owner_escape_hatch { AuditLog.delete_all }
    sign_in_as(staff)
  end

  def sign_in_as(user, at: company)
    stub_portal_user(ApplicationController, user, at)
  end

  def print_run!(status: "prepared", period: pay_period)
    CheckPrintRun.create!(company: company, pay_period: period, created_by: staff, status: status,
      check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 1,
      manifest: [ { "source_type" => "payroll_item", "source_id" => avery_item.id, "check_number" => avery_item.check_number,
        "payee" => "Avery Monroe", "amount" => "987.0" } ],
      storage_key: "check-print-runs/#{SecureRandom.hex(4)}.pdf", filename: "checks.pdf", sha256: Digest::SHA256.hexdigest(bytes),
      byte_size: bytes.bytesize, generated_at: Time.current)
  end

  def serve_saved_checks!
    allow_any_instance_of(R2StorageService).to receive(:download).and_return(bytes)
    allow(CheckPackagePreparation).to receive(:current_run?).and_return(true)
  end

  def log!(action, record_type:, record_id:, metadata: {}, **attributes)
    create(:audit_log, user: staff, organization: organization, company: company, action: action, record_type: record_type,
      record_id: record_id, event_category: "document_access", metadata: metadata, **attributes)
  end

  def history
    get history_url
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("print_history")
  end

  def last_log(action) = AuditLog.where(action: action).order(:id).last

  # By field, not by looking for digits: an id may contain any number.
  def expect_no_pay_details(log)
    known = PrintHistory::FILE_METADATA + %w[purpose opened_record_id access_type http_method path changed_fields response_status]
    expect(log.metadata.keys - known).to be_empty
  end

  describe "recording why a file was fetched" do
    before { serve_saved_checks! }

    %w[print save view].each do |purpose|
      it "keeps #{purpose} on a checks file, with the pay run and the checks in it" do
        run = print_run!
        get "/api/v1/admin/check_print_runs/#{run.id}/pdf", params: { purpose: purpose }

        expect(response).to have_http_status(:ok)
        log = last_log("check_print_runs#pdf")
        expect(log.metadata).to include("purpose" => purpose, "pay_period_id" => pay_period.id,
          "payroll_item_ids" => [ avery_item.id ], "check_count" => 1)
        expect(response.headers["X-File-Record"]).to eq(log.id.to_s)
        expect_no_pay_details(log)
      end
    end

    it "ignores a purpose it doesn't know, and works without one" do
      run = print_run!
      get "/api/v1/admin/check_print_runs/#{run.id}/pdf", params: { purpose: "printed" }
      expect(response).to have_http_status(:ok)
      expect(last_log("check_print_runs#pdf").metadata).not_to have_key("purpose")

      get "/api/v1/admin/check_print_runs/#{run.id}/pdf", params: { purpose: { "a" => "print" } }
      expect(response).to have_http_status(:ok)
      expect(last_log("check_print_runs#pdf").metadata).not_to have_key("purpose")

      get "/api/v1/admin/check_print_runs/#{run.id}/pdf"
      expect(response).to have_http_status(:ok)
      expect(last_log("check_print_runs#pdf").metadata).not_to have_key("purpose")
    end

    it "records nothing when the checks file is refused" do
      run = print_run!
      allow(CheckPackagePreparation).to receive(:current_run?).and_return(false)

      get "/api/v1/admin/check_print_runs/#{run.id}/pdf", params: { purpose: "print" }

      expect(response).to have_http_status(:conflict)
      expect(response.headers["X-File-Record"]).to be_nil
      expect(history).to include("entries" => [], "checks" => nil)
    end

    it "records the pay run and the people for a batch of stubs" do
      allow_any_instance_of(Api::V1::Admin::PayStubsController).to receive(:r2_configured?).and_return(false)
      post "/api/v1/admin/pay_stubs/batch_pdf?purpose=print",
        params: { pay_period_id: pay_period.id, payroll_item_ids: [ avery_item.id, nadine_item.id ] }, as: :json

      expect(response).to have_http_status(:ok), response.body
      log = last_log("pay_stubs#batch_pdf")
      expect(log.metadata).to include("purpose" => "print", "pay_period_id" => pay_period.id, "people_count" => 2)
      expect(log.metadata["payroll_item_ids"]).to contain_exactly(avery_item.id, nadine_item.id)
      expect_no_pay_details(log)
      expect(history.dig("stubs", "print")).to include("file" => "Pay stubs (2 people)", "who" => "Dana Cruz")
    end

    it "records which non-employee check was printed, and its pay run" do
      check = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Island Vendor", amount: 987,
        check_number: "5001")
      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: { purpose: "print",
        expected_check_number: check.check_number, expected_version: check.review_version }

      expect(response).to have_http_status(:ok), response.body
      log = last_log("non_employee_checks#check_pdf")
      expect(log.metadata).to include("purpose" => "print", "pay_period_id" => pay_period.id, "non_employee_check_ids" => [ check.id ],
        "check_number" => "5001")
      expect_no_pay_details(log)
      expect(history.dig("checks", "print")).to include("file" => "Check #5001 for Island Vendor")
    end

    it "records a payroll report for its pay run" do
      get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_period_id: pay_period.id, purpose: "save" }

      expect(response).to have_http_status(:ok), response.body
      expect(history.fetch("entries").first).to include("purpose" => "save", "group" => "reports", "file" => "Payroll register")
      expect_no_pay_details(AuditLog.order(:id).last)
    end

    it "records why a payroll receipt was fetched" do
      receipt = PayrollRunReceipt.new(id: 900_004, company: company, pay_period: pay_period, receipt_number: "R-1")
      allow_any_instance_of(PayPeriod).to receive(:payroll_run_receipt).and_return(receipt)
      allow_any_instance_of(PayrollRunReceipts::PdfGenerator).to receive_messages(generate: bytes, filename: "receipt.pdf")

      get "/api/v1/admin/pay_periods/#{pay_period.id}/receipt/pdf", params: { purpose: "save" }

      expect(response).to have_http_status(:ok), response.body
      expect(last_log("payroll_run_receipt#pdf").metadata).to include("purpose" => "save", "pay_period_id" => pay_period.id)
      expect(history.fetch("entries").first).to include("file" => "Payroll receipt", "purpose" => "save")
    end

    it "records who saved a Form 500, without its amounts" do
      post "/api/v1/form_500s/download?purpose=save", params: { pay_period_id: pay_period.id, form_500: { total_taxes_dollars: "987" } }, as: :json

      expect(response).to have_http_status(:ok), response.body
      log = last_log("form500s#download")
      expect(log.metadata).to include("purpose" => "save", "pay_period_id" => pay_period.id)
      expect_no_pay_details(log)
      expect(history.fetch("entries").first).to include("file" => "Form 500", "purpose" => "save")
    end
  end

  describe "printing or saving a file that is already open" do
    let!(:opened) do
      log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: 900_001, metadata: {
        pay_period_id: pay_period.id, package_number: 3, check_count: 2, payroll_item_ids: [ avery_item.id ], purpose: "view",
        request_id: "abc" })
    end

    def record!(purpose, id: opened.id)
      post "/api/v1/admin/print_history", params: { file_record: id, purpose: purpose }, as: :json
    end

    it "adds a line that copies the file from the person's own record" do
      expect { record!("print") }.to change(AuditLog, :count).by(1)

      expect(response).to have_http_status(:no_content)
      log = AuditLog.order(:id).last
      expect(log).to have_attributes(action: "check_print_runs#pdf", record_id: 900_001, user_id: staff.id, company_id: company.id)
      expect(log.metadata).to include("purpose" => "print", "package_number" => 3, "opened_record_id" => opened.id,
        "pay_period_id" => pay_period.id)
      expect(history.dig("checks", "print")).to include("file" => "Checks file #3 (2 checks)", "who" => "Dana Cruz")
    end

    it "takes only print or save" do
      %w[view printed made].each do |purpose|
        expect { record!(purpose) }.not_to change(AuditLog, :count)
        expect(response).to have_http_status(:unprocessable_entity)
      end
    end

    describe "when several people use one login through Clerk's Sign in as" do
      let(:first_person) { { "iss" => "https://dashboard.clerk.com", "sub" => "user_first", "sid" => "sess_a1", "token_sid" => "sess_t1" } }
      let(:second_person) { { "iss" => "https://dashboard.clerk.com", "sub" => "user_second", "sid" => "sess_a2", "token_sid" => "sess_t2" } }

      # The live claims, as authentication sets them for one request.
      def acting_as(claims)
        allow(Current).to receive(:clerk_sign_in_as).and_return(claims &&
          ClerkSignInAs.new(claims: claims, staff_id: nil, staff_name: nil, staff_organization_id: nil))
      end

      def opened_by(claims)
        acting_as(claims)
        log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: 900_001, metadata: { pay_period_id: pay_period.id })
      end

      it "takes a follow-up only from the person and the sign-in the file was sent to" do
        theirs = opened_by(first_person)
        expect(theirs.metadata["clerk_sign_in_as"]).to include(first_person)

        [ second_person, first_person.merge("token_sid" => "sess_t9", "sid" => "sess_a9"), nil ].each do |claims|
          acting_as(claims)
          expect { record!("print", id: theirs.id) }.not_to change(AuditLog, :count)
          expect(response).to have_http_status(:not_found)
        end

        acting_as(first_person)
        expect { record!("print", id: theirs.id) }.to change(AuditLog, :count).by(1)
        expect(AuditLog.order(:id).last.metadata["clerk_sign_in_as"]).to include(first_person)
      end

      it "refuses the login's own file to someone signed in as them, and a sign-in that can't be told apart" do
        acting_as(first_person)
        expect { record!("print") }.not_to change(AuditLog, :count)
        expect(response).to have_http_status(:not_found)

        nameless = { "iss" => "https://dashboard.clerk.com" }
        unknown = opened_by(nameless)
        expect { record!("print", id: unknown.id) }.not_to change(AuditLog, :count)
        expect(response).to have_http_status(:not_found)
      end

      it "refuses a file opened in a support view" do
        viewed = log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: 900_001,
          metadata: { pay_period_id: pay_period.id }, view_as_grant_id: 77)
        expect { record!("print", id: viewed.id) }.not_to change(AuditLog, :count)
        expect(response).to have_http_status(:not_found)
      end
    end

    it "refuses someone else's record, another client's record and anything that isn't a file" do
      theirs = create(:audit_log, user: coworker, organization: organization, company: company, action: "check_print_runs#pdf",
        record_type: "check_print_runs", record_id: 900_002)
      elsewhere = create(:audit_log, user: staff, organization: organization, company: other_company, action: "check_print_runs#pdf",
        record_type: "check_print_runs", record_id: 900_003)
      not_a_file = log!("pay_periods#commit", record_type: "pay_periods", record_id: pay_period.id)

      [ theirs.id, elsewhere.id, not_a_file.id, 0, nil ].each do |id|
        expect { record!("print", id: id) }.not_to change(AuditLog, :count)
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "only the pay run the file was drawn from" do
    def history_of(run)
      get "/api/v1/admin/pay_periods/#{run.id}/print_history"
      response.parsed_body.fetch("print_history")
    end

    def activity_ids(run) = RecordActivityQuery.new(record_type: "pay_periods", record_id: run.id, company_id: company.id).call.ids

    it "leaves a print behind when an unpaid vendor check moves to another run" do
      check = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Island Vendor", check_number: "5001")
      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: { purpose: "print",
        expected_check_number: check.check_number, expected_version: check.review_version }
      expect(response).to have_http_status(:ok), response.body
      printed = last_log("non_employee_checks#check_pdf")
      check.update!(pay_period: other_run)

      expect(history.dig("checks", "print", "id")).to eq(printed.id)
      expect(history_of(other_run)).to include("entries" => [], "checks" => nil, "unmatched_older_files" => false)
      expect(activity_ids(pay_period)).to include(printed.id)
      expect(activity_ids(other_run)).not_to include(printed.id)
    end

    it "keeps the payee the file showed after the payee is corrected" do
      check = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Island Vendor", check_number: "5001")
      params = { purpose: "view", expected_check_number: check.check_number, expected_version: check.review_version }
      %w[check_pdf voucher_pdf].each do |file|
        get "/api/v1/admin/non_employee_checks/#{check.id}/#{file}", params: params
        expect(response).to have_http_status(:ok), response.body
      end
      post "/api/v1/admin/print_history", params: { file_record: response.headers["X-File-Record"], purpose: "print" }, as: :json
      log!("non_employee_checks#check_pdf", record_type: "non_employee_checks", record_id: check.id,
        metadata: { pay_period_id: pay_period.id, non_employee_check_ids: [ check.id ], check_number: "5001" })
      check.update!(payable_to: "Island Vendor Corrected")

      expect(history.fetch("entries").pluck("file")).to eq(
        [ "Check #5001", "Payment voucher for Island Vendor", "Payment voucher for Island Vendor", "Check #5001 for Island Vendor" ])
    end

    it "leaves out an older vendor check file that names no run, and says so" do
      check = create(:non_employee_check, company: company, pay_period: pay_period, check_number: "5001")
      older = log!("non_employee_checks#check_pdf", record_type: "non_employee_checks", record_id: check.id)

      expect(history).to include("entries" => [], "checks" => nil, "unmatched_older_files" => true)
      expect(activity_ids(pay_period)).not_to include(older.id)
    end

    it "lists a file of several runs' checks on each run, with only that run's checks" do
      ours = Array.new(2) { |index| create(:non_employee_check, company: company, pay_period: pay_period, check_number: "500#{index}") }
      theirs = create(:non_employee_check, company: company, pay_period: other_run, check_number: "5005")
      third = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15),
        pay_date: Date.new(2026, 11, 19))
      reviewed = [ *ours, theirs ].map { |check| { id: check.id, check_number: check.check_number, version: check.review_version } }
      post "/api/v1/admin/non_employee_checks/batch_pdf?purpose=view", params: { ids: reviewed.pluck(:id), reviewed: reviewed }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect_no_pay_details(last_log("non_employee_checks#batch_pdf"))
      post "/api/v1/admin/print_history", params: { file_record: response.headers["X-File-Record"], purpose: "print" }, as: :json

      expect(history).to include("unmatched_older_files" => false, "checks" => hash_including(
        "print" => hash_including("file" => "Non-employee checks file (2 checks)")))
      expect(history_of(other_run).dig("checks", "print", "file")).to eq("Non-employee checks file (1 check)")
      expect(history_of(third)).to include("entries" => [], "unmatched_older_files" => false)

      files = AuditLog.where(action: "non_employee_checks#batch_pdf").order(:id)
      expect(files.size).to eq(2)
      [ pay_period, other_run ].each { |run| expect(activity_ids(run)).to include(*files.ids) }
      expect(activity_ids(third)).not_to include(*files.ids)
      expect(AuditLogPresenter.new(files.last).headline)
        .to eq("Dana Cruz opened the print window for a file of 3 non-employee checks (not all from one pay run)")
    end

    it "doesn't call a check that is in no pay run an unmatched file" do
      check = create(:non_employee_check, company: company, pay_period: nil, check_number: "5002")
      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: {
        expected_check_number: check.check_number, expected_version: check.review_version }

      expect(response).to have_http_status(:ok), response.body
      expect(history).to include("entries" => [], "unmatched_older_files" => false)
    end

    it "ignores an id in the request that the file wasn't drawn from" do
      get "/api/v1/admin/payroll_items/#{avery_item.id}/check", params: { id: nadine_item.id, purpose: "print" }

      expect(response).to have_http_status(:ok), response.body
      expect(last_log("checks#show")).to have_attributes(record_id: nil,
        metadata: hash_including("payroll_item_id" => avery_item.id, "pay_period_id" => pay_period.id))
    end

    %w[tax_summary_pdf installment_loans_pdf].each do |report|
      it "never puts #{report} on a run: it isn't drawn from one" do
        get "/api/v1/admin/reports/#{report}", params: { pay_period_id: pay_period.id, id: pay_period.id, year: 2026, quarter: 4, purpose: "print" }

        expect(response).to have_http_status(:ok), response.body
        log = last_log("reports##{report}")
        expect(log).to have_attributes(record_id: nil, subject_name: nil)
        expect(log.metadata).to include("purpose" => "print")
        expect(log.metadata.keys).not_to include("pay_period_id", "report_target_key")
        expect(history).to include("entries" => [], "unmatched_older_files" => false)
        expect(activity_ids(pay_period)).not_to include(log.id)
      end
    end

    it "leaves out an older report whose run can't be proven, and says so" do
      log!("reports#tax_summary_pdf", record_type: "reports", record_id: pay_period.id,
        metadata: { pay_period_id: pay_period.id, report_key: "tax_summary", access_type: "download" })

      expect(history).to include("entries" => [], "unmatched_older_files" => true)
      expect(history_of(other_run)).to include("unmatched_older_files" => false)
    end
  end

  describe "the latest checks and stubs" do
    it "never joins a save of one check number with a print of the next" do
      get "/api/v1/admin/payroll_items/#{avery_item.id}/check", params: { purpose: "save" }
      expect(response).to have_http_status(:ok), response.body
      before = avery_item.check_number
      avery_item.update_columns(check_number: "8802")
      get "/api/v1/admin/payroll_items/#{avery_item.id}/check", params: { purpose: "print" }
      expect(response).to have_http_status(:ok), response.body

      checks = history.fetch("checks")
      expect(checks).to include("saved" => nil)
      expect(checks.dig("print", "file")).to eq("Check #8802 for Avery Monroe")
      expect(history.fetch("entries").pluck("file")).to eq([ "Check #8802 for Avery Monroe", "Check ##{before} for Avery Monroe" ])
    end

    it "joins what was done with the same open copy" do
      opened = log!("checks#show", record_type: "checks", record_id: nil, created_at: 1.hour.ago,
        metadata: { pay_period_id: pay_period.id, payroll_item_id: avery_item.id, check_number: "8801", purpose: "view" })
      %w[save print].each { |purpose| post "/api/v1/admin/print_history", params: { file_record: opened.id, purpose: purpose }, as: :json }

      expect(history.fetch("checks")).to include("opened" => hash_including("id" => opened.id),
        "saved" => hash_including("file" => "Check #8801"), "print" => hash_including("file" => "Check #8801"))
    end

    it "still finds the checks file behind any number of newer reports and stubs" do
      run = print_run!
      saved = log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: run.id, created_at: 2.days.ago,
        metadata: { pay_period_id: pay_period.id, package_number: 1, check_count: 1, purpose: "save" })
      row = saved.attributes.except("id").merge("record_id" => nil, "created_at" => 1.hour.ago)
      with_audit_log_owner_escape_hatch do
        AuditLog.insert_all!(Array.new(1_001) do
          row.merge("action" => "reports#payroll_register_pdf", "record_type" => "reports",
            "metadata" => { pay_period_id: pay_period.id, pay_period_rendered: true, report_key: "payroll_register", purpose: "view" })
        end)
      end

      result = history

      expect(result.dig("checks", "saved")).to include("id" => saved.id, "file" => "Checks file #1 (1 check)")
      expect(result).to include("stubs" => nil, "more" => true)
      expect(result.fetch("entries").size).to eq(100)
    end
  end

  describe "the pay run's history" do
    it "lists what happened, newest first, without files from another run" do
      run = print_run!
      made = log!("check_print_runs#generated", record_type: "check_print_runs", record_id: run.id, created_at: 3.hours.ago,
        metadata: { pay_period_id: pay_period.id, package_number: 1, selected_count: 1 })
      saved = log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: run.id, created_at: 2.hours.ago,
        metadata: { pay_period_id: pay_period.id, package_number: 1, check_count: 1, purpose: "save" })
      printed = log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: run.id, created_at: 1.hour.ago,
        metadata: { pay_period_id: pay_period.id, package_number: 1, check_count: 1, purpose: "print" })
      log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: 900_009,
        metadata: { pay_period_id: other_run.id, package_number: 1, purpose: "print" })

      result = history

      expect(result.fetch("entries").pluck("id")).to eq([ printed.id, saved.id, made.id ])
      expect(result.fetch("entries").pluck("purpose")).to eq(%w[print save made])
      expect(result.dig("checks", "saved", "id")).to eq(saved.id)
      expect(result.dig("checks", "print", "id")).to eq(printed.id)
      expect(result).to include("stubs" => nil, "more" => false, "voided_run_file" => false)
    end

    it "says an older record was opened, and doesn't rule out a print" do
      log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: 900_001,
        metadata: { pay_period_id: pay_period.id, package_number: 1, access_type: "view" })

      result = history

      expect(result.fetch("entries").first).to include("purpose" => nil)
      expect(result.fetch("checks")).to include("saved" => nil, "print" => nil, "unsure" => true)
      expect(result.dig("checks", "opened")).to be_present
    end

    it "stays unsure about stubs when an older file couldn't be matched and a newer one was only viewed" do
      log!("pay_stubs#batch_pdf", record_type: "pay_stubs", record_id: nil, metadata: {})
      log!("pay_stubs#batch_pdf", record_type: "pay_stubs", record_id: nil,
        metadata: { pay_period_id: pay_period.id, payroll_item_ids: [ avery_item.id ], purpose: "view" })
      log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: print_run!.id,
        metadata: { pay_period_id: pay_period.id, purpose: "view" })

      result = history

      expect(result.fetch("stubs")).to include("print" => nil, "unsure" => true, "opened" => hash_including("purpose" => "view"))
      expect(result.fetch("checks")).to include("unsure" => false)
    end

    it "mentions older stub files that name no pay run" do
      log!("pay_stubs#batch_pdf", record_type: "pay_stubs", record_id: nil, metadata: {})

      expect(history).to include("entries" => [], "unmatched_older_files" => true)
    end

    it "says when the only checks file was made for the voided run" do
      voided = create(:pay_period, :committed, company: company, start_date: pay_period.start_date, end_date: pay_period.end_date,
        pay_date: pay_period.pay_date - 1)
      run = print_run!(period: voided)
      log!("check_print_runs#generated", record_type: "check_print_runs", record_id: run.id, metadata: { pay_period_id: voided.id })
      voided.update_columns(correction_status: "voided")

      expect(history).to include("entries" => [], "checks" => nil, "voided_run_file" => true)
    end

    it "marks a client's own download as theirs and leaves it out of the staff line" do
      client = create(:user, organization: organization, company: company, role: :client, name: "Casey Client")
      log!("client_pay_stubs#download", record_type: "payroll_items", record_id: avery_item.id, user: client,
        metadata: { pay_period_id: pay_period.id })

      result = history

      expect(result.fetch("entries").first).to include("by_client" => true, "who" => "Casey Client", "file" => "Pay stub for Avery Monroe")
      expect(result.fetch("stubs")).to be_nil
    end

    it "never returns pay amounts" do
      serve_saved_checks!
      get "/api/v1/admin/check_print_runs/#{print_run!.id}/pdf", params: { purpose: "print" }

      result = history
      expect(result.keys).to contain_exactly("entries", "more", "checks", "stubs", "unmatched_older_files", "voided_run_file")
      expect(result.fetch("entries")).to contain_exactly(result.dig("checks", "print"))
      expect(result.dig("checks", "print").keys).to contain_exactly("id", "at", "who", "by_client", "purpose", "group", "file")
      expect(result.dig("checks", "print", "file")).to eq("Checks file #1 (1 check)")
    end
  end

  describe "who can see it" do
    it "refuses a pay run of another client or another firm" do
      elsewhere = create(:pay_period, :committed, company: other_company)
      foreign = create(:pay_period, :committed, company: create(:company, organization: create(:organization)))

      [ elsewhere, foreign ].each do |period|
        get "/api/v1/admin/pay_periods/#{period.id}/print_history"
        expect(response).to have_http_status(:not_found)
      end
    end

    it "refuses staff working in a client they have no access to" do
      foreign = create(:company, organization: create(:organization))
      period = create(:pay_period, :committed, company: foreign)
      sign_in_as(staff, at: foreign)

      get "/api/v1/admin/pay_periods/#{period.id}/print_history"

      expect(response.status).to be_in([ 403, 404 ])
      expect(response.body).not_to include("print_history")
    end

    it "refuses a client login that can only look" do
      person = create(:user, organization: organization, company: company, role: :client, client_access_level: "viewer")
      sign_in_as(person)

      get history_url

      expect(response).to have_http_status(:forbidden)
    end

    %i[client employee portal_employee time_supervisor].each do |role|
      it "refuses a #{role.to_s.humanize.downcase}" do
        opened = log!("check_print_runs#pdf", record_type: "check_print_runs", record_id: 900_001,
          metadata: { pay_period_id: pay_period.id })
        person = create(:user, organization: organization, company: company, role: role)
        sign_in_as(person)

        get history_url
        expect(response).to have_http_status(:forbidden)

        post "/api/v1/admin/print_history", params: { file_record: opened.id, purpose: "print" }, as: :json
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  it "names only actions that exist" do
    actions = Rails.application.routes.routes.filter_map do |route|
      next unless route.defaults[:controller]

      # controller_path, as the activity log names it: "api/v1/form_500s" is Form500sController, "form500s".
      path = "#{route.defaults[:controller]}_controller".camelize.underscore.delete_suffix("_controller")
      "#{path.sub(%r{\Aapi/v1/(admin/)?}, '')}##{route.defaults[:action]}"
    end

    expect(PrintHistory::FILE_ACTIONS - actions).to be_empty
  end

  it "reads in plain words in the activity log" do
    { "print" => "opened the print window for", "save" => "saved", "view" => "opened", nil => "opened" }.each do |purpose, words|
      log = log!("pay_stubs#batch_pdf", record_type: "pay_stubs", record_id: nil,
        metadata: { pay_period_id: pay_period.id, people_count: 2, purpose: purpose }.compact)
      expect(AuditLogPresenter.new(log).headline).to eq("Dana Cruz #{words} pay stubs for 2 people")
    end
  end
end
