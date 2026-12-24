# frozen_string_literal: true

require "rails_helper"

# Confirming a profile in place is refused once an approved shift falls on
# one of its dates, read the way time review reads them: the latest
# correction's work dates when there is one, from clock-in to clock-out (an
# overnight shift touches both days). Checked on the bulk and the single
# confirm endpoints.
RSpec.describe "Confirming in place after approved time", type: :request do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:setup) { native_pay_setup!(company, admin) }
  let(:worker) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana") }
  # Unconfirmed from Sunday Dec 13; the fixture's confirmed profile covers
  # everything before.
  let!(:profile) do
    worker # built outside the tenant scope below; the fixture enters its own
    TenantScope.with_company(company.id) do
      worker.employee_work_profiles.find_by!(ends_on: nil).update!(ends_on: Date.new(2026, 12, 12))
      create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 12, 13), confirmation_status: "needs_confirmation",
        confirmed_by: nil, confirmed_at: nil)
    end
  end
  let(:refusal) { /Committed payroll or approved time already used this profile/ }

  before do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
    [ Api::V1::Admin::EmployeeWorkProfileReviewsController, Api::V1::Admin::EmployeeWorkProfilesController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(admin)
    end
  end

  after { travel_back }

  def guam(date, hour)
    Time.find_zone!("Pacific/Guam").local(date.year, date.month, date.day, hour)
  end

  def shift!(clock_in:, clock_out:)
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: worker.id)
      in_date = clock_in.to_date
      TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation], status: "completed",
        entry_source: "phone", timezone: "Pacific/Guam", clocked_in_at: clock_in.utc, clocked_out_at: clock_out.utc,
        clock_in_work_date: in_date, clock_out_work_date: clock_out.to_date, workweek_started_on: in_date - in_date.wday.days,
        paid_break_seconds: 0, unpaid_break_seconds: 0, worked_seconds: (clock_out - clock_in).to_i)
    end
  end

  def correct_to!(shift, date)
    TenantScope.with_company(company.id) do
      in_at = guam(date, 8)
      TimekeepingShiftCorrection.create!(company: company, clock_subject: shift.clock_subject, shift: shift,
        module_switch: setup[:activation], review_group: setup[:group], actor_user: admin, revision_number: 1,
        corrected_clocked_in_at: in_at.utc, corrected_clocked_out_at: (in_at + 8.hours).utc,
        corrected_clock_in_work_date: date, corrected_clock_out_work_date: date,
        corrected_workweek_started_on: date - date.wday.days, timezone: "Pacific/Guam", corrected_worked_seconds: 8 * 3600,
        reason: "Worker clocked in on the wrong day", action_key: "correction-#{SecureRandom.hex(6)}",
        request_fingerprint: SecureRandom.hex(32), recorded_at: Time.current)
    end
  end

  def approve!(shift)
    approve_native_shift!(company: company, shift: shift, admin: admin, group: setup[:group], activation: setup[:activation])
  end

  def confirm_bulk!
    post "/api/v1/admin/employee_work_profile_reviews/confirm", as: :json, params: {
      rows: [ { employee_id: worker.id, mode: "confirm_existing", profile_id: profile.id, expected_current_profile_id: profile.id,
        work_profile: { overtime_status: "nonexempt" } } ]
    }
  end

  def confirm_single!
    post "/api/v1/admin/employees/#{worker.id}/work_profiles/#{profile.id}/confirm", as: :json,
      params: { work_profile: { overtime_status: "nonexempt" }, expected_current_profile_id: profile.id }
  end

  def expect_refused_on_both_endpoints
    confirm_bulk!
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["row_errors"].first["error"]).to match(refusal)

    confirm_single!
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to match(refusal)
    expect(profile.reload.confirmation_status).to eq("needs_confirmation")
  end

  it "is refused after an approved shift on one of the profile's dates" do
    approve!(shift!(clock_in: guam(Date.new(2026, 12, 14), 8), clock_out: guam(Date.new(2026, 12, 14), 16)))

    expect_refused_on_both_endpoints
  end

  it "reads the corrected clock-in date, not the shift's original one" do
    # Clocked on Thursday Dec 10 (before the profile), corrected to Monday Dec 14.
    moved_in = shift!(clock_in: guam(Date.new(2026, 12, 10), 8), clock_out: guam(Date.new(2026, 12, 10), 16))
    correct_to!(moved_in, Date.new(2026, 12, 14))
    approve!(moved_in)

    expect_refused_on_both_endpoints
  end

  it "is not refused by a shift whose correction moved it before the profile" do
    moved_out = shift!(clock_in: guam(Date.new(2026, 12, 14), 8), clock_out: guam(Date.new(2026, 12, 14), 16))
    correct_to!(moved_out, Date.new(2026, 12, 10))
    approve!(moved_out)

    confirm_single!

    expect(response).to have_http_status(:ok)
    expect(profile.reload.confirmation_status).to eq("confirmed")
  end

  it "is refused after an approved overnight shift that ends on one of the profile's dates" do
    # Saturday Dec 12, 8 PM to Sunday Dec 13, 4 AM: the clock-out day is the profile's first day.
    approve!(shift!(clock_in: guam(Date.new(2026, 12, 12), 20), clock_out: guam(Date.new(2026, 12, 13), 4)))

    expect_refused_on_both_endpoints
  end
end
