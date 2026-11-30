# frozen_string_literal: true

require "rails_helper"
require "csv"

# The client hours workbook is checked at upload under the client company's
# TenantScope. With every protected table forced and the runtime role in
# place, another client's Employee ID must look exactly like an ID that does
# not exist: no foreign name in the reply and no saved file.
RSpec.describe "Client hours workbook upload with forced RLS", :rls, type: :request do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Upload Fixture Co", pay_frequency: "biweekly",
      payroll_intake_source_types: [ "cornerstone_workbook" ], payroll_intake_primary_portal_source: "cornerstone_workbook")
  end
  let!(:other_company) { create(:company, organization: organization, name: "Neighbor Fixture Co") }
  let!(:staff) { create(:user, organization: organization, company: company, role: "admin") }
  let!(:client_user) do
    create(:user, organization: organization, company: company, role: "client").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let!(:workweek) do
    TenantScope.as_system(reason: "Fixture") do
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: staff, confirmed_at: Time.current, notes: "Confirmed Sunday workweek")
    end
  end
  let!(:pay_period) do
    TenantScope.as_system(reason: "Fixture") do
      create(:pay_period, company: company, company_workweek: workweek, start_date: Date.new(2026, 6, 14),
        end_date: Date.new(2026, 6, 27), pay_date: Date.new(2026, 7, 3), status: "draft")
    end
  end
  let!(:employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, first_name: "Own", last_name: "Worker") } }
  let!(:foreign_employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: other_company, first_name: "Foreignname", last_name: "Hiddenperson") } }
  let(:stored_objects) { {} }
  let(:ref) { "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}" }

  before do
    entries = stored_objects
    storage = Object.new
    storage.define_singleton_method(:upload) { |key, data, **| entries[key] = data }
    storage.define_singleton_method(:delete) { |key| entries.delete(key) }
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow_any_instance_of(Api::V1::Client::PayrollSubmissionPeriodsController).to receive(:current_user).and_return(client_user)
    allow_any_instance_of(Api::V1::Client::PayrollSubmissionPeriodsController).to receive(:current_company_id).and_return(company.id)
    enforce_as_runtime_role!
  end

  def upload_with(employee_id)
    rows = CSV.generate do |csv|
      csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
      csv << [ employee.id, "Own Worker", "40", "40", *Array.new(12, "") ]
      csv << [ employee_id, "Someone", "10", "10", *Array.new(12, "") ]
    end
    post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
         params: { payroll_workbook: portal_hours_upload(rows, period: pay_period), no_changes: "true", changes: "[]" }
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")
    response
  end

  it "answers a foreign Employee ID exactly like one that doesn't exist, with no foreign name and no saved file" do
    missing_id = foreign_employee.id + 100_000
    foreign = upload_with(foreign_employee.id)
    missing = upload_with(missing_id)

    foreign_problems = foreign.parsed_body.dig("details", "payroll_workbook")
    expect(foreign_problems).to include(a_string_starting_with("Row 3 (Someone): Employee ID #{foreign_employee.id} isn't on your Cornerstone employee list."))
    normalize = ->(body) { body.parsed_body.dig("details", "payroll_workbook").map { |line| line.gsub(/\b(#{foreign_employee.id}|#{missing_id})\b/, "ID") } }
    expect(normalize.call(foreign)).to eq(normalize.call(missing))
    expect(foreign.parsed_body["error"]).to eq(missing.parsed_body["error"])
    expect(foreign.body).not_to include("Foreignname", "Hiddenperson", other_company.name)

    expect(stored_objects).to be_empty
    TenantScope.as_system(reason: "Verify nothing was saved") do
      expect(PayrollSubmission.where(company_id: company.id)).to be_empty
      expect(ClientDocument.where(company_id: company.id)).to be_empty
    end
  end
end
