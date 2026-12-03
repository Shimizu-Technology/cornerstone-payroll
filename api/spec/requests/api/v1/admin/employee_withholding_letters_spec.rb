# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee withholding letters", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  include W4ReviewSpecHelpers

  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, hire_date: "2026-01-02", first_name: "Example", last_name: "Cedar", ssn_encrypted: "900-70-0411") }
  let(:actor) { create(:user, role: "org_admin", clerk_id: "clerk_w45_admin", company: company, organization: company.organization) }
  let(:endpoint) { "/api/v1/admin/employees/#{employee.id}/withholding_letters" }
  def headers(user = actor)
    bearer(user.clerk_id, fva: [ 0, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  around do |example|
    travel_to(Time.iso8601("2026-12-03T09:00:00+10:00")) { example.run }
  end

  before do
    load Rails.root.join("db/seeds/tax_configs.rb")
  end

  def data
    JSON.parse(response.body).fetch("data")
  end

  def attributes(**changes)
    {
      agency: "drt", letter_type: "lock_in", letter_date: "2026-09-15", received_on: "2026-10-01",
      begin_on: "2026-11-01", filing_status: "single", reference: "DEMO-W4-A",
      adjustments: { additional_withholding: "20.00" }
    }.merge(changes)
  end

  def record(**changes)
    post endpoint, params: { letter: attributes(**changes) }, headers: headers, as: :json
    expect(response).to have_http_status(:created), response.body
    data
  end

  it "keeps the switch off by default and limits letter creation to staff with configuration access" do
    get endpoint, headers: headers
    expect(response).to have_http_status(:not_found)
    enable_w4_review!(company, actor)
    accountant = create(:user, role: "accountant", clerk_id: "clerk_w45_accountant", company: company, organization: company.organization)

    post endpoint, params: { letter: attributes }, headers: headers(accountant), as: :json
    expect(response).to have_http_status(:forbidden)
    expect(EmployeeWithholdingLetter.count).to eq(0)
  end

  it "appends initial, undated modification and future release elections and exposes active dates" do
    enable_w4_review!(company, actor)
    initial = record
    expect(employee.w4_election_on(Date.new(2026, 11, 1)).employee_withholding_letter_id).to eq(initial["id"])

    modification = record(letter_type: "modification", letter_date: "2026-11-03", received_on: "2026-11-03",
      begin_on: "", reference: "DEMO-W4-B", adjustments: { additional_withholding: "32.00" })
    expect(modification["begin_on"]).to be_nil
    expect(employee.reload.w4_election_on(modification["effective_on"].to_date).additional_withholding).to eq(32)

    release = record(letter_type: "release", letter_date: "2026-11-15", received_on: "2026-11-15",
      begin_on: "2026-12-04", reference: "DEMO-W4-C")
    expect(employee.reload.w4_election_on(Date.new(2026, 12, 3)).source).to eq("agency_lock_in")
    expect(employee.w4_election_on(Date.new(2026, 12, 4))).to have_attributes(
      source: "agency_release", employee_withholding_letter_id: release["id"], filing_status: "single", additional_withholding: 0)
    get endpoint, params: { on: "2026-12-03" }, headers: headers
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
    expect(data).to include("locked" => true)
    get endpoint, params: { on: "2026-12-04" }, headers: headers
    expect(data).to include("locked" => false)
  end

  it "keeps a strictly higher current election, saves a grid and appends a correction" do
    enable_w4_review!(company, actor)
    election = employee.employee_w4_elections.create!(company: company, source: "staff", reason: "Synthetic existing form",
      effective_on: "2026-03-01", w4_signed_on: "2026-03-01", filing_status: "single", additional_withholding: 60)
    initial = record
    expect(initial).to include("outcome" => "current_w4_kept")
    expect(initial.dig("comparison_grid", "result")).to eq("more")
    expect(initial.dig("comparison_grid", "points")).to include([ "0.0", "60.0", "20.0" ])
    expect(employee.employee_w4_elections.where.not(employee_withholding_letter_id: nil)).to be_empty
    expect(employee.reload.w4_election_on(Date.new(2026, 11, 2))).to eq(election)

    correction = record(corrects_letter_id: initial["id"], begin_on: "2026-11-09", reference: "DEMO-W4-FIX",
      adjustments: { additional_withholding: "85.00" })
    expect(employee.reload.w4_election_on(Date.new(2026, 11, 2))).to eq(election)
    expect(employee.w4_election_on(Date.new(2026, 11, 9)).employee_withholding_letter_id).to eq(correction["id"])
  end

  it "creates employee-owned hire tasks and assigns the copy task to the HR owner or named recipient" do
    activation = enable_w4_review!(company, actor)
    allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(true)
    letter = record
    client_task = EmployeeHrTask.find_by!(task_key: W4HrTasks::COPY, source_id: letter["id"])
    expect(client_task).to have_attributes(owner_party: "client", due_on: W4HrTasks.copy_due_on(Date.new(2026, 10, 1)))
    expect(client_task.due_on).to eq(Date.new(2026, 10, 15))

    release = record(letter_type: "release", begin_on: "2026-12-04", copy_owner: "cornerstone")
    expect(EmployeeHrTask.find_by!(task_key: W4HrTasks::COPY, source_id: release["id"]).owner_party).to eq("cornerstone")
    hire_task = W4HrTasks.seed_hire!(company.id, activation.id, "employee_created", employee.id)
    expect(hire_task).to have_attributes(owner_party: "employee", status: "open")
    expect(W4HrTasks.seed_hire!(company.id, activation.id, "employee_created", employee.id)).to eq(hire_task)
  end

  it "carries the letter into a rehire within twelve months and seeds a new employee task" do
    activation = enable_w4_review!(company, actor)
    record
    EmployeeStatusEvent.create!(company: company, employee: employee, event_type: "terminated",
      previous_status: "active", resulting_status: "terminated", source: "operator", effective_date: "2026-11-20")
    rehire = EmployeeStatusEvent.create!(company: company, employee: employee, event_type: "reactivated",
      previous_status: "terminated", resulting_status: "active", source: "operator", effective_date: "2026-12-01")
    expect(W4WithholdingLetterTimeline.new(employee).active_on(rehire.effective_date)).to be_present
    task = W4HrTasks.seed_hire!(company.id, activation.id, "status_event", rehire.id)
    expect(task).to have_attributes(owner_party: "employee", source_id: rehire.id, status: "open")
  end

  it "keeps a lower paper form as rejected evidence without applying it" do
    enable_w4_review!(company, actor)
    record
    manager = create(:user, :with_client_assignment, role: "client", client_access_level: "manager",
      clerk_id: "clerk_w45_client", company: company, organization: company.organization)
    post "/api/v1/client/employees/#{employee.id}/w4_paper_entry", headers: headers(manager), as: :json,
      params: { w4_paper_entry: paper_w4(received_on: "2026-11-28", additional_withholding: "1.00") }

    expect(response).to have_http_status(:created), response.body
    request = EmployeeChangeRequest.w4.find(data["id"])
    expect(request).to be_rejected
    expect(JSON.parse(request.review_notes)).to eq("reason" => "lock_in_decrease")
    expect(employee.employee_w4_elections.where(employee_change_request_id: request.id)).to be_empty
  end

  it "keeps a higher W-4 furnished during the notice window when the lock-in takes effect" do
    enable_w4_review!(company, actor)
    record(begin_on: "2026-11-15")
    higher = employee.employee_w4_elections.create!(company: company, source: "paper", reason: "Synthetic form",
      effective_on: "2026-10-15", w4_signed_on: "2026-10-10", received_on: "2026-10-10",
      filing_status: "single", additional_withholding: 100)
    expect(employee.reload.w4_election_on(Date.new(2026, 11, 20))).to eq(higher)
  end

  it "preserves root order on the same date and excludes all predecessors of a corrected lock-in" do
    enable_w4_review!(company, actor)
    current = employee.employee_w4_elections.create!(company: company, source: "staff", reason: "Synthetic form",
      effective_on: "2026-03-01", w4_signed_on: "2026-03-01", filing_status: "single", additional_withholding: 60)
    initial = record(adjustments: { additional_withholding: "80.00" })
    first_correction = record(corrects_letter_id: initial["id"], reference: "TEST-NEXT",
      adjustments: { additional_withholding: "70.00" })
    corrected = record(corrects_letter_id: first_correction["id"], reference: "TEST-LAST",
      adjustments: { additional_withholding: "40.00" })
    expect(corrected["outcome"]).to eq("current_w4_kept")
    expect(employee.reload.w4_election_on(Date.new(2026, 11, 1))).to eq(current)
    expect(EmployeeHrTask.where(task_key: W4HrTasks::COPY).pluck(:source_id)).to eq([ initial["id"] ])

    release = record(letter_type: "release", reference: "TEST-SAME-DAY", begin_on: "2026-11-01")
    record(corrects_letter_id: corrected["id"], reference: "TEST-ROOT-ORDER")
    expect(employee.reload.w4_election_on(Date.new(2026, 11, 1)).employee_withholding_letter_id).to eq(release["id"])

    post endpoint, params: { letter: attributes(letter_type: "release", corrects_letter_id: release["id"],
      begin_on: "2026-10-15", reference: "TEST-TOO-SOON") }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "retains a system lapse after a valid post-release exempt W-4" do
    enable_w4_review!(company, actor)
    record
    record(letter_type: "release", begin_on: "2026-11-10", reference: "TEST-RELEASE")
    employee.employee_w4_elections.create!(company: company, source: "paper", reason: "Synthetic exempt form",
      effective_on: "2026-11-15", w4_signed_on: "2026-11-12", received_on: "2026-11-12",
      filing_status: "single", withholding_exempt: true, exempt_tax_year: 2026)
    lapse = employee.employee_w4_elections.create!(company: company, source: "system_exempt_lapse",
      reason: "Synthetic exempt lapse", filing_status: "single", effective_on: "2027-02-17")
    expect(employee.reload.w4_election_on(Date.new(2027, 2, 20))).to eq(lapse)
  end

  it "expires a letter received during a separation longer than twelve months" do
    enable_w4_review!(company, actor)
    EmployeeStatusEvent.create!(company: company, employee: employee, event_type: "terminated",
      previous_status: "active", resulting_status: "terminated", source: "operator", effective_date: "2025-10-01")
    record
    rehire = EmployeeStatusEvent.create!(company: company, employee: employee, event_type: "reactivated",
      previous_status: "terminated", resulting_status: "active", source: "operator", effective_date: "2026-12-01")

    expect(W4WithholdingLetterTimeline.new(employee.reload).active_on(rehire.effective_date)).to be_nil
  end

  it "keeps a staff paper form signed before release as invalid and preserves earlier paper retries" do
    enable_w4_review!(company, actor)
    entry = W4PaperEntryService.new(employee: employee, actor: actor, reason: "Synthetic entry", attributes: {})
    values = paper_w4(received_on: "2026-11-20", filing_status: "single", additional_withholding: "70.00").merge(
      w4_signed_on: Date.new(2026, 11, 20), received_on: Date.new(2026, 11, 20), w4_effective_on: Date.new(2026, 11, 20))
    initial_paper = employee.employee_w4_elections.create!(company: company, source: "paper", reason: "Synthetic prior paper",
      filing_status: "single", effective_on: "2026-11-05", w4_signed_on: "2026-11-05", received_on: "2026-11-05")
    replay = W4PaperEntryService::PreparedEntry.new(election_attrs: values, original: nil, final_reason: nil,
      replayed_election: initial_paper, target_pay_date: nil)
    record
    record(letter_type: "release", begin_on: "2026-12-01", reference: "TEST-RELEASE")
    expect(entry.persist!(replay)).to eq(initial_paper)

    prepared = replay.with(replayed_election: nil, target_pay_date: Date.new(2026, 12, 2))
    result = entry.persist!(prepared)
    expect(result).to be_rejected
    expect(JSON.parse(result.review_notes)).to include("reason" => "lock_in_release_requires_new_form")
    expect(employee.reload.w4_election_on(Date.new(2026, 12, 2)).source).to eq("agency_release")
  end

  it "uses the recorded agency terms if a retained W-4 falls below the floor at a later pay frequency" do
    enable_w4_review!(company, actor)
    retained = employee.employee_w4_elections.create!(company: company, source: "staff", reason: "Synthetic current form",
      effective_on: "2026-03-01", w4_signed_on: "2026-03-01", filing_status: "single", additional_withholding: 110)
    letter = record(adjustments: { w4_step4a_other_income: "7000.00" })
    expect(letter["outcome"]).to eq("current_w4_kept")
    expect(employee.reload.w4_election_on(Date.new(2026, 11, 2))).to eq(retained)

    pay_date = Date.new(2026, 12, 1)
    allow(employee).to receive(:payroll_compensation_on).with(pay_date).and_return(double(pay_frequency: "monthly"))
    floor = employee.w4_election_on(pay_date)
    expect(floor).to be_readonly
    expect(floor).to have_attributes(source: "agency_lock_in", w4_step4a_other_income: 7000, additional_withholding: 0)
    expect(floor.derived_letter_provenance).to eq("withholding_letter_id" => letter["id"])
    expect(employee.employee_w4_elections.where.not(employee_withholding_letter_id: nil)).to be_empty
  end

  it "refuses malformed dates and adjustment types at the letter endpoints" do
    enable_w4_review!(company, actor)
    get endpoint, params: { on: [ "2026-11-01" ] }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)

    post endpoint, params: { letter: attributes(adjustments: { additional_withholding: false }) }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(EmployeeWithholdingLetter.count).to eq(0)
  end

  it "refuses an SSN-shaped reference and does not create a task" do
    enable_w4_review!(company, actor)
    post endpoint, params: { letter: attributes(reference: "900-70-0001") }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(EmployeeWithholdingLetter.count).to eq(0)
    expect(EmployeeHrTask.where(task_key: W4HrTasks::COPY)).to be_empty
  end
end
