# frozen_string_literal: true

require "rails_helper"

# What must never go wrong between a raise on the client's files and the
# paycheck: the client sends, staff decide on the period page, staff import.
# Every step goes through its real endpoint, and the paycheck is the proof.
RSpec.describe "From a client's raise to the paycheck", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  # Everyone is on file well before the client sends anything.
  before { travel_to Time.zone.parse("2026-11-16 02:00:00 UTC") }

  let(:org) { create(:organization) }
  let(:company) do
    create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ],
      payroll_intake_settings: { "mosa_revel" => { "required_sources" => [ "revel_hours" ] } })
  end
  let(:client) { login("client", "Casey Client") }
  let(:other_client) { login("client", "Riley Client") }
  let(:staff) { login("manager", "Sam Staff") }
  let(:other_staff) { login("manager", "Toni Staff") }
  # 40 regular and 2 overtime hours in the hours report: $645 at $15, $774 at $18.
  let!(:avery) { person("Avery", 15) }
  let!(:schedule) { manual_biweekly_schedule!(company) }
  let!(:run) { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }
  let(:ref) { "2026-11-02_2026-11-15" }
  let(:objects) { {} }
  let(:storage) do
    entries = objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data.respond_to?(:read) ? data.tap(&:rewind).read : data }
      store.define_singleton_method(:download_with_limit) { |key, **| entries.fetch(key) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    allow(R2StorageService).to receive(:new).and_return(storage)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    CompanyWorkweek.create!(company: company, starts_on_weekday: run.start_date.wday, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: run.start_date, source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: staff, confirmed_at: Time.current,
      notes: "Synthetic confirmed workweek")
    as_client
    as_staff
  end
  after { travel_back }

  def login(role, name)
    create(:user, company: company, organization: org, role: role, name: name, created_at: 1.year.ago).tap { |user| create(:company_assignment, user: user, company: company) }
  end

  def person(name, rate, **extra)
    create(:employee, company: company, first_name: name, last_name: "Sample", employment_type: "hourly", pay_rate: rate, hire_date: Date.new(2025, 1, 6), **extra)
  end

  def as_client(user = client) = stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, user, company)

  def as_staff(user = staff, target = company)
    [ Api::V1::Admin::PayrollSubmissionPeriodsController, Api::V1::Admin::PayrollImportsController, Api::V1::Admin::PayrollEntryResolutionsController ]
      .each { |controller| stub_portal_user(controller, user, target) }
  end

  def raise_row(person, wage, **extra) = { kind: "wage_change", employee_id: person.id, new_wage: wage, wage_unit: "hourly", wage_per: "hour", effective_date: "2026-11-02" }.merge(extra)

  def hours_row(person, hours, job, **extra)
    { kind: "extra_hours", employee_id: person.id, employee_wage_rate_id: job.id, regular_hours: hours, overtime_hours: "0", shown_rate: job.rate.to_s }.merge(extra)
  end

  def hours_report
    pdf = build_revel_pdf([ { name: "Sample, Avery", regular_hours: 40, overtime_hours: 2, regular_pay: 9999 } ], period_start: run.start_date, period_end: run.end_date)
    portal_upload("hours.pdf", File.binread(pdf), "application/pdf")
  end

  # The client's Send, or Send an update once there's something to update.
  def send_files(*rows, **params)
    sent = PayrollSubmission.maximum(:revision)
    post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: { revel_payroll: hours_report, workbook_choice: "none", no_changes: rows.empty?,
      changes: rows.to_json, **(sent ? { based_on_revision: sent } : {}) }.merge(params)
  end

  def send_files!(...)
    send_files(...)
    expect(response).to have_http_status(:created), response.body
    PayrollSubmission.order(:revision).last
  end

  def list(**params)
    get "/api/v1/admin/payroll_submission_periods/#{ref}/raises", params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  def row(person = avery, from: list) = from["rows"].find { |entry| entry["employee_id"] == person.id }

  def approve(entry = row, **changes)
    post "/api/v1/admin/payroll_submission_periods/#{ref}/approve_raises", params: { raises: [ { employee_id: entry["employee_id"], key: entry["key"],
      starts_on: entry["starts_on"] || entry["requested_on"], seen_warnings: Array(entry["warnings"]).pluck("key"), raise_plan_revision: entry.dig("raise_plan", "revision"),
      raise_job_ids: Array(entry.dig("raise_plan", "jobs")).select { |job| job["moves"] }.pluck("id") }.merge(changes) ] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("data", "results").sole
  end

  def approve!(entry = row, **changes) = approve(entry, **changes).tap { |result| expect(result).to include("ok" => true), result.inspect }

  def decline(entry = row, reason: "Not this payday")
    post "/api/v1/admin/payroll_submission_periods/#{ref}/decline_raise", params: { employee_id: entry["employee_id"], key: entry["key"], reason: reason }, as: :json
  end

  def set_up(entry, done: true)
    post "/api/v1/admin/payroll_submission_periods/#{ref}/set_up_raise", params: { employee_id: entry["employee_id"], key: entry["key"], done: done }, as: :json
  end

  # Staff change someone's pay on their own page.
  def change_pay!(person, amount, on: "2026-11-02", **options)
    EmployeeCompensationChangeService.new(employee: Employee.find(person.id), actor: staff, source: "manual", effective_on: Date.iso8601(on), pay_rate: amount, **options).call!
  end

  def open_review(submission = PayrollSubmission.order(:revision).last)
    last = PayrollIntakeSession.where(pay_period: run).order(:id).last
    options = last && last.evidence_snapshot["payroll_submission_id"] != submission.id ? { supersedes_package_id: last.package_id, supersession_reason: "Client sent a correction" } : {}
    post "/api/v1/admin/pay_periods/#{run.id}/preview_import", params: { submission_id: submission.id, **options }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def import(review, **options)
    answers = Array(review.dig("client_change_prefill", "rows")).map do |change|
      { change_index: change["change_index"], preview_token: change["preview_token"], hours: change["hours"],
        **(change["kind"] == "extra_hours" ? { regular_hours: change["hours"], overtime_hours: "0" } : {}) }
    end
    post "/api/v1/admin/pay_periods/#{run.id}/apply_import", params: { import_id: review["import_id"], rates_shown: review["rates_shown"],
      portal_source_id: review.dig("portal_source", "selection_id"), confirm_client_changes: true, reviewed_changes: answers }.merge(options), as: :json
  end

  def import!(...)
    import(...)
    expect(response).to have_http_status(:ok), response.body
  end

  def refused(message)
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.body).to include(message)
  end

  def paycheck(person = avery) = run.payroll_items.reload.find_by(employee: person)
  def gross(person = avery) = paycheck(person)&.gross_pay&.to_f

  describe "what the amount is for" do
    let!(:jordan) { create(:employee, :salary, company: company, first_name: "Jordan", last_name: "Sample", salary_type: "annual", pay_rate: 48_000, hire_date: Date.new(2025, 1, 6)) }
    let(:yearly) { raise_row(jordan, "50000", wage_unit: "salary", wage_per: "year") }

    it "never pays a yearly amount each payday after how they're paid changes" do
      send_files!(yearly)
      expect(row(jordan)).to include("per" => "year", "new_pay" => "50000.00")
      item = create(:payroll_item, pay_period: run, company: company, employee: jordan, employment_type: "salary", pay_rate: 1_900)
      change_pay!(jordan, 1_900, on: "2026-10-19", basis: { salary_type: "per_period" })

      expect(row(jordan)["refusal"]).to eq("The client asked for $50,000.00 a year, and Jordan Sample is now paid a set amount each payday. Ask the client what they meant, or decline it.")
      expect(approve(row(jordan))).to include("ok" => false, "message" => a_string_including("$50,000.00 a year"))
      Employee.find(jordan.id).then { |now| item.update!(pay_rate: now.default_payroll_rate_on(run.end_date)) }
      PayrollItem.find(item.id).calculate!
      expect(gross(jordan)).to eq(1_900)

      # The client's form says the same when they send it again as something new.
      send_files(yearly.merge(new_wage: "51000"))
      refused("Jordan Sample is now paid a set amount each payday. Check the new pay, then send again.")
    end

    it "spells out an amount sent before the form kept what it's for, and leaves it for staff to confirm" do
      sent = send_files!(yearly)
      sent.update_columns(change_rows: sent.change_rows.map { |change| change.except("wage_per") })
      entry = row(jordan)
      expect(entry).not_to have_key("per")
      expect(entry["warnings"]).to include(a_hash_including("code" => "amount_unclear", "message" => "The files don’t say if $50,000.00 is for a year or a payday. " \
        "Jordan Sample is paid a yearly salary now, so approving pays them $50,000.00 a year. Tick it only if that’s right."))
      expect(approve(entry, seen_warnings: [])).to include("ok" => false)
      approve!(entry)
      expect(Employee.find(jordan.id).default_payroll_rate_on(run.end_date)).to eq(50_000)
    end
  end

  describe "an entry sent later" do
    let!(:cleaning) { create(:employee_wage_rate, employee: avery, label: "Cleaning", rate: 15, is_primary: true) }
    let!(:entry) { PayrollStandingChange.create!(company: company, employee: avery, employee_wage_rate: cleaning, kind: "extra_hours", required: false, position: 1) }
    let(:later) { hours_row(avery, nil, cleaning, standing_change_id: entry.id, later: true).compact }

    def answer(**fields)
      post "/api/v1/client/payroll_submission_periods/#{ref}/answer_later", params: { answer: { standing_change_id: entry.id, regular_hours: "8", overtime_hours: "0", shown_rate: "15.0" }.merge(fields),
        based_on_revision: PayrollSubmission.maximum(:revision) }, as: :json
    end

    it "refuses the same hours a second time, so they're paid once" do
      send_files!(later, hours_row(avery, "8", cleaning))
      expect { answer }.not_to change(PayrollSubmission, :count)
      refused("You already sent 8 hours for Avery Sample, Cleaning, this payday, so this could be paid twice. Choose Send an update and keep one line with the right hours.")

      answer(skipped: true, regular_hours: nil, overtime_hours: nil)
      expect(response).to have_http_status(:created), response.body
      import!(open_review)
      expect(gross).to eq(645 + 120)
    end

    it "isn't held up by two older lines that clash with each other" do
      owner = create(:employee, :salary, company: company, first_name: "Jordan", last_name: "Owner", salary_type: "variable", pay_rate: 0)
      sent = send_files!(later, { kind: "owner_pay", employee_id: owner.id, amount: "900" })
      sent.update_columns(change_rows: sent.change_rows + [ sent.change_rows.last ])
      answer
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "staff's own files" do
    def staff_review
      post "/api/v1/admin/pay_periods/#{run.id}/preview_import", params: { pdf_file: hours_report }
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body
    end

    it "waits for the client's raises too, and staff can always decide them" do
      submission = send_files!(raise_row(avery, "18.00"))
      post "/api/v1/admin/pay_periods/#{run.id}/resolve_portal_source", params: { submission_id: submission.id, reason: "The client emailed a better report" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      import(staff_review)
      refused("Approve or decline every raise the client asked for before importing. Still to decide: Avery Sample.")
      expect(paycheck).to be_nil

      approve!
      import!(staff_review)
      expect(gross).to eq(774)
    end
  end

  describe "a review opened before a second job was added" do
    it "asks which job the hours are for when it's opened again, and pays that job's rate" do
      create(:employee_wage_rate, employee: avery, label: "Kitchen", rate: 15, is_primary: true)
      submission = send_files!
      expect(open_review(submission).dig("preview", "matched", 0)).not_to have_key("wage_rate_options")
      counter = create(:employee_wage_rate, employee: avery, label: "Counter", rate: 20, is_primary: false)

      review = open_review(submission)
      expect(review.dig("preview", "matched", 0, "wage_rate_options")).to contain_exactly(a_hash_including("label" => "Kitchen", "rate" => 15.0), a_hash_including("label" => "Counter", "rate" => 20.0))
      import!(review, wage_rate_choices: { avery.id.to_s => counter.id })
      expect(gross).to eq(860)
    end
  end

  describe "a review open in two tabs" do
    it "doesn't import at a rate the first tab never showed" do
      submission = send_files!(raise_row(avery, "18.00"))
      first_tab = open_review(submission)
      expect(first_tab.dig("preview", "matched", 0, "pay_rate")).to eq(15.0)
      approve!
      second_tab = open_review(submission)
      expect(second_tab["import_id"]).to eq(first_tab["import_id"])

      import(first_tab)
      refused("Somebody’s pay rate changed after this review opened. Open the review again to see the new pay, then import.")
      import(first_tab.except("rates_shown"))
      refused("This review page is out of date. Reload it and review the import again.")
      expect(paycheck).to be_nil
      import!(second_tab)
      expect(gross).to eq(774)
    end

    it "asks again when the pay of someone outside the hours report changed" do
      blake = person("Blake", 20)
      job = create(:employee_wage_rate, employee: blake, label: "Counter", rate: 20, is_primary: true)
      submission = send_files!(raise_row(blake, "25.00"), hours_row(blake, "10", job))
      first_tab = open_review(submission)
      expect(first_tab.dig("client_change_prefill", "rows").sole).to include("wage_rate" => "20.0")
      approve!(row(blake))
      second_tab = open_review(submission)
      import(first_tab)
      refused("This preview is out of date for Blake Sample. Preview again before applying.")
      expect(paycheck(blake)).to be_nil
      import!(second_tab)
      expect(gross(blake)).to eq(250)
    end
  end

  describe "pay someone already changed by hand" do
    it "is only done when they have it from the day asked for, on every job" do
      kitchen = create(:employee_wage_rate, employee: avery, label: "Kitchen", rate: 15, is_primary: true)
      counter = create(:employee_wage_rate, employee: avery, label: "Counter", rate: 15, is_primary: false)
      send_files!(raise_row(avery, "18.00"))
      change_pay!(avery, 18, on: "2026-11-09", wage_rates: [ { id: kitchen.id, label: "Kitchen", rate: 18, is_primary: true }, { id: counter.id, label: "Counter", rate: 18, is_primary: false } ])
      expect(row["state"]).to eq("waiting")

      travel_to Time.zone.parse("2026-11-17 03:00:00 UTC")
      blake = person("Blake", 15)
      bar = create(:employee_wage_rate, employee: blake, label: "Bar", rate: 15, is_primary: true)
      floor = create(:employee_wage_rate, employee: blake, label: "Floor", rate: 15, is_primary: false)
      send_files!(raise_row(avery, "18.00"), raise_row(blake, "18.00"))
      change_pay!(blake, 18, wage_rates: [ { id: bar.id, label: "Bar", rate: 18, is_primary: true }, { id: floor.id, label: "Floor", rate: 15, is_primary: false } ])
      expect(row(blake)["state"]).to eq("waiting")
    end

    it "isn't done when another job went to some other pay after the client asked" do
      kitchen = create(:employee_wage_rate, employee: avery, label: "Kitchen", rate: 15, is_primary: true)
      counter = create(:employee_wage_rate, employee: avery, label: "Counter", rate: 15, is_primary: false)
      travel 1.hour
      send_files!(raise_row(avery, "18.00"))
      travel 1.hour
      change_pay!(avery, 18, wage_rates: [ { id: kitchen.id, label: "Kitchen", rate: 18, is_primary: true }, { id: counter.id, label: "Counter", rate: 16, is_primary: false } ])
      expect(row).to include("state" => "waiting", "can_mark_set_up" => true)
      import(open_review, wage_rate_choices: { avery.id.to_s => counter.id })
      refused("Still to decide: Avery Sample.")

      change_pay!(avery, 18, wage_rates: [ { id: kitchen.id, label: "Kitchen", rate: 18, is_primary: true }, { id: counter.id, label: "Counter", rate: 18, is_primary: false } ])
      expect(row["state"]).to eq("already_paid")
      import!(open_review, wage_rate_choices: { avery.id.to_s => counter.id })
      expect(gross).to eq(774)
    end

    it "is still done when a job with its own pay was left alone" do
      kitchen = create(:employee_wage_rate, employee: avery, label: "Kitchen", rate: 15, is_primary: true)
      create(:employee_wage_rate, employee: avery, label: "Events", rate: 25, is_primary: false)
      travel 1.hour
      send_files!(raise_row(avery, "18.00"))
      travel 1.hour
      change_pay!(avery, 18, wage_rates: [ { id: kitchen.id, label: "Kitchen", rate: 18, is_primary: true } ])
      expect(row["state"]).to eq("already_paid")
    end

    it "can be marked as set up when staff changed a saved pay record in place" do
      # Their first pay is on record from the day the raise is for.
      blake = person("Blake", 15, hire_date: Date.new(2026, 11, 2))
      travel 1.hour
      send_files!(raise_row(blake, "18.00"))
      travel 1.hour
      expect { change_pay!(blake, 17) }.not_to change { [ blake.employee_compensation_changes.count, blake.employee_wage_rate_versions.count ] }

      entry = row(blake)
      expect(entry).to include("state" => "waiting", "refusal" => be_present, "can_mark_set_up" => true)
      set_up(entry)
      expect(response).to have_http_status(:ok), response.body
      expect(row(blake)["state"]).to eq("set_up")
    end

    it "can be marked as set up on their page, by whom and when, and taken back" do
      send_files!(raise_row(avery, "18.00"))
      set_up(row)
      refused("Avery Sample's pay hasn't changed on their page since the client sent this.")
      expect(row).not_to have_key("can_mark_set_up")

      change_pay!(avery, 17, on: "2026-11-02")
      entry = row
      expect(entry).to include("state" => "waiting", "refusal" => a_string_including("already has a pay change"), "can_mark_set_up" => true)
      import(open_review)
      refused("Still to decide: Avery Sample.")

      set_up(entry)
      expect(response).to have_http_status(:ok), response.body
      expect(row).to include("state" => "set_up", "decided_by" => "Sam Staff", "decided_at" => be_present)
      expect(list["waiting"]).to eq(0)
      expect(EmployeeChangeRequest.count).to eq(0)
      set_up(entry, done: false)
      expect(row["state"]).to eq("waiting")
      set_up(entry)
      import!(open_review)
      expect(gross).to eq(17 * 43)

      get "/api/v1/client/payroll_submission_periods/#{ref}"
      expect(response.parsed_body.dig("data", "submissions", 0, "changes", 0, "answer")).to eq("status" => "set_up")
      # Deciding it another way now says what's on record.
      expect(approve(entry)).to include("ok" => false, "message" => "Sam Staff already marked this raise as set up on their page.")
    end

    it "keeps the tick from clients, employees, staff who can't change pay, and other companies" do
      send_files!(raise_row(avery, "18.00"))
      change_pay!(avery, 17)
      entry = row
      viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
      [ client, viewer, login("employee", "Eve Employee"), login("accountant", "Alex Accountant") ].each do |user|
        as_staff(user)
        set_up(entry)
        expect(response).to have_http_status(:forbidden)
      end
      elsewhere = create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ])
      create(:company_assignment, user: staff, company: elsewhere)
      as_staff(staff, elsewhere)
      post "/api/v1/admin/payroll_submission_periods/#{PayrollSubmissionPeriod.sole.id}/set_up_raise", params: { employee_id: avery.id, key: entry["key"], done: true }, as: :json
      expect(response).to have_http_status(:not_found)
      as_staff
      expect(row["state"]).to eq("waiting")
    end
  end

  describe "a raise taken off, then asked for again" do
    it "doesn't keep the old no: staff can approve it, and the paycheck has the new pay" do
      send_files!(raise_row(avery, "18.00"))
      decline(reason: "Starts in January")
      # An update that still has it is the same ask.
      send_files!(raise_row(avery, "18.00"), notes: "Sending these again")
      expect(row).to include("state" => "declined", "reason" => "Starts in January")

      send_files!
      send_files!(raise_row(avery, "18.00"))
      expect(row["state"]).to eq("waiting")
      import(open_review)
      refused("Still to decide: Avery Sample.")
      get "/api/v1/client/payroll_submission_periods/#{ref}"
      expect(response.parsed_body.dig("data", "submissions", 0, "changes", 0)).not_to have_key("answer")

      approve!
      import!(open_review)
      expect(gross).to eq(774)
    end

    it "doesn't keep the old Set up on their page tick" do
      send_files!(raise_row(avery, "18.00"))
      change_pay!(avery, 17)
      set_up(row)
      send_files!(raise_row(avery, "18.00"), notes: "Sending these again")
      expect(row["state"]).to eq("set_up")

      send_files!
      send_files!(raise_row(avery, "18.00", note: "Eighteen, not seventeen"))
      expect(row["state"]).to eq("waiting")
      import(open_review)
      refused("Still to decide: Avery Sample.")
    end

    it "keeps an approval, so nobody is raised twice" do
      later = raise_row(avery, "18.00", effective_date: "2026-11-30")
      send_files!(later)
      approve!
      send_files!
      send_files!(later)
      expect(row["state"]).to eq("approved")
      expect(approve(row)).to include("ok" => true, "message" => a_string_including("already approved"))
      expect(EmployeeChangeRequest.count).to eq(1)
    end
  end

  describe "a raise partway through a payday with no payroll yet" do
    it "warns the same way, and needs the same acknowledgement" do
      submission = send_files!(raise_row(avery, "18.00", effective_date: "2026-11-09"))
      with_run = row["warnings"].sole
      expect(with_run).to include("code" => "mid_period", "message" => a_string_including("starts partway through the", "Nov 9"))
      submission.period.update!(pay_period: nil)
      run.destroy!

      without_run = row["warnings"].sole
      expect(without_run).to include("code" => "mid_period", "message" => with_run["message"])
      expect(approve(seen_warnings: [])).to include("ok" => false, "message" => a_string_including("different now"))
      expect(Employee.find(avery.id).default_payroll_rate_on(Date.new(2026, 11, 15))).to eq(15)
      approve!
      expect(Employee.find(avery.id).default_payroll_rate_on(Date.new(2026, 11, 15))).to eq(18)
    end
  end

  describe "who asked" do
    let!(:riley) { person("Riley", 15, email: "riley@example.com") }
    before { other_client.update!(email: "riley@example.com") }

    it "keeps the manager who asked, when somebody else sends a later update" do
      send_files!(raise_row(riley, "18.00"))
      as_client(other_client)
      send_files!(raise_row(riley, "18.00"), { kind: "wage_change", employee_id: avery.id, new_wage: "17.00", wage_unit: "hourly", wage_per: "hour", effective_date: "2026-11-02" })
      expect(row(riley)).not_to have_key("refusal")
      approve!(row(riley))
      expect(EmployeeChangeRequest.approved.sole).to have_attributes(requested_by: client, employee: riley)
      approve!(row(avery))
      expect(EmployeeChangeRequest.approved.order(:id).last).to have_attributes(requested_by: other_client, employee: avery)
    end

    it "keeps someone's own raise theirs, when somebody else sends the files again unchanged" do
      first = send_files!(raise_row(riley, "18.00"))
      # Sent before their login was matched to their own record.
      first.update_columns(submitted_by_id: other_client.id)
      send_files!(raise_row(riley, "18.00"), notes: "Sending these again")
      expect(PayrollSubmission.order(:revision).last.submitted_by).to eq(client)
      expect(row(riley)["refusal"]).to include("Riley Client asked for their own raise")
      expect(approve(row(riley))).to include("ok" => false)
      expect(Employee.find(riley.id).default_payroll_rate_on(run.end_date)).to eq(15)

      # Taken off and asked for again by somebody else is a new request.
      send_files!
      send_files!(raise_row(riley, "18.00"))
      approve!(row(riley))
      expect(EmployeeChangeRequest.approved.sole.requested_by).to eq(client)
    end
  end

  describe "hours sent at the old rate" do
    let!(:kitchen) { create(:employee_wage_rate, employee: avery, label: "Kitchen", rate: 15, is_primary: true) }
    let!(:counter) { create(:employee_wage_rate, employee: avery, label: "Counter", rate: 16, is_primary: false) }

    def change(review) = review.dig("client_change_prefill", "rows").sole

    it "follow the raise for the job it moved" do
      send_files!(raise_row(avery, "18.00"), hours_row(avery, "10", kitchen))
      approve!
      review = open_review
      expect(change(review)).to include("wage_rate" => "18.0")
      expect(change(review)).not_to have_key("error")
      import!(review, wage_rate_choices: { avery.id.to_s => kitchen.id })
      expect(gross).to eq(774 + 180)
    end

    it "go up on a draft paycheck that already has them, since the raise moved their job" do
      hours = hours_row(avery, "10", kitchen)
      send_files!(hours)
      import!(open_review, wage_rate_choices: { avery.id.to_s => kitchen.id })
      expect(gross).to eq(645 + 150)
      send_files!(hours, raise_row(avery, "18.00"))
      expect(approve!["message"]).to eq("Avery Sample's raise is approved. Their paycheck was worked out again.")
      expect(gross).to eq(774 + 180)
    end

    it "stop for a look when another job reaches the same rate some other way" do
      send_files!(raise_row(avery, "18.00"), hours_row(avery, "10", counter))
      approve!
      change_pay!(avery, 18, on: "2026-11-03", wage_rates: [ { id: kitchen.id, label: "Kitchen", rate: 18, is_primary: true }, { id: counter.id, label: "Counter", rate: 18, is_primary: false } ])
      review = open_review
      expect(change(review)["error"]).to include("changed")
      import(review, wage_rate_choices: { avery.id.to_s => kitchen.id })
      refused(change(review)["error"])
      expect(paycheck).to be_nil
    end
  end

  describe "vacation staff already approved on the draft paycheck" do
    it "isn't quietly paid at the new rate" do
      leave = { kind: "paid_leave", employee_id: avery.id, hours: "8" }
      send_files!(leave)
      import!(open_review)
      expect(gross).to eq(645 + 120)

      send_files!(leave, raise_row(avery, "18.00"))
      expect(approve!["message"]).to eq("Avery Sample's raise is approved. Their paycheck still has the old pay, because its 8 hours of paid time off were approved at $15.00. " \
        "Check those hours, then calculate payroll again to pay everything at $18.00.")
      expect(paycheck).to have_attributes(pay_rate: 15, pto_hours: 8)
      expect(gross).to eq(765)
      expect(PayrollCompensationImpact.recalculation_required?(paycheck)).to be(true)
    end
  end

  describe "None this payday" do
    it "saved by staff over the client's old None settles the entry" do
      blake = person("Blake", 15)
      job = create(:employee_wage_rate, employee: blake, label: "Cleaning", rate: 15, is_primary: true)
      field = PayrollStandingChange.create!(company: company, employee: blake, employee_wage_rate: job, kind: "extra_hours", required: true, position: 1)
      entry = { kind: "extra_hours", standing_change_id: field.id, employee_id: blake.id, employee_wage_rate_id: job.id }
      send_files!(entry.merge(skipped: true), no_changes: true)
      import!(open_review)
      send_files!(entry.merge(later: true), no_changes: true)
      waiting = -> { PayrollExpectedEntries.new(run.reload).payload[:outstanding] }
      expect(waiting.call).to eq([ "Waiting for Blake Sample's hours" ])

      post "/api/v1/admin/pay_periods/#{run.id}/entry_resolutions", params: { payroll_standing_change_id: field.id, note: "They told us by phone" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(waiting.call).to be_empty
    end
  end

  describe "two staff deciding the same raise" do
    it "tells the second what was really recorded" do
      send_files!(raise_row(avery, "18.00"))
      entry = row
      approve!(entry)
      as_staff(other_staff)
      decline(entry)
      refused("Sam Staff already approved this raise, starting Nov 2, 2026.")
      expect(approve(entry)).to include("ok" => true, "message" => "Sam Staff already approved this raise, starting Nov 2, 2026.")
      expect(EmployeeChangeRequest.sole).to be_approved
    end

    it "says so the other way round, and pays the old rate" do
      send_files!(raise_row(avery, "18.00"))
      entry = row
      decline(entry, reason: "Starts in January")
      expect(response).to have_http_status(:ok), response.body
      as_staff(other_staff)
      expect(approve(entry)).to include("ok" => false, "message" => "Sam Staff already declined this raise: Starts in January")
      import!(open_review)
      expect(gross).to eq(645)
    end
  end
end
