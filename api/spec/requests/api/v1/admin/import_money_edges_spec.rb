# frozen_string_literal: true

require "rails_helper"

# Three ways an hours import could change pay nobody asked it to: picking one of
# two people with the same name, re-pricing a job split because of a tip, and
# asking about "hand-entered" hours that were the client's own.
RSpec.describe "Hours import edge cases that move money", type: :request do
  let!(:company) do
    create(:company, payroll_intake_source_types: [ "mosa_revel" ], payroll_intake_settings: { "mosa_revel" => { "required_sources" => [ "supplemental_workbook" ] } })
  end
  let!(:staff) { create(:user, company: company, role: "admin") }
  let!(:avery) { create(:employee, company: company, first_name: "Avery", last_name: "Example", pay_rate: 10) }
  # In every report, so a report can leave Avery out.
  let!(:blair) { create(:employee, company: company, first_name: "Blair", last_name: "Else", pay_rate: 10) }
  let!(:run) { create(:pay_period, company: company) }
  let!(:period) { PayrollSubmissionPeriod.create!(company: company, pay_period: run, source: "pay_period", start_date: run.start_date, end_date: run.end_date) }
  let(:client_user) { create(:user, company: company, role: "client") }
  let(:url) { "/api/v1/admin/pay_periods/#{run.id}" }
  let(:objects) { {} }
  let(:storage) do
    entries = objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data }
      store.define_singleton_method(:download_with_limit) { |key, **| entries.fetch(key) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end

  before do
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    allow(R2StorageService).to receive(:new).and_return(storage)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: run.pay_date.year)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    [ Api::V1::Admin::PayrollImportsController, Api::V1::Admin::PayrollItemsController, Api::V1::Admin::PayPeriodsController,
      Api::V1::Admin::TimecardsController ].each { |controller| stub_portal_user(controller, staff, company) }
    CompanyWorkweek.create!(company: company, starts_on_weekday: run.start_date.wday, starts_at_minutes: 0,
      timezone: "Pacific/Guam", effective_on: run.start_date, source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: staff, confirmed_at: Time.current, notes: "Synthetic confirmed workweek")
  end

  def report(hours = nil, name: "Example, Avery")
    people = { "Else, Blair" => 10, name => hours }.compact
    File.binread(build_revel_pdf(people.map { |person, worked| { name: person, regular_hours: worked, regular_pay: worked * 10 } },
      period_start: run.start_date, period_end: run.end_date))
  end

  # The older layout, which takes tips and a one-time deduction on one row.
  def workbook(person = nil, tips: 0, loan: 0)
    template = PayrollImport::MosaSupplementalTemplate
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "START HERE") do |sheet|
      [ [ "Schema version", template::LEGACY_SCHEMA_VERSION ], [ "Company ID", company.id ], [ "Pay period start", run.start_date ],
        [ "Pay period end", run.end_date ], [ "Pay date", run.pay_date ], [ "Attestation", "Confirmed" ] ].each { |row| sheet.add_row(row) }
    end
    package.workbook.add_worksheet(name: template::EMPLOYEE_CHANGES_SHEET) do |sheet|
      sheet.add_row([ "Employee ID", "Employee" ])
      sheet.add_row([ person.id, person.full_name, nil, tips, 0, "NO", nil, loan ]) if person
    end
    package.workbook.add_worksheet(name: template::DEDUCTIONS_LOANS_SHEET) { |sheet| sheet.add_row([ "Employee ID" ]) }
    package.to_stream.read
  end

  def two_more_hours(person = avery, hours: 2)
    { "kind" => "extra_hours", "employee_id" => person.id, "wage_rate" => person.pay_rate.to_s, "rate_source" => "regular",
      "hours" => hours.to_s, "regular_hours" => hours.to_s, "overtime_hours" => "0" }
  end

  # Without a report of their own, Avery is only in the workbook.
  def client_sends(*changes, pdf: report, excel: workbook)
    submission = period.submissions.create!(company: company, revision: period.submissions.maximum(:revision).to_i + 1, submitted_by: staff,
      submitted_at: Time.current, content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32),
      change_rows: changes, no_changes: changes.empty?)
    attach(submission, pdf, "revel_payroll", "revel.pdf", "application/pdf")
    attach(submission, excel, "changes_workbook", "changes.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
    period.transition!("submit", actor: client_user, submission: submission)
    submission
  end

  def attach(submission, bytes, role, name, mime)
    key = "synthetic-portal/#{SecureRandom.uuid}/#{name}"
    objects[key] = bytes
    document = ClientDocument.create!(company: company, uploaded_by: staff, title: name, file_name: name, file_key: key,
      content_type: mime, file_size: bytes.bytesize, category: "payroll_source", visible_to_client: true, scan_status: ClientDocumentScanner.adapter.initial_status)
    submission.submission_documents.create!(company: company, client_document: document, role: role,
      position: submission.submission_documents.count, sha256: Digest::SHA256.hexdigest(bytes), file_name_snapshot: name, file_size_snapshot: bytes.bytesize)
  end

  def open_review(submission)
    last = PayrollIntakeSession.where(pay_period: run).order(:id).last
    replaces = last ? { supersedes_package_id: last.package_id, supersession_reason: "Client sent a correction" } : {}
    post "#{url}/preview_import", params: { submission_id: submission.id, **replaces }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def apply_review(data, **options)
    answers = data.dig("client_change_prefill", "rows").map do |row|
      { change_index: row["change_index"], preview_token: row["preview_token"], regular_hours: row["regular_hours"], overtime_hours: row["overtime_hours"] }
    end
    post "#{url}/apply_import", params: { import_id: data.fetch("import_id"), rates_shown: data.fetch("rates_shown"),
      portal_source_id: data.dig("portal_source", "selection_id"), confirm_client_changes: true, reviewed_changes: answers, **options }, as: :json
  end

  def import!(submission, **options)
    data = open_review(submission)
    apply_review(data, **options)
    expect(response).to have_http_status(:ok), response.body
    data
  end

  def paycheck(person = avery) = run.payroll_items.reload.find_by(employee: person)

  def hours_and_pay(person = avery)
    item = paycheck(person)
    [ item.hours_worked, item.overtime_hours, item.holiday_hours, item.pto_hours, item.gross_pay ].map(&:to_f)
  end

  def recorded(person = avery) = paycheck(person).imported_hours_snapshot.values_at("regular_hours", "overtime_hours").map(&:to_f)

  def typed_question(data, person = avery)
    data.dig("preview", "matched").find { |row| row["employee_id"] == person.id }&.fetch("hand_edited_hours")
  end

  def type!(person = avery, **changes)
    send_it = ->(**more) { patch "#{url}/payroll_items/#{paycheck(person).id}", params: { payroll_item: changes, auto_calculate: true, **more }, as: :json }
    send_it.call
    token = response.parsed_body.dig("hours_source_conflict", "token")
    send_it.call(hours_source_choices: { person.id.to_s => { token: token, choice: "replace" } }) if token
    expect(response).to have_http_status(:ok), response.body
  end

  describe "two people a name fits equally well" do
    let!(:first) { create(:employee, company: company, first_name: "Jordan", last_name: "Sample", pay_rate: 10) }
    let!(:second) { create(:employee, company: company, first_name: "Jordan", last_name: "Sample", pay_rate: 30) }

    def rows_for(data, **outcomes)
      data.dig("preview", "source_rows").map do |row|
        next { id: row["id"], disposition: "included" } if row["row_kind"] == "matched"

        { id: row["id"], disposition: "pending" }.merge(outcomes)
      end
    end

    it "pays neither, names both, and waits for staff to decide" do
      data = open_review(client_sends(pdf: report(38, name: "Sample, Jordan")))
      expect(data.dig("preview", "matched").pluck("employee_id")).to eq([ blair.id ])
      expect(data.dig("preview", "unmatched_pdf_names")).to eq([ "Sample, Jordan" ])
      message = data.dig("preview", "source_rows").find { |row| row["row_kind"] != "matched" }.fetch("errors").sole
      expect(message).to include("code" => "unmatched_revel_employee")
      expect(message["message"]).to include("Jordan Sample (ID #{first.id})", "Jordan Sample (ID #{second.id})")

      apply_review(data, rows: rows_for(data))
      expect(response).to have_http_status(:unprocessable_entity), response.body
      apply_review(data, rows: rows_for(data, disposition: "included"))
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(run.payroll_items.reload).to be_empty

      apply_review(data, rows: rows_for(data, disposition: "excluded", disposition_reason: "Typed on the worksheet"))
      expect(response).to have_http_status(:ok), response.body
      expect(run.payroll_items.reload.map(&:employee)).to eq([ blair ])
    end

    it "still pays the person staff or the client already named by ID" do
      import!(client_sends(excel: workbook(second, tips: 50)))
      expect(paycheck(second).reported_tips).to eq(50)
      expect(paycheck(first)).to be_nil
    end

    it "gives a name to the one person it matches in full" do
      second.update!(middle_name: "Lee")
      data = open_review(client_sends(pdf: report(38, name: "Sample, Jordan L.")))
      expect(data.dig("preview", "matched").pluck("employee_id")).to contain_exactly(blair.id, second.id)
    end
  end

  describe "a row with only tips or a loan" do
    let!(:floor) { create(:employee_wage_rate, employee: avery, label: "Floor", rate: 10, is_primary: true) }
    let!(:kitchen) { create(:employee_wage_rate, employee: avery, label: "Kitchen", rate: 20) }

    def job(rate, **hours)
      { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate.to_f, regular_hours: 0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0,
        is_primary: rate.is_primary, active: true }.merge(hours)
    end

    def split!(*jobs)
      item = paycheck || run.payroll_items.new(employee: avery, company: company, employment_type: "hourly", pay_rate: 10)
      item.wage_rate_hours = jobs
      item.assign_attributes(hours_worked: jobs.pluck(:regular_hours).sum, overtime_hours: jobs.pluck(:overtime_hours).sum,
        holiday_hours: jobs.pluck(:holiday_hours).sum, pto_hours: jobs.pluck(:pto_hours).sum)
      item.calculate!
    end

    def saved_work
      item = paycheck
      [ item.pay_rate, item.hours_worked, item.overtime_hours, item.holiday_hours, item.pto_hours, item.wage_rate_hours,
        PayrollIntake::ClientPaidLeave.record(item).except("written_at"),
        item.payroll_item_earnings.where(category: %w[regular overtime holiday pto]).order(:label).map { |line| [ line.label, line.hours, line.rate, line.amount ] } ]
    end

    def last_payroll_on(rate)
      earlier = create(:pay_period, :committed, company: company, start_date: Date.new(run.pay_date.year - 1, 12, 1),
        end_date: Date.new(run.pay_date.year - 1, 12, 14), pay_date: Date.new(run.pay_date.year - 1, 12, 19))
      create(:payroll_item, company: company, pay_period: earlier, employee: avery, hours_worked: 40, custom_columns_data: { "wage_rate_hours" => [ job(rate, regular_hours: 40) ] })
    end

    { "tips" => { tips: 50 }, "a loan" => { loan: 25 } }.each do |what, amounts|
      it "adds #{what} and leaves hours, jobs, rates and time off as they were" do
        last_payroll_on(kitchen)
        split!(job(floor, regular_hours: 30, overtime_hours: 2, holiday_hours: 8), job(kitchen, regular_hours: 10, pto_hours: 6))
        before = saved_work
        gross = paycheck.gross_pay
        import!(client_sends(excel: workbook(avery, **amounts)), force_overwrite: true, overwrite_employee_ids: [ avery.id ])
        expect(saved_work).to eq(before)
        expect(paycheck.gross_pay).to eq(gross + amounts.fetch(:tips, 0))
        expect(paycheck.loan_deduction).to eq(amounts.fetch(:loan, 0))
      end
    end

    it "changes nothing more when the same tips are imported again" do
      last_payroll_on(floor)
      split!(job(floor, regular_hours: 30), job(kitchen, regular_hours: 10))
      before = saved_work
      import!(client_sends(excel: workbook(avery, tips: 50)), force_overwrite: true, overwrite_employee_ids: [ avery.id ])
      # A blank loan cell, because the very same file is refused before it is read.
      import!(client_sends(excel: workbook(avery, tips: 50, loan: nil)))
      expect(saved_work).to eq(before)
      expect(paycheck.gross_pay).to eq(550)
    end

    def shown_job(data)
      row = data.dig("preview", "matched").find { |entry| entry["employee_id"] == avery.id }
      [ Array(row["wage_rate_options"]).pluck("id"), row["selected_wage_rate_id"] ]
    end

    let(:replace) { { force_overwrite: true, overwrite_employee_ids: [ avery.id ] } }

    it "shows the job the saved hours are on, and moves them only when staff choose another" do
      last_payroll_on(kitchen)
      split!(job(floor, regular_hours: 40))
      data = open_review(client_sends(excel: workbook(avery, tips: 50)))
      expect(shown_job(data)).to eq([ [ floor.id, kitchen.id ], floor.id ])
      apply_review(data, **replace)
      expect(response).to have_http_status(:ok), response.body
      expect(paycheck.wage_rate_hours).to contain_exactly(include("employee_wage_rate_id" => floor.id, "regular_hours" => 40.0, "rate" => 10.0))
      expect(paycheck.gross_pay).to eq(450)

      import!(client_sends(excel: workbook(avery, tips: 60)), **replace, wage_rate_choices: { avery.id.to_s => kitchen.id })
      expect(paycheck.wage_rate_hours).to contain_exactly(include("employee_wage_rate_id" => kitchen.id, "regular_hours" => 40.0, "rate" => 20.0))
      expect(paycheck.gross_pay).to eq(860)
    end

    it "asks for no job when the hours are split" do
      split!(job(floor, regular_hours: 30), job(kitchen, regular_hours: 10))
      before = saved_work
      data = open_review(client_sends(excel: workbook(avery, tips: 50)))
      expect(shown_job(data)).to eq([ [], nil ])
      apply_review(data, **replace)
      expect(response).to have_http_status(:ok), response.body
      expect(saved_work).to eq(before)
    end

    it "shows the job of hours saved after the files were opened, and never moves them by itself" do
      last_payroll_on(kitchen)
      submission = client_sends(excel: workbook(avery, tips: 50))
      stale = open_review(submission)
      expect(shown_job(stale).last).to eq(kitchen.id)
      split!(job(floor, regular_hours: 40))
      get "#{url}/current_import"
      expect(response).to have_http_status(:ok), response.body
      data = response.parsed_body
      expect(shown_job(data).last).to eq(floor.id)
      # Even applied from the window that still shows Kitchen.
      apply_review(stale, **replace)
      expect(response).to have_http_status(:ok), response.body
      expect(paycheck.wage_rate_hours).to contain_exactly(include("employee_wage_rate_id" => floor.id, "regular_hours" => 40.0))
    end

    it "treats hours saved without a job as the primary job's" do
      last_payroll_on(kitchen)
      run.payroll_items.new(employee: avery, company: company, employment_type: "hourly", pay_rate: 10, hours_worked: 40).calculate!
      data = open_review(client_sends(excel: workbook(avery, tips: 50)))
      expect(shown_job(data).last).to eq(floor.id)
      apply_review(data, **replace)
      expect(paycheck).to have_attributes(pay_rate: 10, hours_worked: 40, gross_pay: 450)
    end

    it "counts the client's extra hours as nobody's choice of job" do
      last_payroll_on(kitchen)
      split!(job(floor, regular_hours: 38))
      extra = two_more_hours.merge("wage_rate" => "20.0", "rate_source" => "employee_wage_rate", "employee_wage_rate_id" => kitchen.id)
      import!(client_sends(extra, excel: workbook(avery, tips: 50)), **replace)
      expect(paycheck.gross_pay).to eq(470)
      data = open_review(client_sends(excel: workbook(avery, tips: 50)))
      expect(shown_job(data).last).to eq(floor.id)
      apply_review(data, confirmed_extra_hours_removal_employee_ids: [ avery.id ])
      expect(response).to have_http_status(:ok), response.body
      expect(paycheck.wage_rate_hours.map { |row| row.values_at("employee_wage_rate_id", "regular_hours") }).to eq([ [ floor.id, 38.0 ] ])
      expect(paycheck.gross_pay).to eq(430)
    end

    it "keeps a rate staff typed for somebody with one job" do
      casey = create(:employee, company: company, first_name: "Casey", last_name: "Fixture", pay_rate: 10)
      run.payroll_items.new(employee: casey, company: company, employment_type: "hourly", pay_rate: 12, hours_worked: 10).calculate!(preserve_entered_pay_rates: true)
      import!(client_sends(excel: workbook(casey, tips: 50)), force_overwrite: true, overwrite_employee_ids: [ casey.id ])
      expect(paycheck(casey)).to have_attributes(pay_rate: 12, hours_worked: 10, gross_pay: 170)
    end

    it "pays the split at the new rates after a raise" do
      last_payroll_on(floor)
      split!(job(floor, regular_hours: 30), job(kitchen, regular_hours: 10))
      EmployeeCompensationChangeService.new(employee: avery, actor: staff, source: "spec", effective_on: run.start_date,
        wage_rates: [ { id: floor.id, label: "Floor", rate: 10, is_primary: true, active: true }, { id: kitchen.id, label: "Kitchen", rate: 25, is_primary: false, active: true } ]).call!
      expect(PayrollCompensationImpact.recalculation_required?(paycheck)).to be(true)
      import!(client_sends(excel: workbook(avery, tips: 50)), force_overwrite: true, overwrite_employee_ids: [ avery.id ])
      expect(paycheck.wage_rate_hours.map { |row| [ row["label"], row["regular_hours"], row["rate"] ] }).to eq([ [ "Floor", 30.0, 10.0 ], [ "Kitchen", 10.0, 25.0 ] ])
      expect(paycheck.gross_pay).to eq(600)
      expect(PayrollCompensationImpact.recalculation_required?(paycheck)).to be(false)
    end
  end

  describe "tips after somebody's pay changed" do
    let(:casey) { create(:employee, company: company, first_name: "Casey", last_name: "Fixture", pay_rate: 10) }

    def change_pay!(person, **change)
      EmployeeCompensationChangeService.new(employee: person, actor: staff, source: "spec", effective_on: run.start_date, **change).call!
    end

    def saved!(person, hours: 40, rate: 10, type: "hourly")
      run.payroll_items.new(employee: person, company: company, employment_type: type, pay_rate: rate, hours_worked: hours).calculate!
    end

    def on_a_job!(person)
      rate = create(:employee_wage_rate, employee: person, label: "Floor", rate: 10, is_primary: true)
      item = paycheck(person)
      item.wage_rate_hours = [ { employee_wage_rate_id: rate.id, label: "Floor", rate: 10, regular_hours: 40 } ]
      item.calculate!
    end

    def import_tips!(person)
      import!(client_sends(excel: workbook(person, tips: 50)), force_overwrite: true, overwrite_employee_ids: [ person.id ])
    end

    # What Calculate on the worksheet pays for the same paycheck.
    def recalculated_gross(person)
      post "#{url}/payroll_items/#{paycheck(person).id}/recalculate", as: :json
      expect(response).to have_http_status(:ok), response.body
      paycheck(person).gross_pay
    end

    it "pays the salary to somebody who moved from hourly" do
      saved!(casey)
      on_a_job!(casey)
      change_pay!(casey, pay_rate: 1000, basis: { employment_type: "salary", salary_type: "per_period" })
      import_tips!(casey)
      expect(paycheck(casey)).to have_attributes(employment_type: "salary", pay_rate: 1000, gross_pay: 1050)
      expect(recalculated_gross(casey)).to eq(1050)
    end

    it "pays the salary, not the saved jobs, to somebody who moved from two jobs" do
      jobs = [ create(:employee_wage_rate, employee: casey, label: "Floor", rate: 10, is_primary: true), create(:employee_wage_rate, employee: casey, label: "Kitchen", rate: 20) ]
      item = run.payroll_items.new(employee: casey, company: company, employment_type: "hourly", pay_rate: 10, hours_worked: 40)
      item.wage_rate_hours = jobs.map { |job| { employee_wage_rate_id: job.id, label: job.label, rate: job.rate, regular_hours: 20 } }
      item.calculate!
      change_pay!(casey, pay_rate: 1000, basis: { employment_type: "salary", salary_type: "per_period" })
      import_tips!(casey)
      expect(paycheck(casey)).to have_attributes(employment_type: "salary", pay_rate: 1000, gross_pay: 1050, wage_rate_hours: [])
    end

    it "pays the hourly rate to somebody who moved from a salary" do
      casey = create(:employee, company: company, first_name: "Casey", last_name: "Fixture", employment_type: "salary", salary_type: "per_period", pay_rate: 1000)
      saved!(casey, rate: 1000, type: "salary")
      expect(paycheck(casey).gross_pay).to eq(1000)
      change_pay!(casey, pay_rate: 10, basis: { employment_type: "hourly" })
      import_tips!(casey)
      expect(paycheck(casey)).to have_attributes(employment_type: "hourly", pay_rate: 10, hours_worked: 40, gross_pay: 450)
      expect(recalculated_gross(casey)).to eq(450)
    end

    { "an hourly rate to a flat fee" => [ "hourly", 10, "flat_fee", 1000 ], "a flat fee to an hourly rate" => [ "flat_fee", 1000, "hourly", 10 ] }
      .each do |what, (from, old_rate, to, new_rate)|
      it "pays a contractor who moved from #{what} the new way" do
        casey = create(:employee, company: company, first_name: "Casey", last_name: "Fixture", employment_type: "contractor", contractor_pay_type: from, pay_rate: old_rate)
        saved!(casey, rate: old_rate, type: "contractor")
        on_a_job!(casey) if from == "hourly"
        change_pay!(casey, pay_rate: new_rate, basis: { employment_type: "contractor", contractor_pay_type: to })
        # Tips are not contractor pay.
        gross = to == "hourly" ? 400 : 1000
        import_tips!(casey)
        expect(paycheck(casey)).to have_attributes(pay_rate: new_rate, hours_worked: 40, gross_pay: gross)
        expect(recalculated_gross(casey)).to eq(gross)
      end
    end

    it "pays a raise on one job to hours saved without a job, as Calculate does" do
      job = create(:employee_wage_rate, employee: casey, label: "Floor", rate: 10, is_primary: true)
      saved!(casey)
      expect(paycheck(casey).wage_rate_hours).to be_empty
      change_pay!(casey, wage_rates: [ { id: job.id, label: "Floor", rate: 12, is_primary: true, active: true } ])
      import_tips!(casey)
      expect(paycheck(casey)).to have_attributes(pay_rate: 12, hours_worked: 40, gross_pay: 530)
      expect(recalculated_gross(casey)).to eq(530)
    end
  end

  describe "the client's hours from a workbook, then the hours report" do
    let(:tips) { workbook(avery, tips: 50) }

    before { import!(client_sends(pdf: report(38))) }

    it "doesn't ask about the client's own hours, and pays the new report once" do
      import!(client_sends(two_more_hours, excel: tips))
      expect(hours_and_pay).to eq([ 40, 0, 0, 0, 450 ])

      data = open_review(client_sends(two_more_hours, pdf: report(39)))
      expect(typed_question(data)).to be_nil
      apply_review(data)
      expect(response).to have_http_status(:ok), response.body
      expect(hours_and_pay).to eq([ 41, 0, 0, 0, 410 ])
    end

    it "stays quiet through workbook, report and workbook again, with and without the client's hours" do
      import!(client_sends(two_more_hours, excel: tips))
      import!(client_sends(two_more_hours, excel: workbook(avery, tips: 60)))
      expect(hours_and_pay).to eq([ 40, 0, 0, 0, 460 ])
      expect(typed_question(open_review(client_sends(two_more_hours, pdf: report(36))))).to be_nil
      import!(client_sends(two_more_hours, pdf: report(39)))
      import!(client_sends(excel: tips), confirmed_extra_hours_removal_employee_ids: [ avery.id ])
      expect([ hours_and_pay, recorded ]).to eq([ [ 39, 0, 0, 0, 440 ], [ 39, 0 ] ])
      expect(typed_question(open_review(client_sends(pdf: report(36))))).to be_nil
    end

    it "stays quiet after an answer that leaves the person out takes the client's hours off" do
      import!(client_sends(two_more_hours, pdf: report(38)))
      import!(client_sends, confirmed_extra_hours_removal_employee_ids: [ avery.id ])
      expect([ hours_and_pay, recorded ]).to eq([ [ 38, 0, 0, 0, 380 ], [ 38, 0 ] ])
      expect(typed_question(open_review(client_sends(pdf: report(36))))).to be_nil
    end

    it "still asks when staff typed hours before the client's were added" do
      type!(hours_worked: 30)
      import!(client_sends(two_more_hours, excel: tips))
      expect([ hours_and_pay.first, recorded ]).to eq([ 32, [ 38, 0 ] ])
      data = open_review(client_sends(two_more_hours, pdf: report(39)))
      expect(typed_question(data)).to include("saved_regular_hours" => "32.0", "source_regular_hours" => "39.0")
      apply_review(data)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.body).to include("hours entered by hand for Avery Example")
      expect(hours_and_pay.first).to eq(32)
    end

    # 36 typed and the client's 2 come to the 38 the report had.
    it "still asks when typed hours and the client's add up to the last report" do
      type!(hours_worked: 36)
      import!(client_sends(two_more_hours, excel: tips))
      expect(hours_and_pay.first).to eq(38)
      expect(typed_question(open_review(client_sends(two_more_hours, pdf: report(39))))).to include("saved_regular_hours" => "38.0")
    end

    { "over them" => 44, "to take them off" => 38 }.each do |how, hours|
      it "still asks when staff typed #{how} after the client's were added" do
        import!(client_sends(two_more_hours, excel: tips))
        type!(hours_worked: hours)
        expect(typed_question(open_review(client_sends(two_more_hours, pdf: report(39))))).to include("saved_regular_hours" => hours.to_f.to_s)
      end
    end

    { "a workbook" => :excel, "the report" => :pdf }.each do |what, file|
      it "still asks when staff typed twice and ended on the total #{what} left" do
        import!(client_sends(two_more_hours, **(file == :pdf ? { pdf: report(38) } : { excel: tips })))
        type!(hours_worked: 44)
        type!(hours_worked: 40)
        expect(typed_question(open_review(client_sends(pdf: report(39))))).to include("saved_regular_hours" => "40.0")
      end
    end

    it "keeps asking when a later workbook leaves the hours staff typed over the client's" do
      import!(client_sends(two_more_hours, excel: tips))
      type!(hours_worked: 38)
      import!(client_sends(excel: workbook(avery, tips: 60)))
      expect(typed_question(open_review(client_sends(pdf: report(39))))).to include("saved_regular_hours" => "38.0")
    end

    it "still asks when staff took off only the client's overtime" do
      import!(client_sends(two_more_hours.merge("hours" => "3", "overtime_hours" => "1"), excel: tips))
      type!(overtime_hours: 0)
      expect(typed_question(open_review(client_sends(pdf: report(39))))).to include("saved_regular_hours" => "40.0", "saved_overtime_hours" => "0.0")
    end

    it "changes nothing when import is pressed twice" do
      data = import!(client_sends(two_more_hours, excel: tips))
      before = [ hours_and_pay, recorded ]
      apply_review(data)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect([ hours_and_pay, recorded ]).to eq(before)
    end
  end

  describe "time off staff typed" do
    before { import!(client_sends(pdf: report(38))) }

    it "stays when a tip and then a new report arrive" do
      type!(pto_hours: 8)
      import!(client_sends(excel: workbook(avery, tips: 50)))
      expect(hours_and_pay).to eq([ 38, 0, 0, 8, 510 ])
      import!(client_sends(pdf: report(40)))
      expect(hours_and_pay).to eq([ 40, 0, 0, 8, 480 ])
    end

    it "stays when a blank workbook is imported" do
      type!(pto_hours: 8)
      import!(client_sends(excel: workbook))
      import!(client_sends(excel: workbook(avery)))
      expect(hours_and_pay).to eq([ 38, 0, 0, 8, 460 ])
    end

    it "stays when a timecard is applied and then corrected" do
      run.payroll_items.destroy_all
      type = ->(hours) { run.payroll_items.reload.sole.tap { |item| item.pto_hours = hours }.calculate! }
      card = Timecard.create!(company: company, pay_period: run, employee_name: avery.full_name, ocr_status: "reviewed", reviewed_by_name: "Staff",
        reviewed_at: Time.current, period_start: run.start_date, period_end: run.end_date)
      punch = PunchEntry.create!(timecard: card, card_day: 1, date: run.start_date, clock_in: "08:00", clock_out: "13:00", confidence: 0.95,
        review_state: "approved", reviewed_by_name: "Staff")
      apply_card = lambda do
        post "/api/v1/admin/timecards/#{card.id}/apply_to_payroll", params: { pay_period_id: run.id, employee_id: avery.id }, as: :json
        expect(response).to have_http_status(:ok), response.body
      end
      apply_card.call
      type.call(8)
      punch.update!(clock_out: "14:00")
      card.update!(ocr_status: "reviewed")
      apply_card.call
      expect(hours_and_pay).to eq([ 6, 0, 0, 8, 140 ])
    end
  end
end
