# frozen_string_literal: true

require "rails_helper"

# The cutover-day case end to end: go-live copies an unconfirmed hourly
# profile effective Sunday Dec 27, 2026, the day it is reviewed with no pay
# period open. A replacement could start no earlier than Jan 3, so the only
# way to cover Dec 27 is to confirm the copy where it stands.
RSpec.describe "Confirming a go-live copy in place", type: :request do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:cutover) { Date.new(2026, 12, 27) } # Sunday; workweeks start Sunday.
  let(:organization) { create(:organization) }
  let(:source_company) { create(:company, organization:, name: "Synthetic predecessor") }
  let(:company) { native_pay_company!(organization:) }
  let(:operator) { create(:user, company:, organization:, role: "super_admin", name: "Sol Operator") }
  let(:setup) { native_pay_setup!(company, operator) }
  let(:batch) do
    create(:historical_import_batch, company:, status: "locked").tap do |record|
      create(:historical_client_bootstrap, company:, historical_import_batch: record, status: "applied")
    end
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 27, 9)
    source_company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 1, 4), pay_date_rule: "days_after_period_end", pay_date_offset_days: 5,
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: operator, confirmed_at: Time.current, notes: "Employer confirmed schedule")
    source_company.company_workweeks.create!(starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: operator, confirmed_at: Time.current, notes: "Employer confirmed workweek")
    company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "manual", pay_date_rule: "manual",
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1), source: "legacy_system_default", confirmation_status: "needs_confirmation")
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_user).and_return(operator)
  end

  after { travel_back }

  it "copies the profile unconfirmed, offers to confirm it in place, and then the worksheet and readiness both accept it" do
    # The client already ran payroll here before the go-live review (a
    # parallel comparison), so new runs aren't held for the YTD bridge.
    TenantScope.with_company(company.id) do
      create(:pay_period, company:, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 17), status: "draft", parallel_run: true)
    end
    worker = native_pay_employee!(company, operator, setup[:group], first_name: "Ana", pay_rate: 20)
    source = create(:employee, company: source_company, department: create(:department, company: source_company),
      first_name: "Ana", last_name: "Cook", employment_type: "hourly", pay_rate: 20, hire_date: Date.new(2026, 1, 5),
      ssn_encrypted: worker.ssn_digits)
    create(:employee_work_profile, employee: source, effective_on: Date.new(2026, 1, 5), confirmation_status: "needs_confirmation",
      confirmed_by: nil, confirmed_at: nil)

    review = PayrollGoLiveSetupTransferService.preview!(company:, source_company:, batch:, effective_on: cutover, actor: operator)
    expect(review.validation_errors).to be_empty
    PayrollGoLiveSetupTransferService.apply!(review:, actor: operator, acknowledgement: PayrollGoLiveSetupTransferService::ACKNOWLEDGEMENT)

    copy = worker.employee_work_profiles.find_by!(effective_on: cutover)
    expect(copy).to have_attributes(confirmation_status: "needs_confirmation", source: "production_migration", ends_on: nil)
    expect(PayrollGoLiveReadiness.new(review.reload).facts.fetch("work_profile_gaps")).to eq(1)

    row = WorkProfileReviewRows.new(company:, employees: [ worker.reload ]).rows.first
    expect(row).to include(status: "needs_confirmation", fixable: true, mode: "confirm_existing", profile_id: copy.id,
      suggested_effective_on: cutover)

    post "/api/v1/admin/employee_work_profile_reviews/confirm", as: :json, params: {
      rows: [ { employee_id: worker.id, mode: "confirm_existing", profile_id: copy.id, expected_current_profile_id: copy.id,
        work_profile: { overtime_status: "nonexempt" } } ]
    }
    expect(response).to have_http_status(:ok)
    expect(copy.reload).to have_attributes(effective_on: cutover, confirmation_status: "confirmed", confirmed_by_id: operator.id)

    # The worksheet prices the cutover days instead of suppressing them.
    # Before go-live approval, payroll runs as a parallel comparison.
    period = TenantScope.with_company(company.id) do
      create(:pay_period, company:, start_date: cutover, end_date: Date.new(2027, 1, 9), pay_date: Date.new(2027, 1, 14),
        status: "draft", parallel_run: true)
    end
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 31, 9)
    approved_native_shifts!(company:, employee: worker, admin: operator, setup:, dates: [ cutover, cutover + 1, cutover + 2 ])
    authorize_native_pay!(company, operator, starts_on: cutover)
    preview = project_native_time!(company, operator, period).fetch("employees").find { |entry| entry["employee_id"] == worker.id }
    expect(preview.dig("pay_preview", "rate_profile_status")).not_to eq("unconfirmed_work_profile")
    expect(preview.dig("pay_preview", "rate_profile_status")).to eq("verified_single_rate")

    readiness = PayrollGoLiveReadiness.new(review.reload)
    expect(readiness.facts.fetch("work_profile_gaps")).to eq(0)
    expect(readiness.blockers).not_to include("Confirm every active worker's work profile from the go-live date on the Work profiles page")
  end
end
