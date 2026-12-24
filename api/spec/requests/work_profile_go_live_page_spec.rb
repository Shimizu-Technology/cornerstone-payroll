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

  it "goes back to the ordinary window once the go-live review is approved" do
    review = go_live_review!(Date.new(2026, 10, 1))
    review.update_columns(status: "approved", approved_at: Time.current)

    expect(list).to include("coverage_start" => "2026-12-20", "go_live_effective_on" => nil)
  end
end
