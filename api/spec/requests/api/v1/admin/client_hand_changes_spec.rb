# frozen_string_literal: true

require "rails_helper"

# Deductions and direct deposit the client asked for: staff set them up on the
# person's page and tick Done here.
RSpec.describe "Client changes staff set up by hand", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:client) { create(:user, company: company, organization: org, role: "client", created_at: 1.year.ago) }
  let(:staff) { create(:user, company: company, organization: org, role: "accountant", created_at: 1.year.ago, name: "Sam Staff") }
  let(:worker) { create(:employee, company: company, first_name: "Avery", last_name: "Sample") }
  let(:deposit) { { kind: "direct_deposit_addition", employee_id: worker.id } }
  let(:insurance) { { kind: "deduction", employee_id: worker.id, deduction_action: "stop", description: "Insurance" } }
  let!(:schedule) { manual_biweekly_schedule!(company) }
  let!(:run) { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }
  let(:url) { "/api/v1/admin/payroll_submission_periods/2026-11-02_2026-11-15" }

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    [ staff, client ].each { |user| create(:company_assignment, user: user, company: company) }
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client, company)
    as_staff
  end
  after { travel_back }

  def as_staff(user = staff, target = company)
    stub_portal_user(Api::V1::Admin::PayrollSubmissionPeriodsController, user, target)
  end

  def send_files(*rows, **params)
    post "/api/v1/client/payroll_submission_periods/2026-11-02_2026-11-15/submissions",
      params: { revel_payroll: synthetic_pdf, workbook_choice: "none", no_changes: false, changes: rows.to_json }.merge(params)
    expect(response).to have_http_status(:created), response.body
  end

  def changes
    get url
    response.parsed_body.dig("data", "hand_changes")
  end

  def mark(key, done: true) = post("#{url}/mark_change", params: { key: key, done: done }, as: :json)

  it "ticks one change done once, says who did it, and can take the tick off" do
    send_files(deposit, insurance)
    expect(changes).to match([ a_hash_including("kind" => "direct_deposit_addition", "employee_name" => "Avery Sample", "done" => false),
      a_hash_including("kind" => "deduction", "deduction_action" => "stop", "description" => "Insurance", "done" => false) ])
    key = changes.first["key"]
    expect { 2.times { mark(key) } }.to change { AuditLog.where(action: PayrollSubmissions::HandChanges::DONE).count }.by(1)
    expect(response).to have_http_status(:ok), response.body
    expect(changes.pluck("done")).to eq([ true, false ])
    expect(changes.first).to include("done_by" => "Sam Staff", "done_at" => be_present)
    mark(key, done: false)
    expect(changes.pluck("done")).to eq([ false, false ])
  end

  it "keeps the tick when the client sends the same change again, and drops it when the change is different" do
    send_files(deposit, insurance)
    changes.pluck("key").each { |key| mark(key) }
    old_key = changes.last["key"]
    send_files(insurance.merge(description: "Dental insurance"), deposit, based_on_revision: 1)
    expect(changes.to_h { |row| [ row["kind"], row["done"] ] }).to eq("deduction" => false, "direct_deposit_addition" => true)
    mark(old_key)
    expect(response).to have_http_status(:conflict)
  end

  it "keeps the ticks from clients, employees and other companies" do
    send_files(deposit)
    key = changes.sole["key"]
    get "/api/v1/client/payroll_submission_periods/2026-11-02_2026-11-15"
    expect(response.parsed_body["data"]).not_to have_key("hand_changes")

    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    worker_login = create(:user, company: company, organization: org, role: "employee")
    [ client, viewer, worker_login ].each do |user|
      as_staff(user)
      mark(key)
      expect(response).to have_http_status(:forbidden)
    end
    other = create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ])
    create(:company_assignment, user: staff, company: other)
    as_staff(staff, other)
    post "/api/v1/admin/payroll_submission_periods/#{PayrollSubmissionPeriod.sole.id}/mark_change", params: { key: key, done: true }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(AuditLog.where(action: PayrollSubmissions::HandChanges::DONE)).to be_empty
  end
end
