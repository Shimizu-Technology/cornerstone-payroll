# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §7, §12: a real scheduled loan run,
# calculated and committed through PR 2, posted by PostEmployeePayStubsJob and
# read back through the employee app and AIRE. Synthetic data only.
RSpec.describe "Scheduled loan notes from a real run through stub posting", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:stored) { {} }
  let(:storage) do
    instance_double(R2StorageService).tap do |service|
      allow(service).to receive(:upload) { |key, io, **| stored[key] = io.respond_to?(:read) ? io.read : io }
      allow(service).to receive(:download) { |key| stored.fetch(key) }
      allow(service).to receive(:delete) { |key| stored.delete(key) }
    end
  end

  before { allow(R2StorageService).to receive(:new).and_return(storage) }

  it "posts the short-payment note and serves it to the employee app, while AIRE JSON stays without notes" do
    ensure_verified_test_tax_years(2026)
    company = create(:company, name: "Sample Posting Co")
    admin = create(:user, company: company, role: "admin", name: "Sample Admin")
    attributes = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2020, 1, 1))
    attributes[:employee_portal_enabled] = true
    attributes[:options] = attributes.fetch(:options).merge(
      "payday" => { "non_business_day_rule" => "no_shift", "calendar" => "fed_and_guam" },
      "employee_portal" => { "features" => { "stubs" => true } }
    )
    ClientOperatingProfile.create!(attributes)
    create(:company_pay_schedule, company: company, confirmed_by: admin, effective_on: Date.new(2026, 1, 1),
      frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "days_after_period_end", pay_date_offset_days: 0)
    turn_on_loan_schedules!(company, admin)
    activate_employee_app!(company, actor: admin)

    employee = create(:employee, company: company, first_name: "Casey", last_name: "Sample", pay_rate: 25)
    worker = create(:user, role: :portal_employee, company: company, clerk_id: "user_casey_loan_pipeline")
    link = EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active")
    source = create(:time_tracking_source, company: company, source_type: "aire_services", shared_secret: "aire-pipeline-secret")
    worker_uuid = SecureRandom.uuid
    TimeTrackingEmployeeMapping.create!(company: company, time_tracking_source: source, employee: employee,
      source_user_id: "aire-#{employee.id}", source_user_uuid: worker_uuid)
    truck = legacy_scheduled_loan!(employee, actor: admin, name: "Truck loan", amount: 100, balance: 1_000)

    commit_run!(calculate_run!(regular_run!(company, "2026-11-01", "2026-11-15", "2026-11-15"), [ employee ]), admin)
    nov30 = commit_run!(calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30"), [ employee ],
      named: { employee => { truck => 60 } }), admin)
    item = nov30.payroll_items.sole
    expect(loan_row(nov30, employee, truck)).to eq(60)

    travel_to(nov30.committed_at + 1.minute) { PostEmployeePayStubsJob.perform_now(company.id) }
    document = EmployeeDocument.find_by!(payroll_item: item, status: "posted")
    posted_text = PDF::Reader.new(StringIO.new(stored.fetch(document.storage_key))).pages.map(&:text).join("\n")
    expect(posted_text).to include("$60.00 of $100.00 taken; $40.00 carries to your next scheduled payday")

    get "/api/v1/employee/statements/#{document.id}",
      headers: bearer("user_casey_loan_pipeline").merge("X-Employee-Link-Id" => link.id.to_s)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["loan_notes"]).to eq([
      {
        "employee_loan_id" => truck.id,
        "loan_name" => "Truck loan",
        "deduction_label" => "Truck loan",
        "kind" => "deduction",
        "lines" => [ "$60.00 of $100.00 taken; $40.00 carries to your next scheduled payday" ]
      }
    ])

    get "/api/v1/integrations/time_payroll/workers/#{worker_uuid}/statements/#{item.id}",
      headers: { "X-Shared-Secret" => "aire-pipeline-secret" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).not_to have_key("loan_notes")
    expect(response.parsed_body["deductions"]).to include({ "label" => "Truck loan", "amount" => "60.00", "ytd" => "60.00" })
  end
end
