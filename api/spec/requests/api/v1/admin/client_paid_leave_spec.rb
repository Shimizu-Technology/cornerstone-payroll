# frozen_string_literal: true

require "rails_helper"

# A client's vacation or other paid time off, from the import review to the
# paycheck: staff type no hours, it lands in pto_hours at the person's regular
# rate, and nothing a later import does can add it twice or lose it.
RSpec.describe "A client's paid time off in the import review", type: :request do
  let!(:company) do
    create(:company, payroll_intake_source_types: [ "mosa_revel" ],
      payroll_intake_settings: { "mosa_revel" => { "required_sources" => [ "revel_hours" ] } })
  end
  let!(:staff) { create(:user, company: company, role: "admin") }
  # In the hours report: 40 regular and 2 overtime hours at $10.
  let!(:avery) { create(:employee, company: company, first_name: "Avery", last_name: "Example", pay_rate: 10) }
  # Never in the hours report.
  let!(:blair) { create(:employee, company: company, first_name: "Blair", last_name: "Sample", pay_rate: 20) }
  let!(:run) { create(:pay_period, company: company) }
  let!(:period) { PayrollSubmissionPeriod.create!(company: company, pay_period: run, source: "pay_period", start_date: run.start_date, end_date: run.end_date) }
  let(:client_user) { create(:user, company: company, role: "client") }
  let(:url) { "/api/v1/admin/pay_periods/#{run.id}" }
  let(:objects) { {} }
  let(:storage) do
    entries = objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data }
      store.define_singleton_method(:download_with_limit) { |key, max_bytes:| entries.fetch(key).tap { |bytes| raise "too big" if bytes.bytesize > max_bytes } }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end

  before do
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: run.pay_date.year)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    [ Api::V1::Admin::PayrollImportsController, Api::V1::Admin::PayrollItemsController, Api::V1::Admin::PayPeriodsController ].each do |controller|
      stub_portal_user(controller, staff, company)
    end
    allow(R2StorageService).to receive(:new).and_return(storage)
    CompanyWorkweek.create!(company: company, starts_on_weekday: run.start_date.wday, starts_at_minutes: 0,
      timezone: "Pacific/Guam", effective_on: run.start_date, source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: staff, confirmed_at: Time.current, notes: "Synthetic confirmed workweek")
  end

  def leave(person, hours, **extra)
    { "kind" => "paid_leave", "employee_id" => person.id, "hours" => hours.to_s }.merge(extra.stringify_keys)
  end

  def extra_hours(person, hours, job: nil, rate: nil)
    source = job ? { "employee_wage_rate_id" => job.id } : { "rate_source" => "regular" }
    { "kind" => "extra_hours", "employee_id" => person.id, "wage_rate" => (rate || job&.rate || person.pay_rate).to_s,
      "hours" => hours.to_s, "regular_hours" => hours.to_s, "overtime_hours" => "0" }.merge(source)
  end

  def revel(regular: 40, overtime: 2)
    File.binread(build_revel_pdf([ { name: "Example, Avery", regular_hours: regular, overtime_hours: overtime, regular_pay: 9999 } ],
      period_start: run.start_date, period_end: run.end_date))
  end

  def tips_workbook(person, tips: 0, loan: 0)
    template = PayrollImport::MosaSupplementalTemplate
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "START HERE") do |sheet|
      [ [ "Schema version", template::LEGACY_SCHEMA_VERSION ], [ "Company ID", company.id ], [ "Pay period start", run.start_date ],
        [ "Pay period end", run.end_date ], [ "Pay date", run.pay_date ], [ "Attestation", "Confirmed" ] ].each { |row| sheet.add_row(row) }
    end
    package.workbook.add_worksheet(name: template::EMPLOYEE_CHANGES_SHEET) do |sheet|
      sheet.add_row([ "Employee ID", "Employee" ])
      sheet.add_row([ person.id, person.full_name, nil, tips, 0, "NO", nil, loan ])
    end
    package.workbook.add_worksheet(name: template::DEDUCTIONS_LOANS_SHEET) { |sheet| sheet.add_row([ "Employee ID" ]) }
    package.to_stream.read
  end

  # One answer from the client. Every one after the first replaces the last.
  def client_sends(*changes, pdf: revel, workbook: nil)
    submission = period.submissions.create!(company: company, revision: period.submissions.maximum(:revision).to_i + 1, submitted_by: staff,
      submitted_at: Time.current, content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32),
      change_rows: changes, no_changes: changes.empty?)
    attach(submission, pdf, "revel_payroll", "revel.pdf", "application/pdf")
    attach(submission, workbook, "changes_workbook", "changes.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet") if workbook
    period.transition!("submit", actor: client_user, submission: submission)
    submission
  end

  def attach(submission, bytes, role, name, mime)
    key = "synthetic-portal/#{SecureRandom.uuid}/#{name}"
    objects[key] = bytes
    document = ClientDocument.create!(company: company, uploaded_by: staff, title: name, file_name: name, file_key: key,
      content_type: mime, file_size: bytes.bytesize, category: "payroll_source", visible_to_client: true,
      scan_status: ClientDocumentScanner.adapter.initial_status)
    submission.submission_documents.create!(company: company, client_document: document, role: role,
      position: submission.submission_documents.count, sha256: Digest::SHA256.hexdigest(bytes), file_name_snapshot: name, file_size_snapshot: bytes.bytesize)
  end

  def open_review(submission)
    last = PayrollIntakeSession.where(pay_period: run).order(:id).last
    options = last ? { supersedes_package_id: last.package_id, supersession_reason: "Client sent a correction" } : {}
    post "#{url}/preview_import", params: { submission_id: submission.id, **options }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def proposals(data)
    data.dig("client_change_prefill", "rows")
  end

  def answers(data, overrides = {})
    proposals(data).map do |row|
      input = { change_index: row["change_index"], preview_token: row["preview_token"] }
      input.merge!(regular_hours: row["hours"], overtime_hours: "0") if row["kind"] == "extra_hours"
      input.merge!(hours: row["hours"]) if row["kind"] == "paid_leave"
      input.merge(overrides.fetch(row["change_index"], {}))
    end
  end

  def apply_review(data, overrides: {}, remove: [], remove_extra: [], **options)
    post "#{url}/apply_import", params: { import_id: data.fetch("import_id"), rates_shown: data.fetch("rates_shown"), portal_source_id: data.dig("portal_source", "selection_id"),
      confirm_client_changes: true, reviewed_changes: answers(data, overrides), confirmed_paid_leave_removal_employee_ids: remove.map(&:id),
      confirmed_extra_hours_removal_employee_ids: remove_extra.map(&:id), **options }, as: :json
  end

  def import!(submission, **options)
    data = open_review(submission)
    apply_review(data, **options)
    expect(response).to have_http_status(:ok), response.body
    data
  end

  def paycheck(person)
    run.payroll_items.reload.find_by(employee: person)
  end

  def pay(person)
    item = paycheck(person)
    [ item.hours_worked, item.overtime_hours, item.pto_hours, item.gross_pay ].map(&:to_f)
  end

  def refused(message)
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.body).to include(message)
  end

  describe "what staff see" do
    it "proposes the person, the hours and the rate, and pays them as paid time off" do
      data = open_review(client_sends(leave(avery, 16)))
      expect(proposals(data)).to contain_exactly(include("kind" => "paid_leave", "employee_name" => avery.full_name, "hours" => "16",
        "in_files" => true, "wage_rate_chosen" => true, "wage_rate_options" => [ { "id" => nil, "label" => "Regular pay rate", "rate" => "10.0" } ]))
      expect(proposals(data).sole).not_to have_key("error")
      apply_review(data)
      expect(response).to have_http_status(:ok), response.body
      # 40 × $10 + 2 × $15 + 16 × $10. The 16 hours never make overtime.
      expect(pay(avery)).to eq([ 40, 2, 16, 590 ])
      expect(paycheck(avery).payroll_item_earnings.where(category: "pto").sole).to have_attributes(hours: 16, amount: 160)
      expect(response.parsed_body["client_change_decisions"]).to contain_exactly(include("kind" => "paid_leave", "decision" => "apply",
        "reviewed_value" => "16", "gross_pay_delta" => "160.00"))
    end

    it "can't be applied with a row left undecided" do
      data = open_review(client_sends(leave(avery, 16), leave(blair, 8)))
      post "#{url}/apply_import", params: { import_id: data["import_id"], rates_shown: data["rates_shown"], portal_source_id: data.dig("portal_source", "selection_id"),
        confirm_client_changes: true, reviewed_changes: answers(data).first(1) }, as: :json
      refused("Review every owner-pay, extra-hours and vacation change before applying.")
      expect(run.payroll_items).to be_empty
    end

    it "needs a reason to decline or to change the hours" do
      data = open_review(client_sends(leave(avery, 16)))
      apply_review(data, overrides: { 0 => { decision: "decline" } })
      refused("Enter a reason")
      apply_review(data, overrides: { 0 => { hours: "8" } })
      refused("Enter a reason")
      apply_review(data, overrides: { 0 => { hours: "0", reason: "None" } })
      refused("greater than zero")
      apply_review(data, overrides: { 0 => { hours: "8", reason: "One day only" } })
      expect(response).to have_http_status(:ok), response.body
      expect(pay(avery)).to eq([ 40, 2, 8, 510 ])
    end

    it "leaves the paycheck alone when declined with a reason" do
      import!(client_sends(leave(avery, 16), leave(blair, 8)), overrides: { 0 => { decision: "decline", reason: "Paid last time" }, 1 => { decision: "decline", reason: "Not due" } })
      expect(pay(avery)).to eq([ 40, 2, 0, 430 ])
      expect(paycheck(blair)).to be_nil
      expect(period.status_events.last.note).to include("Paid last time")
    end

    it "refuses a review opened before something about the hours changed" do
      data = open_review(client_sends(leave(avery, 16)))
      change_compensation!(avery, pay_rate: 12)
      apply_review(data)
      refused("Open the review again to see the new pay")
      expect(run.payroll_items).to be_empty
    end

    it "refuses more hours than one entry may hold" do
      apply_review(open_review(client_sends(leave(avery, 16))), overrides: { 0 => { hours: "1600", reason: "Typo" } })
      refused("between 0 and 1000")
      expect(run.payroll_items).to be_empty
    end
  end

  describe "who it can go to" do
    it "makes a paycheck for somebody who isn't in the hours report" do
      import!(client_sends(leave(blair, 16)))
      expect(pay(blair)).to eq([ 0, 0, 16, 320 ])
      expect(pay(avery)).to eq([ 40, 2, 0, 430 ])
    end

    it "pays worked hours and vacation together for somebody not in the report" do
      import!(client_sends(extra_hours(blair, 40), leave(blair, 16)))
      expect(pay(blair)).to eq([ 40, 0, 16, 1120 ])
    end

    it "pays vacation beside extra hours for somebody in the report" do
      import!(client_sends(leave(avery, 16), extra_hours(avery, 5)))
      expect(pay(avery)).to eq([ 45, 2, 16, 640 ])
    end

    it "works for somebody with only a workbook tip or loan" do
      import!(client_sends(leave(blair, 16), workbook: tips_workbook(blair, tips: 25, loan: 50)))
      expect(pay(blair)).to eq([ 0, 0, 16, 345 ])
      expect(paycheck(blair)).to have_attributes(loan_deduction: 50, reported_tips: 25)
    end

    it "adds several rows for one person into one total" do
      import!(client_sends(leave(avery, 8, note: "Vacation"), leave(avery, 4.5, note: "Sick day")))
      expect(pay(avery)).to eq([ 40, 2, 12.5, 555 ])
      import!(client_sends(leave(avery, 8), leave(avery, 4.5)), overrides: { 1 => { decision: "decline", reason: "Not due" } })
      expect(pay(avery)).to eq([ 40, 2, 8, 510 ])
    end

    it "adds nothing for salaried people and says who handles it" do
      salaried = create(:employee, company: company, first_name: "Sal", last_name: "Sample", employment_type: "salary", pay_rate: 52_000)
      data = open_review(client_sends(leave(salaried, 16)))
      expect(proposals(data).sole["error"]).to include("is paid a salary, so no hours are added for time off", "payroll worksheet")
      apply_review(data)
      refused("is paid a salary")
      apply_review(data, overrides: { 0 => { decision: "decline", reason: "Salary covers it" } })
      expect(response).to have_http_status(:ok), response.body
      expect(paycheck(salaried)).to be_nil
    end

    it "adds nothing for 1099 people, hourly or flat fee" do
      hourly = create(:employee, :contractor, company: company, first_name: "Hollis", last_name: "Sample", contractor_pay_type: "hourly")
      flat = create(:employee, :contractor, company: company, first_name: "Flynn", last_name: "Sample", contractor_pay_type: "flat_fee")
      data = open_review(client_sends(leave(hourly, 16), leave(flat, 16)))
      expect(proposals(data).pluck("error")).to all(include("is a 1099 contractor, so paid time off can’t be added"))
    end

    it "stops the import when the person's paycheck can't be made" do
      data = open_review(client_sends(leave(blair, 16)))
      allow(PayrollReadinessPolicy).to receive(:readiness_blocker_for).and_wrap_original do |original, **args|
        next original.call(**args) unless args[:employee].id == blair.id

        double(reason: "Tax form is missing.", missing_keys: [ "w4" ])
      end
      apply_review(data)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body.dig("details", "row_errors").sole["error"]).to include("paid time off can’t be added", "Tax form is missing.", "Don’t apply this change")
      expect(run.payroll_items).to be_empty
    end
  end

  describe "the rate" do
    let!(:host) { create(:employee_wage_rate, employee: blair, label: "Host", rate: 15, is_primary: true) }
    let!(:kitchen) { create(:employee_wage_rate, employee: blair, label: "Kitchen", rate: 18) }

    def last_worked(*jobs)
      earlier = create(:pay_period, :committed, company: company, start_date: Date.new(run.pay_date.year - 1, 12, 1),
        end_date: Date.new(run.pay_date.year - 1, 12, 14), pay_date: Date.new(run.pay_date.year - 1, 12, 19))
      create(:payroll_item, company: company, employee: blair, pay_period: earlier, hours_worked: 40, overtime_hours: 0,
        custom_columns_data: { "wage_rate_hours" => jobs.map { |job| { employee_wage_rate_id: job.id, label: job.label, rate: job.rate.to_f, regular_hours: 40.0 / jobs.size } } })
    end

    it "asks staff which job when setup and the last payroll disagree" do
      last_worked(kitchen)
      someone_elses = create(:employee_wage_rate, employee: avery, label: "Other", rate: 90)
      data = open_review(client_sends(leave(blair, 10)))
      row = proposals(data).sole
      expect(row).to include("wage_rate_chosen" => false, "wage_rate_options" => match_array([ include("label" => "Host"), include("label" => "Kitchen") ]))
      expect(row).not_to have_key("selected_wage_rate_id")
      apply_review(data)
      refused("Choose which job’s rate pays")
      apply_review(data, overrides: { 0 => { employee_wage_rate_id: someone_elses.id } })
      refused("Choose which job’s rate pays")
      apply_review(data, overrides: { 0 => { employee_wage_rate_id: kitchen.id } })
      expect(response).to have_http_status(:ok), response.body
      expect(pay(blair)).to eq([ 0, 0, 10, 180 ])
    end

    it "starts on the job both setup and the last payroll name" do
      last_worked(host)
      import!(client_sends(leave(blair, 10)))
      expect(pay(blair)).to eq([ 0, 0, 10, 150 ])
    end

    it "pays vacation at one job's rate without changing the worked job" do
      last_worked(kitchen)
      import!(client_sends(extra_hours(blair, 20, job: kitchen), leave(blair, 10)), overrides: { 1 => { employee_wage_rate_id: host.id } })
      expect(pay(blair)).to eq([ 20, 0, 10, 510 ])
      expect(paycheck(blair).wage_rate_hours).to contain_exactly(
        include("label" => "Kitchen", "regular_hours" => 20.0, "pto_hours" => 0.0), include("label" => "Host", "regular_hours" => 0.0, "pto_hours" => 10.0))
      # The next answer drops the vacation: the worked job is as it was.
      import!(client_sends(extra_hours(blair, 20, job: kitchen)), remove: [ blair ])
      expect(pay(blair)).to eq([ 20, 0, 0, 360 ])
      expect(paycheck(blair).wage_rate_hours).to contain_exactly(include("label" => "Kitchen", "regular_hours" => 20.0, "pto_hours" => 0.0))
    end

    it "uses the only work job when the other one is for vacation" do
      change_wage_rate!(kitchen, active: false)
      create(:employee_wage_rate, employee: blair, label: "Vacation", rate: 12)
      import!(client_sends(leave(blair, 10)))
      expect(pay(blair)).to eq([ 0, 0, 10, 150 ])
    end

    it "refuses when worked hours are paid at a rate no job has" do
      create(:employee_wage_rate, employee: avery, label: "Service", rate: 13, is_primary: true)
      data = open_review(client_sends(leave(avery, 16)))
      expect(proposals(data).sole["error"]).to include("worked hours are paid at $10.00", "isn’t the rate of any of their jobs")
    end
  end

  describe "importing again" do
    it "doesn't add the hours twice when the client sends corrected hours" do
      import!(client_sends(leave(avery, 16), leave(blair, 16)))
      import!(client_sends(leave(avery, 16), leave(blair, 16), pdf: revel(regular: 38, overtime: 0)))
      expect(pay(avery)).to eq([ 38, 0, 16, 540 ])
      expect(pay(blair)).to eq([ 0, 0, 16, 320 ])
    end

    it "replaces the hours when the client changes them" do
      import!(client_sends(leave(avery, 16), leave(blair, 16), extra_hours(blair, 40)))
      data = import!(client_sends(leave(avery, 8), leave(blair, 24), extra_hours(blair, 30)))
      expect(proposals(data).first).to include("previous_value" => "16")
      expect(pay(avery)).to eq([ 40, 2, 8, 510 ])
      expect(pay(blair)).to eq([ 30, 0, 24, 1080 ])
    end

    it "names each person whose earlier hours come off, and puts the paycheck back as it was" do
      import!(client_sends(leave(avery, 16), leave(blair, 16), extra_hours(blair, 40)))
      data = open_review(client_sends(extra_hours(blair, 40)))
      expect(data.dig("client_change_prefill", "earlier_paid_leave")).to contain_exactly(
        { "employee_id" => avery.id, "employee_name" => avery.full_name, "hours" => "16" },
        { "employee_id" => blair.id, "employee_name" => blair.full_name, "hours" => "16" })
      apply_review(data, remove: [ avery ])
      refused("Confirm that you want to remove earlier paid time off for #{blair.full_name}")
      expect(pay(blair)).to eq([ 40, 0, 16, 1120 ])
      apply_review(data, remove: [ avery, blair ])
      expect(response).to have_http_status(:ok), response.body
      expect(pay(avery)).to eq([ 40, 2, 0, 430 ])
      expect(pay(blair)).to eq([ 40, 0, 0, 800 ])
      expect(PayrollIntake::ClientPaidLeave.record(paycheck(blair))).to eq("sent" => "0.0")
    end

    it "takes earlier hours off when the next answer's hours are declined" do
      import!(client_sends(leave(avery, 16), leave(blair, 16)))
      data = open_review(client_sends(leave(avery, 24), leave(blair, 24)))
      decline = [ 0, 1 ].index_with { { decision: "decline", reason: "Balance used up" } }
      apply_review(data, overrides: decline)
      refused("Confirm that you want to remove earlier paid time off")
      apply_review(data, overrides: decline, remove: [ avery, blair ])
      expect(response).to have_http_status(:ok), response.body
      expect(pay(avery)).to eq([ 40, 2, 0, 430 ])
      expect(pay(blair)).to eq([ 0, 0, 0, 0 ])
    end

    it "keeps the vacation when only the extra hours come off" do
      import!(client_sends(leave(blair, 16), extra_hours(blair, 40)))
      import!(client_sends(leave(blair, 16)), remove_extra: [ blair ])
      expect(pay(blair)).to eq([ 0, 0, 16, 320 ])
    end

    it "adds worked hours to a paycheck that only had vacation" do
      import!(client_sends(leave(blair, 16)))
      data = open_review(client_sends(leave(blair, 16), extra_hours(blair, 30)))
      expect(proposals(data).pluck("error").compact).to eq([])
      apply_review(data)
      expect(response).to have_http_status(:ok), response.body
      expect(pay(blair)).to eq([ 30, 0, 16, 920 ])
    end

    it "keeps tips, a bonus and worked hours staff typed when only the vacation changes" do
      import!(client_sends(leave(blair, 16)))
      patch "#{url}/payroll_items/#{paycheck(blair).id}", params: { payroll_item: { reported_tips: 30, bonus: 100, hours_worked: 12 }, auto_calculate: true }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pay(blair)).to eq([ 12, 0, 16, 690 ])
      import!(client_sends(leave(blair, 8)))
      expect(pay(blair)).to eq([ 12, 0, 8, 530 ])
      expect(paycheck(blair)).to have_attributes(reported_tips: 30, bonus: 100)
    end

    it "keeps approved vacation when staff import files of their own afterwards" do
      import!(client_sends(leave(avery, 16)))
      service = PayrollImport::ImportService.new(run, actor: staff)
      rows = service.preview(pdf_records: [ { employee_name: "Example, Avery", regular_hours: 30.0, overtime_hours: 0.0, total_hours: 30.0 } ], excel_records: []).fetch(:matched)
      expect(service.apply!(matched: rows)[:errors]).to eq([])
      expect(pay(avery)).to eq([ 30, 0, 16, 460 ])
    end
  end

  describe "hours staff typed" do
    it "never replaces them" do
      import!(client_sends)
      patch "#{url}/payroll_items/#{paycheck(avery).id}", params: { payroll_item: { pto_hours: 8 }, auto_calculate: true }, as: :json
      expect(response).to have_http_status(:ok), response.body
      data = open_review(client_sends(leave(avery, 16)))
      expect(proposals(data).sole["error"]).to include("already has 8 hours of paid time off")
      apply_review(data)
      refused("already has 8 hours of paid time off")
      apply_review(data, overrides: { 0 => { decision: "decline", reason: "Already entered" } })
      expect(response).to have_http_status(:ok), response.body
      expect(pay(avery)).to eq([ 40, 2, 8, 510 ])
    end

    it "treats approved hours staff changed as staff's own" do
      import!(client_sends(leave(avery, 16)))
      item = paycheck(avery)
      [ 10, 16 ].each do |hours|
        patch "#{url}/payroll_items/#{item.id}", params: { payroll_item: { pto_hours: hours }, auto_calculate: true }, as: :json
        expect(response).to have_http_status(:ok), response.body
      end
      data = open_review(client_sends(leave(avery, 24)))
      expect(data.dig("client_change_prefill", "earlier_paid_leave")).to eq([])
      expect(proposals(data).sole["error"]).to include("already has 16 hours of paid time off")
    end

    it "still replaces the client's hours after staff change something else" do
      import!(client_sends(extra_hours(blair, 40), leave(blair, 16)))
      patch "#{url}/payroll_items/#{paycheck(blair).id}", params: { payroll_item: { holiday_hours: 8 }, auto_calculate: true }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pay(blair)).to eq([ 40, 0, 16, 1280 ])
      item = paycheck(blair)
      expect(item.custom_columns_data.dig("client_change_evidence", "applied_hours")).not_to have_key("pto_hours")
    end

    it "leaves typed hours alone in an import with no client changes" do
      service = PayrollImport::ImportService.new(run, actor: staff)
      rows = -> { service.preview(pdf_records: [ { employee_name: "Example, Avery", regular_hours: 40.0, overtime_hours: 0.0, total_hours: 40.0 } ], excel_records: []).fetch(:matched) }
      service.apply!(matched: rows.call)
      paycheck(avery).tap { |item| item.pto_hours = 8 }.calculate!
      service.apply!(matched: rows.call)
      expect(pay(avery)).to eq([ 40, 0, 8, 480 ])
      expect(PayrollIntake::ClientPaidLeave.record(paycheck(avery))).to eq("owner" => "staff")
    end
  end

  describe "after the import" do
    it "keeps the hours through Recalculate, and a later answer still replaces them" do
      import!(client_sends(leave(avery, 16), leave(blair, 16), extra_hours(blair, 40)))
      post "#{url}/run_payroll", params: { employee_ids: [ avery.id, blair.id ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pay(avery)).to eq([ 40, 2, 16, 590 ])
      expect(pay(blair)).to eq([ 40, 0, 16, 1120 ])
      import!(client_sends(leave(avery, 8), leave(blair, 8), extra_hours(blair, 40)))
      expect(pay(avery)).to eq([ 40, 2, 8, 510 ])
      expect(pay(blair)).to eq([ 40, 0, 8, 960 ])
    end

    it "copies the hours once when the payroll is voided and corrected" do
      import!(client_sends(leave(avery, 16), leave(blair, 16)))
      patch "#{url}/payroll_items/#{paycheck(blair).id}", params: { payroll_item: { pto_hours: 10 }, auto_calculate: true }, as: :json
      expect(response).to have_http_status(:ok), response.body
      records = [ avery, blair ].to_h { |person| [ person.id, PayrollIntake::ClientPaidLeave.record(paycheck(person)) ] }
      expect(records[blair.id]).to eq("owner" => "staff", "sent" => "16.0")
      run.reload.update!(status: "approved", approved_by_id: staff.id)
      run.update!(status: "committed", committed_at: Time.current)
      why = { actor: staff, reason: "Synthetic correction" }
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: run, **why)
      PayPeriodCorrectionService.create_correction_run!(source_pay_period: run.reload, **why)
      items = PayPeriod.where(company: company).where.not(id: run.id).sole.payroll_items
      expect(items.to_h { |item| [ item.employee_id, item.pto_hours.to_f ] }).to eq(avery.id => 16.0, blair.id => 10.0)
      expect(items.to_h { |item| [ item.employee_id, PayrollIntake::ClientPaidLeave.record(item) ] }).to eq(records)
    end
  end

  # The client's extra hours come off exactly as they went on, whatever paid
  # time off staff put beside them.
  describe "earlier extra hours beside staff's paid time off" do
    let!(:avery) { create(:employee, company: company, first_name: "Avery", last_name: "Example", pay_rate: 20) }

    def edit_pto!(hours, rows: nil)
      patch "#{url}/payroll_items/#{paycheck(avery).id}", params: { payroll_item: rows ? { wage_rate_hours: rows } : { pto_hours: hours }, auto_calculate: true }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end

    # The payroll worksheet's Calculate Payroll.
    def worksheet!(**hours)
      send_it = ->(**more) { post "#{url}/run_payroll", params: { employee_ids: [ avery.id ], hours: { avery.id.to_s => { regular: 40, overtime: 0, holiday: 0, **hours } }, **more }, as: :json }
      send_it.call
      token = response.parsed_body.dig("hours_source_conflict", "token")
      send_it.call(hours_source_choices: { avery.id.to_s => { token: token, choice: "replace" } }) if token
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors")).to eq([])
    end

    # 38 hours in the file, 4 of paid time off typed, then 2 more from the client.
    def add_extra_hours!(job: nil, rows: nil)
      choose = job ? { wage_rate_choices: { avery.id.to_s => job.id } } : {}
      import!(client_sends(pdf: revel(regular: 38, overtime: 0)), **choose)
      edit_pto!(4, rows: rows)
      import!(client_sends(extra_hours(avery, 2, job: job), pdf: revel(regular: 38, overtime: 0)), **choose)
    end

    # The next file has only Blair, and the client's extra hours are gone.
    def withdraw!
      only_blair = File.binread(build_revel_pdf([ { name: "Sample, Blair", regular_hours: 10, overtime_hours: 0, regular_pay: 9999 } ],
        period_start: run.start_date, period_end: run.end_date))
      apply_review(open_review(client_sends(pdf: only_blair)), remove_extra: [ avery ])
    end

    def withdrawn!(expected)
      withdraw!
      expect(response).to have_http_status(:ok), response.body
      expect(pay(avery)).to eq(expected)
      expect(PayrollIntake::ClientPaidLeave.owner(paycheck(avery))).to eq("staff")
    end

    it "takes them off and keeps the paid time off" do
      add_extra_hours!
      expect(pay(avery)).to eq([ 40, 0, 4, 880 ])
      withdrawn!([ 38, 0, 4, 840 ])
    end

    # Records from before this release hold the 4 hours too.
    { 4 => [ 38, 0, 4, 840 ], 6 => [ 38, 0, 6, 880 ] }.each do |pto, expected|
      it "does the same when the saved record of them still holds the paid time off, now #{pto} hours" do
        add_extra_hours!
        item = paycheck(avery)
        evidence = item.custom_columns_data["client_change_evidence"]
        expect(evidence.to_json).not_to match(/"pto_hours":"?[1-9]/)
        older = evidence.merge("applied_hours" => evidence["applied_hours"].merge("pto_hours" => "4.0"),
          "applied_allocations" => evidence["applied_allocations"].map { |entry| entry.merge("pto_hours" => 4.0) })
        item.update_columns(custom_columns_data: item.custom_columns_data.merge("client_change_evidence" => older))
        worksheet!(pto: pto) unless pto == 4
        withdrawn!(expected)
      end
    end

    it "keeps the paid time off on its own job, at that job's rate" do
      floor = create(:employee_wage_rate, employee: avery, label: "Floor", rate: 20, is_primary: true)
      cook = create(:employee_wage_rate, employee: avery, label: "Cook", rate: 25)
      row = ->(rate, **hours) { { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate.to_f, regular_hours: 0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: rate.is_primary, active: true, **hours } }
      add_extra_hours!(job: floor, rows: [ row.call(floor, regular_hours: 38), row.call(cook, pto_hours: 4) ])
      expect(pay(avery)).to eq([ 40, 0, 4, 900 ])
      withdrawn!([ 38, 0, 4, 860 ])
      expect(paycheck(avery).wage_rate_hours.to_h { |entry| [ entry["label"], entry.values_at("regular_hours", "pto_hours") ] }).to eq("Floor" => [ 38.0, 0.0 ], "Cook" => [ 0.0, 4.0 ])
    end

    it "keeps a raise on the job that only has paid time off" do
      blair = create(:employee, company: company, first_name: "Blair", last_name: "Sample", pay_rate: 25)
      cook = create(:employee_wage_rate, employee: blair, label: "Cook", rate: 25, is_primary: true)
      cashier = create(:employee_wage_rate, employee: blair, label: "Cashier", rate: 20)
      row = ->(rate, **hours) { { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate.to_f, regular_hours: 0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, is_primary: rate.is_primary, active: true, **hours } }
      typed = { regular: 38, overtime: 0, holiday: 0, pto: 4, wage_rates: [ row.call(cook, regular_hours: 38), row.call(cashier, pto_hours: 4) ] }
      post "#{url}/run_payroll", params: { employee_ids: [ blair.id ], hours: { blair.id.to_s => typed } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      import!(client_sends(extra_hours(blair, 2, job: cook), workbook: tips_workbook(blair, loan: 1)), force_overwrite: true, overwrite_employee_ids: [ blair.id ])
      expect(pay(blair)).to eq([ 40, 0, 4, 1080 ])

      EmployeeCompensationChangeService.new(employee: blair, actor: staff, source: "spec", effective_on: run.start_date,
        wage_rates: [ { id: cook.id, label: "Cook", rate: 25, is_primary: true, active: true }, { id: cashier.id, label: "Cashier", rate: 22, is_primary: false, active: true } ]).call!
      post "#{url}/run_payroll", params: { employee_ids: [ blair.id ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(pay(blair)).to eq([ 40, 0, 4, 1088 ])

      apply_review(open_review(client_sends(workbook: tips_workbook(blair, loan: 1))), remove_extra: [ blair ],
        force_overwrite: true, overwrite_employee_ids: [ blair.id ])
      expect(response).to have_http_status(:ok), response.body
      expect(pay(blair)).to eq([ 38, 0, 4, 1038 ])
    end

    { "Edit paycheck" => :edit_pto!, "the payroll worksheet" => :worksheet! }.each do |place, change|
      it "keeps the new amount when staff change the paid time off in between, from #{place}" do
        add_extra_hours!
        change == :edit_pto! ? edit_pto!(6) : worksheet!(pto: 6)
        expect(pay(avery)).to eq([ 40, 0, 6, 920 ])
        withdrawn!([ 38, 0, 6, 880 ])
      end
    end

    it "still refuses once staff changed the worked hours" do
      add_extra_hours!
      worksheet!(regular: 41, pto: 4)
      expect(pay(avery)).to eq([ 41, 0, 4, 900 ])
      withdraw!
      refused("Saved hours changed after the client's hours were imported")
      expect(pay(avery)).to eq([ 41, 0, 4, 900 ])
    end
  end

  it "refuses an answer the client withdrew while staff were reviewing it, and records only what staff then reviewed" do
    import!(client_sends(leave(avery, 4)))
    reviewed = open_review(client_sends(leave(avery, 8)))
    withdrawn = client_sends
    apply_review(reviewed)
    refused("A newer portal revision arrived. Reopen the submission in import review before applying.")
    expect(pay(avery)).to eq([ 40, 2, 4, 470 ])
    expect(PayrollIntake::ClientPaidLeave.sent(paycheck(avery))).to eq(4)
    import!(withdrawn, remove: [ avery ])
    expect(pay(avery)).to eq([ 40, 2, 0, 430 ])
    expect(PayrollIntake::ClientPaidLeave.record(paycheck(avery))).to eq("sent" => "0.0")
  end

  # Everything here was reproduced as wrong pay before it was fixed.
  describe "a paycheck somebody changed" do
    # choice: which hours to use when another source put the saved ones there.
    def edit!(person, status: :ok, confirm: nil, choice: nil, **attributes)
      send = ->(**more) do
        patch "#{url}/payroll_items/#{paycheck(person).id}", params: { payroll_item: attributes, auto_calculate: true,
          **(confirm ? { high_hours_confirmations: { person.id.to_s => confirm } } : {}), **more }, as: :json
      end
      send.call
      if choice
        expect(response).to have_http_status(:conflict), response.body
        send.call(hours_source_choices: { person.id.to_s => { token: response.parsed_body.dig("hours_source_conflict", "token"), choice: choice } })
      end
      expect(response).to have_http_status(status), response.body
    end

    def job(rate, **hours)
      { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate.to_f, regular_hours: 0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0,
        is_primary: rate.is_primary, active: true }.merge(hours)
    end

    def gross(person)
      paycheck(person).gross_pay.to_f
    end

    # A timecard with five hours of work, replacing hours from anywhere else.
    def apply_timecard(person = blair, choice: "replace", **options)
      stub_portal_user(Api::V1::Admin::TimecardsController, staff, company)
      timecard = Timecard.create!(company: company, pay_period: run, employee_name: person.full_name, ocr_status: "reviewed", reviewed_by_name: "Staff",
        reviewed_at: Time.current, period_start: run.start_date, period_end: run.end_date)
      PunchEntry.create!(timecard: timecard, card_day: 1, date: run.start_date, clock_in: "08:00", clock_out: "13:00", confidence: 0.95,
        review_state: "approved", reviewed_by_name: "Staff")
      send_it = ->(**more) { post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll", params: { pay_period_id: run.id, employee_id: person.id, **options, **more }, as: :json }
      send_it.call
      return unless response.status == 409 && (token = response.parsed_body.dig("hours_source_conflict", "token"))

      send_it.call(hours_source_choices: { person.id.to_s => { token: token, choice: choice } })
    end

    # Hours typed in the worksheet for somebody the files don't have.
    def type_hours!(person, *jobs)
      total = ->(field) { jobs.sum { |entry| entry[field] } }
      post "#{url}/run_payroll", params: { employee_ids: [ person.id ], hours: { person.id.to_s => {
        regular: total.call(:regular_hours), overtime: total.call(:overtime_hours), holiday: total.call(:holiday_hours), wage_rates: jobs } } }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end

    def recalculate!(*people)
      post "#{url}/run_payroll", params: { employee_ids: people.map(&:id) }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end

    def error_for(data)
      proposals(data).sole["error"]
    end

    describe "with hours on a job kept for time off" do
      let!(:server) { create(:employee_wage_rate, employee: blair, label: "Server", rate: 20, is_primary: true) }
      let!(:vacation) { create(:employee_wage_rate, employee: blair, label: "Vacation", rate: 20) }

      %i[regular_hours overtime_hours holiday_hours].each do |field|
        it "refuses the client's hours beside #{field.to_s.humanize(capitalize: false)} there" do
          import!(client_sends)
          type_hours!(blair, job(server, regular_hours: 40), job(vacation, field => 8))
          before = gross(blair)
          expect(before).to eq(field == :overtime_hours ? 1040 : 960)
          data = open_review(client_sends(leave(blair, 8)))
          expect(error_for(data)).to include("already has 8 hours of paid time off", "(8 hours on the Vacation job)", "set those hours to 0")
          apply_review(data)
          refused("8 hours on the Vacation job")
          expect(gross(blair)).to eq(before)
        end
      end

      it "pays them once after staff set the job's hours to 0" do
        import!(client_sends(leave(avery, 1), leave(blair, 1)))
        edit!(blair, pto_hours: 0, wage_rate_hours: [ job(vacation, regular_hours: 8) ])
        expect(gross(blair)).to eq(160)
        submission = client_sends(leave(avery, 1), leave(blair, 8))
        data = open_review(submission)
        expect(proposals(data).last["error"]).to include("8 hours on the Vacation job")
        edit!(blair, wage_rate_hours: [ job(server, regular_hours: 10), job(vacation) ])
        data = open_review(submission)
        expect(proposals(data).last).not_to have_key("error")
        apply_review(data)
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 10, 0, 8, 360 ])
      end

      it "refuses hours typed after the review was opened" do
        import!(client_sends(extra_hours(blair, 10, job: server)))
        edit!(blair, wage_rate_hours: [ job(server, regular_hours: 10), job(vacation) ])
        data = open_review(client_sends(extra_hours(blair, 10, job: server), leave(blair, 8)))
        edit!(blair, wage_rate_hours: [ job(server, regular_hours: 10), job(vacation, regular_hours: 8) ])
        apply_review(data)
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(gross(blair)).to eq(360)
      end

      it "refuses the client's own extra hours there beside their paid time off" do
        data = open_review(client_sends(extra_hours(blair, 8, job: vacation), leave(blair, 8)))
        apply_review(data)
        refused("The client sent 8 hours on the Vacation job and also paid time off for #{blair.full_name}")
        expect(run.payroll_items).to be_empty
        apply_review(data, overrides: { 0 => { decision: "decline", reason: "Same day" } })
        expect(response).to have_http_status(:ok), response.body
        expect(gross(blair)).to eq(160)
      end

      it "replaces the client's own earlier extra hours there without asking staff for anything" do
        import!(client_sends(extra_hours(blair, 8, job: vacation)))
        data = open_review(client_sends(leave(blair, 8)))
        expect(error_for(data)).to be_nil
        apply_review(data, remove_extra: [ blair ])
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 0, 0, 8, 160 ])
      end

      it "asks before staff add hours there beside the client's" do
        import!(client_sends(leave(blair, 8)))
        typed = [ job(server, pto_hours: 8), job(vacation, regular_hours: 8) ]
        patch "#{url}/payroll_items/#{paycheck(blair).id}", params: { payroll_item: { wage_rate_hours: typed }, auto_calculate: true }, as: :json
        refused("already has 8 hours of paid time off from the client. 8 hours on the Vacation job would be paid too.")
        expect(gross(blair)).to eq(160)
        post "#{url}/run_payroll", params: { employee_ids: [ blair.id ], hours: { blair.id.to_s => { regular: 8, overtime: 0, wage_rates: typed } } }, as: :json
        expect(response.body).to include("8 hours on the Vacation job would be paid too")
        expect(gross(blair)).to eq(160)
        # Confirming only the worked hours isn't an answer to this question.
        worked = { regular: "8", overtime: "0", holiday: "0", wage_rates: typed }
        edit!(blair, status: :unprocessable_entity, wage_rate_hours: typed, confirm: worked)
        expect(response.parsed_body.dig("high_hours_question", "hours", "time_off")).to eq("8.0")
        post "#{url}/run_payroll", params: { employee_ids: [ blair.id ], hours: { blair.id.to_s => { regular: 8, overtime: 0, wage_rates: typed } },
          high_hours_confirmations: { blair.id.to_s => worked } }, as: :json
        expect(response.body).to include("8 hours on the Vacation job would be paid too")
        expect(gross(blair)).to eq(160)
        # Holiday pay on a Holiday job can be owed as well, so staff may say yes.
        edit!(blair, wage_rate_hours: typed, confirm: worked.merge(time_off: "8"))
        expect(gross(blair)).to eq(320)
        # Saving the same hours again doesn't ask again.
        edit!(blair, wage_rate_hours: typed)
        recalculate!(blair)
        expect(gross(blair)).to eq(320)
        # A new client answer never adds to them.
        expect(error_for(open_review(client_sends(leave(blair, 12))))).to include("8 hours on the Vacation job")
      end

      it "asks about hours saved under a time-off job's name only" do
        import!(client_sends(leave(blair, 8)))
        named = { "label" => "Holiday", "rate" => 20.0, "regular_hours" => 0.0, "overtime_hours" => 0.0, "holiday_hours" => 0.0, "pto_hours" => 0.0, "is_primary" => false, "active" => false }
        item = paycheck(blair)
        item.update_columns(custom_columns_data: item.custom_columns_data.merge("wage_rate_hours" => [ job(server, pto_hours: 8), named ]))
        expect(PayrollIntake::TimeOffJobs.for_worksheet(item)[:jobs]).to eq([ { employee_wage_rate_id: vacation.id, label: "Vacation" }, { employee_wage_rate_id: nil, label: "Holiday" } ])
        typed = [ job(server, pto_hours: 8), named.merge("holiday_hours" => 4) ]
        sent = { employee_ids: [ blair.id ], hours: { blair.id.to_s => { regular: 0, overtime: 0, wage_rates: typed } } }
        post "#{url}/run_payroll", params: sent, as: :json
        expect(response.body).to include("4 hours on the Holiday job would be paid too")
        post "#{url}/run_payroll", params: { **sent, high_hours_confirmations: { blair.id.to_s => { regular: 0, overtime: 0, wage_rates: typed, time_off: 8 } } }, as: :json
        expect(gross(blair)).to eq(240)
      end

      it "doesn't ask about more hours on a work job" do
        import!(client_sends(leave(blair, 8)))
        edit!(blair, wage_rate_hours: [ job(server, regular_hours: 30, pto_hours: 8) ])
        expect(pay(blair)).to eq([ 30, 0, 8, 760 ])
      end

      it "refuses the report's hours on that job, and pays once on a work job" do
        floor = create(:employee_wage_rate, employee: avery, label: "Floor", rate: 10, is_primary: true)
        off = create(:employee_wage_rate, employee: avery, label: "Vacation", rate: 10)
        data = open_review(client_sends(leave(avery, 16)))
        apply_review(data, wage_rate_choices: { avery.id.to_s => off.id })
        refused("(42 hours on the Vacation job)")
        expect(run.payroll_items).to be_empty
        apply_review(data, wage_rate_choices: { avery.id.to_s => floor.id })
        expect(response).to have_http_status(:ok), response.body
        expect(pay(avery)).to eq([ 40, 2, 16, 590 ])
      end

      it "refuses hours an earlier import put on that job, unless the report replaces them" do
        create(:employee_wage_rate, employee: avery, label: "Floor", rate: 10, is_primary: true)
        off = create(:employee_wage_rate, employee: avery, label: "Vacation", rate: 10)
        import!(client_sends, wage_rate_choices: { avery.id.to_s => off.id })
        expect(gross(avery)).to eq(430)
        import!(client_sends(leave(avery, 16)))
        expect(pay(avery)).to eq([ 40, 2, 16, 590 ])
      end
    end

    it "never adds paid time off for somebody whose only job is for time off, and still pays their other hours once" do
      vacation = create(:employee_wage_rate, employee: blair, label: "Vacation", rate: 20, is_primary: true)
      data = open_review(client_sends(extra_hours(blair, 8, job: vacation), leave(blair, 8)))
      expect(proposals(data).last["error"]).to include("only has jobs for time off (Vacation)", "Don’t apply this change", "payroll worksheet")
      apply_review(data)
      refused("only has jobs for time off")
      expect(run.payroll_items).to be_empty
      apply_review(data, overrides: { 1 => { decision: "decline", reason: "Same day" } })
      expect(response).to have_http_status(:ok), response.body
      expect(gross(blair)).to eq(160)
    end

    describe "in more than one entry" do
      let!(:server) { create(:employee_wage_rate, employee: blair, label: "Server", rate: 20.01, is_primary: true) }
      let!(:cook) { create(:employee_wage_rate, employee: blair, label: "Cook", rate: 20.01) }

      it "goes on one job as one total, for exactly the pay the review showed" do
        data = open_review(client_sends(leave(blair, 0.5), leave(blair, 0.5)))
        apply_review(data, overrides: { 0 => { employee_wage_rate_id: server.id }, 1 => { employee_wage_rate_id: cook.id } })
        refused("Choose the same job for all of #{blair.full_name}’s paid time off.")
        expect(run.payroll_items).to be_empty
        apply_review(data, overrides: { 0 => { employee_wage_rate_id: server.id }, 1 => { employee_wage_rate_id: server.id } })
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 0, 0, 1, 20.01 ])
        expect(response.parsed_body["client_change_decisions"].sum { |row| row["gross_pay_delta"].to_d }).to eq(20.01.to_d)
      end

      it "counts as applied only when the saved check pays the approved cents" do
        import!(client_sends(leave(blair, 1)))
        approved = paycheck(blair).custom_columns_data.dig("paid_time_off", "entries").sole.symbolize_keys
        expect(approved[:amount]).to eq("20.01")
        expect(PayrollIntake::ClientPaidLeave.paid?(paycheck(blair), approved)).to be(true)
        paycheck(blair).payroll_item_earnings.find_by!(category: "pto").update_columns(amount: 20)
        expect(PayrollIntake::ClientPaidLeave.paid?(paycheck(blair), approved)).to be(false)
      end
    end

    it "leaves a required hours entry open until worked hours are in, and keeps the time off when they are" do
      server = create(:employee_wage_rate, employee: blair, label: "Server", rate: 20, is_primary: true)
      PayrollStandingChange.create!(company: company, employee: blair, employee_wage_rate: server, kind: "extra_hours", label: "Worked hours", required: true)
      entry = -> { PayrollExpectedEntries.new(run.reload).payload[:fields].sole }
      import!(client_sends(leave(blair, 8)))
      expect(gross(blair)).to eq(160)
      expect(entry.call).to include(status: "missing", value: "0.0")
      type_hours!(blair, job(server, regular_hours: 10, pto_hours: 8))
      expect(pay(blair)).to eq([ 10, 0, 8, 360 ])
      expect(entry.call).to include(status: "filled", value: "10.0")
    end

    describe "when a timecard replaces the worked hours" do
      let!(:server) { create(:employee_wage_rate, employee: blair, label: "Server", rate: 20, is_primary: true) }

      it "keeps the client's approved hours, and a later answer still takes them off" do
        import!(client_sends(leave(blair, 8)))
        apply_timecard
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 5, 0, 8, 260 ])
        import!(client_sends, remove: [ blair ])
        expect(pay(blair)).to eq([ 5, 0, 0, 100 ])
      end

      it "keeps paid time off, whoever owns it, when a timecard file replaces the worked hours" do
        stub_portal_user(Api::V1::Admin::TimecardImportsController, staff, company)
        import!(client_sends(leave(blair, 8), leave(avery, 8)))
        edit!(avery, pto_hours: 10)
        # Blair's paycheck no longer exists only for the client's hours.
        records = -> { [ avery, blair ].map { |person| PayrollIntake::ClientPaidLeave.record(paycheck(person)).except("written_at", "only_reason") } }
        before = records.call
        apply = ->(**more) { post "#{url}/apply_timecard_import", params: { pay_period_id: run.id, mappings: [ avery, blair ].map { |person| { employee_id: person.id, regular_hours: 5 } }, **more }, as: :json }
        choices = [ avery, blair ].each_with_object({}) do |person, answered|
          apply.call(hours_source_choices: answered)
          answered[person.id.to_s] = { token: response.parsed_body.dig("hours_source_conflict", "token"), choice: "replace" }
        end
        apply.call(hours_source_choices: choices)
        expect(response).to have_http_status(:ok), response.body
        recalculate!(avery, blair)
        expect([ pay(avery), pay(blair) ]).to eq([ [ 5, 0, 10, 150 ], [ 5, 0, 8, 260 ] ])
        expect(records.call).to eq(before)
      end

      it "keeps them on the timecard's own job, and asks before paying the timecard on a time-off job too" do
        vacation = create(:employee_wage_rate, employee: blair, label: "Vacation", rate: 20)
        import!(client_sends(leave(blair, 8)))
        apply_timecard(wage_rate_id: vacation.id)
        refused("5 hours on the Vacation job would be paid too")
        expect(gross(blair)).to eq(160)
        apply_timecard(wage_rate_id: server.id)
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 5, 0, 8, 260 ])
        apply_timecard(wage_rate_id: vacation.id, high_hours_confirmations: { blair.id.to_s => { regular: "10", overtime: "0", holiday: "0", time_off: "8",
          wage_rates: [ job(server, regular_hours: 5), job(vacation, regular_hours: 5) ] } })
        expect(response).to have_http_status(:ok), response.body
        expect(gross(blair)).to eq(360)
      end

      it "says what to do when the client's hours can't go back on" do
        import!(client_sends(leave(blair, 8)))
        change_wage_rate!(server, rate: 25)
        apply_timecard
        refused("set PTO to 0")
        expect(gross(blair)).to eq(160)
      end
    end

    describe "at another rate" do
      let!(:server) { create(:employee_wage_rate, employee: blair, label: "Server", rate: 20, is_primary: true) }
      let!(:cook) { create(:employee_wage_rate, employee: blair, label: "Cook", rate: 25) }
      let!(:lead) { create(:employee_wage_rate, employee: blair, label: "Lead", rate: 30) }

      def work_ten_hours!
        import!(client_sends)
        type_hours!(blair, job(server, regular_hours: 10))
        expect(gross(blair)).to eq(200)
      end

      it "refuses hours the paycheck would pay at a job's old rate, until staff recalculate" do
        work_ten_hours!
        change_wage_rate!(server, rate: 25)
        change_wage_rate!(cook, active: false)
        change_wage_rate!(lead, active: false)
        submission = client_sends(leave(blair, 8))
        data = open_review(submission)
        expect(error_for(data)).to include("pays the Server job $20.00", "its rate for this payday is $25.00", "Save & Recalculate")
        apply_review(data)
        refused("Save & Recalculate")
        expect(gross(blair)).to eq(200)
        edit!(blair, bonus: 0)
        apply_review(open_review(submission))
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 10, 0, 8, 450 ])
      end

      it "checks the saved rate of the job the hours go on, not of every job" do
        import!(client_sends)
        type_hours!(blair, job(server, regular_hours: 10), job(cook, regular_hours: 5))
        expect(gross(blair)).to eq(325)
        change_wage_rate!(cook, rate: 28)
        data = open_review(client_sends(leave(blair, 8)))
        expect(error_for(data)).to be_nil
        apply_review(data, overrides: { 0 => { employee_wage_rate_id: cook.id } })
        refused("pays the Cook job $25.00")
        apply_review(data, overrides: { 0 => { employee_wage_rate_id: server.id } })
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 15, 0, 8, 485 ])
      end

      it "leaves the pay alone once staff moved the worked hours to another job, and tells them to take the hours off" do
        work_ten_hours!
        import!(client_sends(leave(blair, 8)), overrides: { 0 => { employee_wage_rate_id: cook.id } })
        expect(gross(blair)).to eq(400)
        edit!(blair, wage_rate_hours: [ job(lead, regular_hours: 10), job(cook, pto_hours: 8) ])
        expect(gross(blair)).to eq(500)
        data = open_review(client_sends)
        expect(data.dig("client_change_prefill", "earlier_paid_leave")).to eq([])
        expect(data.dig("client_change_prefill", "changed_paid_leave").sole).to include("had_sent" => "8", "sends_now" => "0", "on_paycheck" => "8")
        apply_review(data, remove: [ blair ])
        expect(response).to have_http_status(:unprocessable_entity), response.body
        apply_review(data)
        refused("Confirm that you will check the paid time off for #{blair.full_name}")
        apply_review(data, confirmed_changed_paid_leave_employee_ids: [ blair.id ])
        expect(response).to have_http_status(:ok), response.body
        expect(gross(blair)).to eq(500)
        edit!(blair, wage_rate_hours: [ job(lead, regular_hours: 10), job(cook) ])
        expect(pay(blair)).to eq([ 10, 0, 0, 300 ])
      end

      it "refuses new hours then too, and accepts them once the old ones are 0" do
        work_ten_hours!
        import!(client_sends(leave(blair, 8)), overrides: { 0 => { employee_wage_rate_id: cook.id } })
        edit!(blair, wage_rate_hours: [ job(lead, regular_hours: 10), job(cook, pto_hours: 8) ])
        submission = client_sends(leave(blair, 12))
        expect(error_for(open_review(submission))).to include("already has 8 hours of paid time off", "set PTO to 0")
        edit!(blair, wage_rate_hours: [ job(lead, regular_hours: 10), job(cook) ])
        apply_review(open_review(submission), overrides: { 0 => { employee_wage_rate_id: cook.id } })
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 10, 0, 12, 600 ])
      end

      it "accepts new hours once staff clear PTO on a paycheck with one job" do
        work_ten_hours!
        edit!(blair, wage_rate_hours: [ job(server, regular_hours: 10, pto_hours: 4) ])
        submission = client_sends(leave(blair, 8))
        expect(error_for(open_review(submission))).to include("already has 4 hours of paid time off")
        edit!(blair, wage_rate_hours: [ job(server, regular_hours: 10) ])
        apply_review(open_review(submission), overrides: { 0 => { employee_wage_rate_id: server.id } })
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 10, 0, 8, 360 ])
      end

      it "still replaces and removes hours when only the amount worked changed" do
        work_ten_hours!
        import!(client_sends(leave(blair, 8)), overrides: { 0 => { employee_wage_rate_id: cook.id } })
        edit!(blair, wage_rate_hours: [ job(server, regular_hours: 12), job(cook, pto_hours: 8), job(lead) ])
        expect(gross(blair)).to eq(440)
        import!(client_sends(leave(blair, 4)), overrides: { 0 => { employee_wage_rate_id: cook.id } })
        expect(pay(blair)).to eq([ 12, 0, 4, 340 ])
        import!(client_sends, remove: [ blair ])
        expect(pay(blair)).to eq([ 12, 0, 0, 240 ])
      end
    end

    describe "with paid time off staff changed" do
      let!(:server) { create(:employee_wage_rate, employee: blair, label: "Server", rate: 20, is_primary: true) }
      let!(:cook) { create(:employee_wage_rate, employee: blair, label: "Cook", rate: 25) }

      before do
        import!(client_sends(leave(blair, 8)), overrides: { 0 => { employee_wage_rate_id: server.id } })
        edit!(blair, wage_rate_hours: [ job(server, pto_hours: 8), job(cook, pto_hours: 2) ])
      end

      def notices(data)
        data.dig("client_change_prefill", "changed_paid_leave")
      end

      it "tells staff when the client takes the hours back, and leaves the pay alone" do
        expect(gross(blair)).to eq(210)
        data = open_review(client_sends)
        expect(data.dig("client_change_prefill", "earlier_paid_leave")).to eq([])
        expect(notices(data)).to eq([ { "employee_id" => blair.id, "employee_name" => blair.full_name, "had_sent" => "8", "sends_now" => "0", "on_paycheck" => "10" } ])
        apply_review(data)
        refused("Confirm that you will check the paid time off for #{blair.full_name}")
        apply_review(data, confirmed_changed_paid_leave_employee_ids: [ blair.id ])
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 0, 0, 10, 210 ])
      end

      it "tells staff once about each answer" do
        import!(client_sends, confirmed_changed_paid_leave_employee_ids: [ blair.id ])
        edit!(blair, wage_rate_hours: [ job(server), job(cook, pto_hours: 2) ])
        expect(gross(blair)).to eq(50)
        data = open_review(client_sends(leave(avery, 4)))
        expect(notices(data)).to eq([])
        apply_review(data)
        expect(response).to have_http_status(:ok), response.body
        expect(gross(blair)).to eq(50)
        expect(notices(open_review(client_sends(leave(blair, 4)))).sole).to include("had_sent" => "0", "sends_now" => "4", "on_paycheck" => "2")
      end

      it "compares the client's new answer with what the client sent, not with what staff approved" do
        import!(client_sends(leave(avery, 16)), remove: [], confirmed_changed_paid_leave_employee_ids: [ blair.id ],
          overrides: { 0 => { hours: "8", reason: "Balance used up" } })
        edit!(avery, pto_hours: 10)
        expect(gross(avery)).to eq(530)
        data = open_review(client_sends(leave(avery, 8)))
        expect(notices(data)).to eq([ { "employee_id" => avery.id, "employee_name" => avery.full_name, "had_sent" => "16", "sends_now" => "8", "on_paycheck" => "10" } ])
        apply_review(data, overrides: { 0 => { decision: "decline", reason: "Staff entered them" } }, confirmed_changed_paid_leave_employee_ids: [ avery.id ])
        expect(response).to have_http_status(:ok), response.body
        expect(gross(avery)).to eq(530)
      end

      it "tells staff when the client changes them, and pays the new hours once staff clear the old" do
        submission = client_sends(leave(blair, 12))
        data = open_review(submission)
        expect(notices(data).sole).to include("had_sent" => "8", "sends_now" => "12", "on_paycheck" => "10")
        expect(error_for(data)).to include("already has 10 hours of paid time off")
        apply_review(data, overrides: { 0 => { decision: "decline", reason: "Staff entered them" } })
        refused("Confirm that you will check the paid time off for #{blair.full_name}")
        edit!(blair, wage_rate_hours: [ job(server), job(cook) ])
        data = open_review(submission)
        expect(notices(data)).to eq([])
        apply_review(data, overrides: { 0 => { employee_wage_rate_id: server.id } })
        expect(response).to have_http_status(:ok), response.body
        expect(pay(blair)).to eq([ 0, 0, 12, 240 ])
      end

      it "says nothing while the client's answer stays the same" do
        expect(notices(open_review(client_sends(leave(blair, 8), leave(avery, 8))))).to eq([])
      end
    end

    describe "when staff keep the saved worked hours" do
      # Hours another source put on the paycheck, so the import asks which to use.
      def keep_saved!(data, **options)
        apply_review(data, **options)
        expect(response).to have_http_status(:conflict), response.body
        token = response.parsed_body.dig("hours_source_conflict", "token")
        apply_review(data, **options, hours_source_choices: { avery.id.to_s => { token: token, choice: "keep" } })
      end

      before do
        import!(client_sends(leave(avery, 8)))
        expect(pay(avery)).to eq([ 40, 2, 8, 510 ])
        paycheck(avery).update_columns(hours_source_key: "timecard_ocr")
      end

      it "still takes the paid time off away" do
        keep_saved!(open_review(client_sends(pdf: revel(regular: 30, overtime: 0))), remove: [ avery ])
        expect(response).to have_http_status(:ok), response.body
        expect(pay(avery)).to eq([ 40, 2, 0, 430 ])
      end

      it "leaves it alone after staff moved the worked hours to another job, and asks them to check" do
        floor = create(:employee_wage_rate, employee: avery, label: "Floor", rate: 10, is_primary: true)
        cook = create(:employee_wage_rate, employee: avery, label: "Cook", rate: 15)
        paycheck(avery).update_columns(hours_source_key: "mosa_revel")
        import!(client_sends(leave(avery, 8, note: "Same hours")), overrides: { 0 => { employee_wage_rate_id: floor.id } }, wage_rate_choices: { avery.id.to_s => floor.id })
        expect(gross(avery)).to eq(510)
        moved = [ job(floor, pto_hours: 8), job(cook, regular_hours: 40) ]
        edit!(avery, wage_rate_hours: moved, choice: "replace")
        expect(gross(avery)).to eq(680)
        data = open_review(client_sends(pdf: revel(regular: 30, overtime: 0)))
        expect(data.dig("client_change_prefill", "earlier_paid_leave")).to eq([])
        expect(data.dig("client_change_prefill", "changed_paid_leave").sole).to include("had_sent" => "8", "sends_now" => "0", "on_paycheck" => "8")
        keep_saved!(data, confirmed_changed_paid_leave_employee_ids: [ avery.id ], confirm_hours_overwrite: true, wage_rate_choices: { avery.id.to_s => cook.id })
        expect(response).to have_http_status(:ok), response.body
        expect(gross(avery)).to eq(680)
        # Settled: a timecard keeps the hours, and the next import neither asks nor takes them off.
        apply_timecard(avery, wage_rate_id: cook.id)
        expect(response).to have_http_status(:ok), response.body
        expect(gross(avery)).to eq(155)
        data = open_review(client_sends(pdf: revel(regular: 20, overtime: 0)))
        expect(data["client_change_prefill"]).to include("earlier_paid_leave" => [], "changed_paid_leave" => [])
        apply_review(data, wage_rate_choices: { avery.id.to_s => cook.id }, force_overwrite: true, overwrite_employee_ids: [ avery.id ])
        expect(response).to have_http_status(:ok), response.body
        expect(gross(avery)).to eq(380)
      end

      it "makes the hours staff's when staff keep the saved hours instead of a timecard's" do
        paycheck(avery).update_columns(hours_source_key: "mosa_revel")
        apply_timecard(avery, choice: "keep")
        expect(response.parsed_body).to eq("kept_saved_hours" => true)
        expect(pay(avery)).to eq([ 40, 2, 8, 510 ])
        data = open_review(client_sends)
        expect(data.dig("client_change_prefill", "earlier_paid_leave")).to eq([])
        expect(data.dig("client_change_prefill", "changed_paid_leave").sole).to include("had_sent" => "8", "on_paycheck" => "8")
      end

      it "still replaces it, at the rate staff approved" do
        create(:employee_wage_rate, employee: avery, label: "Floor", rate: 10, is_primary: true)
        cook = create(:employee_wage_rate, employee: avery, label: "Cook", rate: 15)
        keep_saved!(open_review(client_sends(leave(avery, 8), pdf: revel(regular: 30, overtime: 0))), overrides: { 0 => { employee_wage_rate_id: cook.id } },
          wage_rate_choices: { avery.id.to_s => cook.id })
        expect(response).to have_http_status(:ok), response.body
        expect(pay(avery)).to eq([ 40, 2, 8, 550 ])
      end
    end

    it "rolls the import back when the saved paycheck doesn't have what was approved" do
      data = open_review(client_sends(leave(blair, 8)))
      allow(PayrollIntake::ClientPaidLeave).to receive(:put_on!).and_wrap_original do |original, item, **options|
        original.call(item, **options)
        item.pay_rate = 15
      end
      apply_review(data)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body.dig("details", "row_errors").sole["error"]).to include("paid time off can’t be added in this import")
      expect(run.payroll_items).to be_empty
    end

    it "treats a job as time off only when its whole name says so" do
      create(:employee_wage_rate, employee: blair, label: "Vacation Relief Cook", rate: 20, is_primary: true)
      create(:employee_wage_rate, employee: blair, label: "Cashier", rate: 15)
      earlier = create(:pay_period, :committed, company: company, start_date: Date.new(run.pay_date.year - 1, 12, 1),
        end_date: Date.new(run.pay_date.year - 1, 12, 14), pay_date: Date.new(run.pay_date.year - 1, 12, 19))
      relief = blair.employee_wage_rates.find_by!(label: "Vacation Relief Cook")
      create(:payroll_item, company: company, employee: blair, pay_period: earlier, hours_worked: 40, overtime_hours: 0,
        custom_columns_data: { "wage_rate_hours" => [ { employee_wage_rate_id: relief.id, label: relief.label, rate: 20.0, regular_hours: 40 } ] })
      import!(client_sends(leave(blair, 8)))
      expect(pay(blair)).to eq([ 0, 0, 8, 160 ])
    end

    it "lets staff pick the one job whose rate can be used" do
      server = create(:employee_wage_rate, employee: blair, label: "Server", rate: 20, is_primary: true)
      server.update_columns(rate: 20.125)
      EmployeeWageRateVersion.where(employee_wage_rate_id: server.id).update_all(rate: 20.125)
      off = create(:employee_wage_rate, employee: blair, label: "Vacation", rate: 20)
      data = open_review(client_sends(leave(blair, 8)))
      expect(proposals(data).sole).to include("wage_rate_chosen" => false, "wage_rate_options" => [ include("id" => off.id) ])
      apply_review(data, overrides: { 0 => { employee_wage_rate_id: off.id } })
      expect(response).to have_http_status(:ok), response.body
      expect(gross(blair)).to eq(160)
    end
  end

  describe "who may open it" do
    it "refuses another company's staff, a view-only client and an employee" do
      submission = client_sends(leave(avery, 16))
      data = open_review(submission)
      other = create(:company)
      people = [ [ create(:user, company: other, role: "admin"), other ], [ create(:user, company: company, role: "client"), company ],
        [ create(:user, company: company, role: "employee"), company ] ]
      people.each do |person, workspace|
        stub_portal_user(Api::V1::Admin::PayrollImportsController, person, workspace)
        apply_review(data)
        expect(response.status).to be_in([ 403, 404 ]), "#{person.role}: #{response.body}"
      end
      expect(run.payroll_items).to be_empty
    end
  end
end
