# frozen_string_literal: true

require "rails_helper"

# While a go-live review is applied but not approved, the Work profiles page
# uses the same inputs as go-live readiness: coverage from the go-live date
# (even mid-workweek) and parallel runs as open periods. Each case goes
# through the page's list, its confirm action, and then readiness.
RSpec.describe "Work profiles page during a go-live", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:source_company) { create(:company, organization: company.organization) }
  let(:manager) { create(:user, company: company, organization: company.organization, role: :manager, name: "Mara Manager") }
  let(:blocker) { "Confirm every active worker's work profile from the go-live date on the Work profiles page" }

  around { |example| travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 24, 10)) { example.run } }

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_user).and_return(manager)
  end

  def go_live_review!(effective_on)
    PayrollGoLiveReview.create!(
      company: company, source_company: source_company,
      historical_import_batch: create(:historical_import_batch, company: company, status: "locked"),
      effective_on: effective_on, plan_digest: "c" * 64, status: "setup_applied", setup_applied_at: Time.current,
      attestations: {}, validation_errors: []
    )
  end

  def worker!(name)
    create(:employee, company: company, department: nil, first_name: name, last_name: "Synthetic",
      employment_type: "hourly", hire_date: Date.new(2026, 1, 5))
  end

  def unconfirmed
    { confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil, source: "production_migration" }
  end

  def list
    get "/api/v1/admin/employee_work_profile_reviews"
    expect(response).to have_http_status(:ok)
    response.parsed_body["data"]
  end

  def confirm_rows!(rows)
    post "/api/v1/admin/employee_work_profile_reviews/confirm", as: :json, params: {
      rows: rows.map do |row|
        { employee_id: row["employee_id"], mode: row["mode"], profile_id: row["profile_id"],
          expected_current_profile_id: row.dig("current_profile", "id"), work_profile: { overtime_status: "nonexempt" } }
      end
    }
  end

  def readiness(review)
    PayrollGoLiveReadiness.new(review.reload)
  end

  it "covers a past go-live date, including a copy a later replacement already closed (Oct 1, reviewed Dec 24)" do
    review = go_live_review!(Date.new(2026, 10, 1))
    open_copy_worker = worker!("Opal")
    open_copy = create(:employee_work_profile, employee: open_copy_worker, effective_on: Date.new(2026, 10, 1), **unconfirmed)
    replaced_worker = worker!("Rhea")
    ended_copy = create(:employee_work_profile, employee: replaced_worker, effective_on: Date.new(2026, 10, 1),
      ends_on: Date.new(2026, 12, 19), **unconfirmed)
    replacement = create(:employee_work_profile, employee: replaced_worker, effective_on: Date.new(2026, 12, 20), confirmed_by: manager)
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(2)

    data = list
    expect(data).to include("coverage_start" => "2026-10-01", "go_live_effective_on" => "2026-10-01")
    rows = data["rows"].index_by { |row| row["employee_id"] }
    expect(rows.fetch(open_copy_worker.id)).to include("status" => "needs_confirmation", "fixable" => true,
      "mode" => "confirm_existing", "profile_id" => open_copy.id, "suggested_effective_on" => "2026-10-01")
    # Not "confirmed" just because the open replacement is: Oct 1 to Dec 19
    # is still unconfirmed, and the ended copy is offered in place.
    expect(rows.fetch(replaced_worker.id)).to include("status" => "needs_confirmation", "fixable" => true,
      "mode" => "confirm_existing", "profile_id" => ended_copy.id)
    expect(rows.fetch(replaced_worker.id).dig("current_profile", "id")).to eq(replacement.id)

    confirm_rows!(rows.values_at(open_copy_worker.id, replaced_worker.id))

    expect(response).to have_http_status(:ok)
    expect(open_copy.reload).to have_attributes(effective_on: Date.new(2026, 10, 1), confirmation_status: "confirmed")
    expect(ended_copy.reload).to have_attributes(effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2026, 12, 19),
      confirmation_status: "confirmed")
    expect(list["rows"].map { |row| row["status"] }.uniq).to eq([ "confirmed" ])
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(0)
    expect(readiness(review).blockers).not_to include(blocker)
  end

  it "requires nothing before a Thursday go-live date and offers the copy in place" do
    review = go_live_review!(Date.new(2026, 12, 24)) # Thursday; Sunday workweeks start Dec 20.
    copy_worker = worker!("Thea")
    copy = create(:employee_work_profile, employee: copy_worker, effective_on: Date.new(2026, 12, 24), **unconfirmed)
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)

    data = list
    expect(data["coverage_start"]).to eq("2026-12-24")
    row = data["rows"].find { |entry| entry["employee_id"] == copy_worker.id }
    expect(row).to include("fixable" => true, "mode" => "confirm_existing", "profile_id" => copy.id)
    expect(row["status_reason"]).not_to match(/Dec 20/)

    confirm_rows!([ row ])

    expect(response).to have_http_status(:ok)
    expect(copy.reload.confirmation_status).to eq("confirmed")
    expect(list["rows"].find { |entry| entry["employee_id"] == copy_worker.id }["status"]).to eq("confirmed")
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(0)
  end

  it "replaces an older profile from the start of a mid-workweek go-live's workweek, and confirms the go-live copy in place" do
    review = go_live_review!(Date.new(2026, 10, 1)) # Thursday; its Sunday workweek starts Sep 27.
    older_worker = worker!("Orin")
    older = create(:employee_work_profile, employee: older_worker, effective_on: Date.new(2026, 1, 5), **unconfirmed)
    copy_worker = worker!("Cora")
    copy = create(:employee_work_profile, employee: copy_worker, effective_on: Date.new(2026, 10, 1), **unconfirmed)
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(2)

    rows = list["rows"].index_by { |row| row["employee_id"] }
    expect(rows.fetch(older_worker.id)).to include("fixable" => true, "mode" => "replace", "profile_id" => nil,
      "suggested_effective_on" => "2026-09-27")
    expect(rows.fetch(older_worker.id).dig("suggestion", "effective_on")).to eq("2026-09-27")
    expect(rows.fetch(copy_worker.id)).to include("fixable" => true, "mode" => "confirm_existing", "profile_id" => copy.id,
      "suggested_effective_on" => "2026-10-01")

    post "/api/v1/admin/employee_work_profile_reviews/confirm", as: :json, params: {
      rows: rows.values_at(older_worker.id, copy_worker.id).map do |row|
        attributes = row["mode"] == "replace" ? row["suggestion"].except("source").merge("source" => "operator_confirmed") : { overtime_status: "nonexempt" }
        { employee_id: row["employee_id"], mode: row["mode"], profile_id: row["profile_id"],
          expected_current_profile_id: row.dig("current_profile", "id"), work_profile: attributes }
      end
    }

    expect(response).to have_http_status(:ok), response.body
    expect(older.reload.ends_on).to eq(Date.new(2026, 9, 26))
    expect(older_worker.employee_work_profiles.find_by!(ends_on: nil)).to have_attributes(effective_on: Date.new(2026, 9, 27),
      confirmation_status: "confirmed")
    expect(copy.reload).to have_attributes(effective_on: Date.new(2026, 10, 1), confirmation_status: "confirmed")
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(0)
  end

  # A replacement from Sep 27 would put a second salary profile inside the
  # open parallel run's workweeks, so the row falls back to confirming the
  # older profile in place. Sep 16-29 ends before the Thursday Oct 1
  # go-live; Sep 21-Oct 4 straddles it.
  [
    [ Date.new(2026, 9, 16), Date.new(2026, 9, 29) ],
    [ Date.new(2026, 9, 21), Date.new(2026, 10, 4) ]
  ].each do |period_start, period_end|
  it "confirms an older salary profile in place when a replacement from Sep 27 would split the open #{period_start.strftime('%b %-d')}-#{period_end.strftime('%b %-d')} parallel run" do
    review = go_live_review!(Date.new(2026, 10, 1)) # Thursday; its workweek starts Sep 27.
    build(:pay_period, company: company, start_date: period_start, end_date: period_end,
      pay_date: period_end + 3.days, status: "draft", parallel_run: true).tap { |pay_period| pay_period.save!(validate: false) }
    worker = create(:employee, :salary, company: company, department: nil, first_name: "Saul", last_name: "Synthetic",
      hire_date: Date.new(2026, 1, 5))
    older = create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 1, 5), **unconfirmed)
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)

    row = list["rows"].find { |entry| entry["employee_id"] == worker.id }
    expect(row).to include("fixable" => true, "mode" => "confirm_existing", "profile_id" => older.id,
      "suggested_effective_on" => "2026-01-05")

    post "/api/v1/admin/employee_work_profile_reviews/confirm", as: :json, params: {
      rows: [ { employee_id: worker.id, mode: "confirm_existing", profile_id: older.id, expected_current_profile_id: older.id,
        work_profile: { overtime_status: "exempt", exemption_category: "administrative",
          exemption_reason: "Confirmed exempt administrative duties" } } ]
    }

    expect(response).to have_http_status(:ok), response.body
    expect(worker.employee_work_profiles.count).to eq(1)
    expect(older.reload).to have_attributes(effective_on: Date.new(2026, 1, 5), confirmation_status: "confirmed")
    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(0)
  end
  end

  describe "readiness looks only at its own window" do
    let!(:review) { go_live_review!(Date.new(2026, 10, 1)) } # Through today, Dec 24; no pay period is open.

    def salaried_split!(name, ends_on)
      worker = create(:employee, :salary, company: company, department: nil, first_name: name, last_name: "Synthetic",
        hire_date: Date.new(2026, 1, 5))
      create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 1), ends_on: ends_on)
      create(:employee_work_profile, employee: worker, effective_on: ends_on + 1.day, notes: "Raise mid-workweek")
      worker
    end

    it "doesn't block on a salary change scheduled mid-workweek after the window, though the page still flags it" do
      worker = salaried_split!("Fern", Date.new(2027, 3, 3)) # Wed Mar 3 to Thu Mar 4, 2027.

      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(0)
      expect(readiness(review).blockers).not_to include(blocker)
      row = list["rows"].find { |entry| entry["employee_id"] == worker.id }
      expect(row).to include("fixable" => false)
      expect(row["status_reason"]).to match(/split the workweek of Feb 28, 2027/)
    end

    it "still blocks on a mid-workweek salary change inside the window" do
      salaried_split!("Gale", Date.new(2026, 12, 16)) # Wed Dec 16 to Thu Dec 17.

      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)
      expect(readiness(review).blockers).to include(blocker)
    end

    it "counts a split workweek that only partly overlaps the window" do
      salaried_split!("Hale", Date.new(2026, 12, 25)) # Fri Dec 25 to Sat Dec 26; the workweek starts Sun Dec 20.

      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)
    end
  end

  it "ignores a split before a rehire date on the page, as readiness does" do
    review = go_live_review!(Date.new(2026, 10, 1))
    # Rehired Nov 15; an earlier stint left a salary split mid-workweek on
    # Wed Oct 14 / Thu Oct 15, before anything this worker needs covered.
    worker = create(:employee, :salary, company: company, department: nil, first_name: "Remy", last_name: "Synthetic",
      hire_date: Date.new(2026, 11, 15))
    create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2026, 10, 14))
    create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 15), notes: "Rehire terms")

    expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(0)
    row = list["rows"].find { |entry| entry["employee_id"] == worker.id }
    expect(row).to include("status" => "confirmed")
    expect(row["status_reason"].to_s).not_to match(/split the workweek/)
  end

  it "goes back to the ordinary window once the go-live review is approved" do
    review = go_live_review!(Date.new(2026, 10, 1))
    review.update_columns(status: "approved", approved_at: Time.current)

    expect(list).to include("coverage_start" => "2026-12-20", "go_live_effective_on" => nil)
  end

  # A Dec 16-29 parallel comparison run is the open pay period during the
  # go-live, so the page and readiness both read it (the successor runs only
  # parallel runs until approval). Each change falls on Sunday Dec 20, a
  # workweek boundary, so no workweek is split; payroll still refuses it.
  describe "a work profile change inside the open pay period" do
    let!(:review) { go_live_review!(Date.new(2026, 10, 1)) }
    let!(:period) do
      CompanyWorkweek.create!(company: company, effective_on: Date.new(2020, 1, 1), starts_on_weekday: 0, starts_at_minutes: 0,
        timezone: "Pacific/Guam", confirmation_status: "confirmed", confirmed_by: manager, confirmed_at: Time.current,
        notes: "Sunday legal workweek fixture")
      # The YTD bridge isn't what this checks.
      build(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 29),
        pay_date: Date.new(2027, 1, 2), status: "draft", parallel_run: true).tap { |pay_period| pay_period.save!(validate: false) }
    end
    let(:hold) { /changes inside the open pay period \(Dec 16, 2026 to Dec 29, 2026\)/ }

    def salaried!(name)
      create(:employee, :salary, company: company, department: nil, first_name: name, last_name: "Synthetic",
        hire_date: Date.new(2026, 1, 5))
    end

    def row_for(employee)
      list["rows"].find { |row| row["employee_id"] == employee.id }
    end

    it "counts two confirmed salary profiles changing on a workweek boundary, as the page and salary allocation do" do
      worker = salaried!("Sela")
      create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2026, 12, 19))
      create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 12, 20), notes: "Raise on Dec 20")

      expect(row_for(worker)).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row_for(worker)["status_reason"]).to match(hold).and match(/a salaried worker/)
      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)
      expect(readiness(review).blockers).to include(blocker)

      item = create(:payroll_item, :salary, company: company, employee: worker, pay_period: period)
      expect { PayrollTimeAllocationService.new(payroll_item: item).prepare! }
        .to raise_error(PayrollTimeAllocationService::Error, /More than one salary work profile/)
    end

    # With clocked time on both sides it is held:
    # spec/requests/work_profile_worked_time_hold_spec.rb.
    it "doesn't hold an hourly-to-contractor change on a workweek boundary with no clocked time in the period" do
      worker = create(:employee, company: company, department: nil, first_name: "Cato", last_name: "Synthetic",
        employment_type: "contractor", hire_date: Date.new(2026, 1, 5))
      build(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2026, 12, 19),
        pay_basis: "hourly", overtime_status: "nonexempt").save!(context: EmployeeWorkProfile::CLOSE_FOR_REPLACEMENT)
      create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 12, 20))

      expect(row_for(worker)).to include("status" => "confirmed")
      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(0)
    end

    it "holds a salary profile change in the period up front instead of offering to confirm the later profile" do
      worker = salaried!("Iris")
      create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2026, 12, 19))
      pending_profile = create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 12, 20), **unconfirmed)

      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false, "mode" => "replace", "profile_id" => nil,
        "suggestion" => nil)
      expect(row["status_reason"]).to match(hold).and match(/a salaried worker/)
      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)

      # What the page refused to offer: confirmed anyway, payroll still holds it.
      pending_profile.update!(confirmation_status: "confirmed", confirmed_by: manager, confirmed_at: Time.current)
      expect(row_for(worker)).to include("fixable" => false)
      expect(row_for(worker)["status_reason"]).to match(hold)
      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)
    end

    it "holds two unconfirmed salary profiles changing on a boundary, so confirming the first can't leave the second stuck" do
      worker = salaried!("Juno")
      first = create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2026, 12, 19),
        **unconfirmed)
      second = create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 12, 20), **unconfirmed)

      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false, "mode" => "replace", "profile_id" => nil)
      expect(row["status_reason"]).to match(hold).and match(/a salaried worker/)
      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)

      # Confirming either one anyway still leaves the same hold, on both.
      [ first, second ].each { |profile| profile.update!(confirmation_status: "confirmed", confirmed_by: manager, confirmed_at: Time.current) }
      expect(row_for(worker)).to include("fixable" => false)
      expect(row_for(worker)["status_reason"]).to match(hold)
      expect(readiness(review).facts.fetch("work_profile_gaps")).to eq(1)
    end

    it "still offers confirm-in-place when nothing would be held afterwards" do
      worker = worker!("Hana")
      create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2026, 12, 19))
      pending_profile = create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 12, 20), **unconfirmed)

      expect(row_for(worker)).to include("fixable" => true, "mode" => "confirm_existing", "profile_id" => pending_profile.id)
    end
  end
end
