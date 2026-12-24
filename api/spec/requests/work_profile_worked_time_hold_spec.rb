# frozen_string_literal: true

require "rails_helper"

# The open-period holds, read the way payroll reads them:
# - hourly and contractor time is held only when worked days fall under both
#   profiles (the hours worksheet's unsupported_pay_basis reads worked
#   entries, not every profile in the period);
# - the salary rule uses the period's pinned workweek, as salary time
#   allocation does (PayPeriod#resolved_company_workweek).
# Each case goes through the Work profiles page and go-live readiness.
RSpec.describe "Work profile holds inside the open pay period", type: :request do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:blocker) { "Confirm every active worker's work profile from the go-live date on the Work profiles page" }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 24, 10)) { example.run } }

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_user).and_return(admin)
  end

  def go_live_review!
    TenantScope.as_system(reason: "Work profile hold spec") do
      PayrollGoLiveReview.create!(
        company: company, source_company: create(:company, organization: organization),
        historical_import_batch: create(:historical_import_batch, company: company, status: "locked"),
        effective_on: Date.new(2026, 10, 1), plan_digest: "d" * 64, status: "setup_applied", setup_applied_at: Time.current,
        attestations: {}, validation_errors: []
      )
    end
  end

  # Dec 16-29, a parallel run, the go-live's open pay period. The YTD bridge
  # isn't what this checks.
  def open_period!(**attributes)
    TenantScope.with_company(company.id) do
      build(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 29),
        pay_date: Date.new(2027, 1, 2), status: "draft", parallel_run: true, **attributes).tap { |period| period.save!(validate: false) }
    end
  end

  def row_for(employee)
    get "/api/v1/admin/employee_work_profile_reviews"
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig("data", "rows").find { |row| row["employee_id"] == employee.id }
  end

  def gaps(review)
    PayrollGoLiveReadiness.new(review.reload).facts.fetch("work_profile_gaps")
  end

  describe "an hourly profile ending Sat Dec 19 and a contractor profile from Sun Dec 20" do
    let(:setup) { native_pay_setup!(company, admin) }
    let!(:review) { go_live_review! }
    let!(:worker) do
      employee = native_pay_employee!(company, admin, setup[:group], first_name: "Cato")
      TenantScope.with_company(company.id) do
        employee.update_columns(employment_type: "contractor")
        employee.employee_work_profiles.find_by!(ends_on: nil).update_columns(ends_on: Date.new(2026, 12, 19))
        EmployeeWorkProfile.create!(company: company, employee: employee.reload, effective_on: Date.new(2026, 12, 20),
          pay_basis: "contractor", overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current)
      end
      open_period!
      employee
    end

    def worked!(*dates)
      dates.each { |date| native_pay_shift!(company: company, employee: worker, activation: setup[:activation], work_date: date) }
    end

    it "doesn't hold the worker when every clocked day is contractor time (shifts only from Dec 21)" do
      worked!(Date.new(2026, 12, 21), Date.new(2026, 12, 22))

      expect(row_for(worker)).to include("status" => "confirmed")
      expect(gaps(review)).to eq(0)
      expect(PayrollGoLiveReadiness.new(review.reload).blockers).not_to include(blocker)
    end

    it "holds the worker when clocked days fall under both the hourly and the contractor profile" do
      worked!(Date.new(2026, 12, 17), Date.new(2026, 12, 21))

      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/hourly and contractor time/)
      expect(gaps(review)).to eq(1)
    end
  end

  describe "a salary change on Sun Jan 3, 2027, with the period pinned to a Monday workweek" do
    # The company moved from a Monday to a Sunday workweek on Dec 13, but the
    # Dec 16-29 period stays pinned to the Monday one, so salary allocation
    # reads Mon Dec 14 to Sun Jan 3 and sees both profiles. By the calendar's
    # Sunday weeks the period ends Jan 2 and the change sits on a boundary.
    let!(:review) { go_live_review! }
    let!(:worker) do
      TenantScope.with_company(company.id) do
        monday = CompanyWorkweek.create!(company: company, starts_on_weekday: 1, starts_at_minutes: 0, timezone: NativeTimePayFixture::GUAM,
          effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 12, 12), source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current, notes: "Monday workweek")
        CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: NativeTimePayFixture::GUAM,
          effective_on: Date.new(2026, 12, 13), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: admin, confirmed_at: Time.current, notes: "Sunday workweek from Dec 13")
        open_period!(company_workweek: monday)
      end
      employee = TenantScope.as_system(reason: "Work profile hold spec") do
        create(:employee, :salary, company: company, department: nil, first_name: "Pia", last_name: "Synthetic",
          hire_date: Date.new(2026, 1, 5))
      end
      TenantScope.with_company(company.id) do
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2027, 1, 2),
          confirmed_by: admin)
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2027, 1, 3), confirmed_by: admin,
          notes: "Raise from Jan 3")
      end
      employee
    end

    it "holds the worker by the pinned workweek, as salary allocation would" do
      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/a salaried worker/).and match(/next pay period's first workweek \(Jan 4, 2027\)/)
      expect(gaps(review)).to eq(1)
    end
  end
end
