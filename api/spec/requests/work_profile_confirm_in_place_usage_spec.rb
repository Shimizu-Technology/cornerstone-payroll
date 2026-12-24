# frozen_string_literal: true

require "rails_helper"

# Confirming a profile in place is refused once an approved shift falls on
# one of its dates, from clock-in to clock-out (an overnight shift touches
# both days): the dates the decision approved (its own correction, or the
# shift's original dates), or the shift's current corrected dates. Checked on the bulk and the single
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
  let(:refusal) { /Approved time on .* already used this profile. In time review, send that shift back for a fix/ }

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

  # Approves the shift as it stands now: decision 1 targets its latest
  # correction (or revision 0), the way time review records it.
  def approve!(shift, status: "approved", metadata: {})
    TenantScope.with_company(company.id) do
      correction = TimekeepingShiftCorrection.where(shift_id: shift.id).order(:revision_number).last
      previous = TimekeepingShiftReviewDecision.where(shift_id: shift.id).order(:decision_number).last
      TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject,
        employee_id: shift.clock_subject.employee_id, shift: shift, module_switch: setup[:activation], review_group: setup[:group],
        actor_user: admin, decision_number: previous ? previous.decision_number + 1 : 1, supersedes_decision: previous,
        shift_correction: correction, target_source_revision: correction&.revision_number || 0,
        review_status: status, overtime_authorization_status: "not_applicable", compensable_worked_seconds: shift.worked_seconds,
        reason: status == "approved" ? "Approved for the usage check" : "Sent back for the usage check",
        action_key: "usage-#{shift.id}-#{SecureRandom.hex(4)}", request_fingerprint: SecureRandom.hex(32), decided_at: Time.current,
        metadata: metadata)
    end
  end

  # current: the worker's current profile, which the page sends back.
  def confirm_bulk!(current: profile)
    post "/api/v1/admin/employee_work_profile_reviews/confirm", as: :json, params: {
      rows: [ { employee_id: worker.id, mode: "confirm_existing", profile_id: profile.id, expected_current_profile_id: current.id,
        work_profile: { overtime_status: "nonexempt" } } ]
    }
  end

  def confirm_single!(current: profile)
    post "/api/v1/admin/employees/#{worker.id}/work_profiles/#{profile.id}/confirm", as: :json,
      params: { work_profile: { overtime_status: "nonexempt" }, expected_current_profile_id: current.id }
  end

  def expect_refused_on_both_endpoints(current: profile)
    confirm_bulk!(current: current)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["row_errors"].first["error"]).to match(refusal)

    confirm_single!(current: current)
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

  context "when a correction moved the shift before the profile and that correction was approved" do
    before do
      moved_out = shift!(clock_in: guam(Date.new(2026, 12, 14), 8), clock_out: guam(Date.new(2026, 12, 14), 16))
      correct_to!(moved_out, Date.new(2026, 12, 10))
      approve!(moved_out)
    end

    it "is not refused on the single endpoint" do
      confirm_single!

      expect(response).to have_http_status(:ok)
      expect(profile.reload.confirmation_status).to eq("confirmed")
    end

    it "is not refused on the bulk endpoint" do
      confirm_bulk!

      expect(response).to have_http_status(:ok)
      expect(profile.reload.confirmation_status).to eq("confirmed")
    end
  end

  it "is still refused when a shift approved on one of the profile's dates is later corrected away from them" do
    # Approved on Monday Dec 14 (revision 0), then corrected to Thursday
    # Dec 10, before the profile. The approval of Dec 14 still stands.
    shift = shift!(clock_in: guam(Date.new(2026, 12, 14), 8), clock_out: guam(Date.new(2026, 12, 14), 16))
    approve!(shift)
    correct_to!(shift, Date.new(2026, 12, 10))

    expect_refused_on_both_endpoints
  end

  it "names the approved date and says to send the shift back in time review" do
    approve!(shift!(clock_in: guam(Date.new(2026, 12, 15), 8), clock_out: guam(Date.new(2026, 12, 15), 16)))

    confirm_single!

    expect(response.parsed_body["error"]).to eq("Approved time on Dec 15, 2026 already used this profile. In time review, send " \
      "that shift back for a fix, then confirm this profile again, or add a new profile instead")
  end

  it "reopens the profile once a later decision supersedes the approval" do
    shift = shift!(clock_in: guam(Date.new(2026, 12, 14), 8), clock_out: guam(Date.new(2026, 12, 14), 16))
    approve!(shift)
    approve!(shift, status: "needs_correction")

    confirm_single!

    expect(response).to have_http_status(:ok)
    expect(profile.reload.confirmation_status).to eq("confirmed")
  end

  it "reads committed payroll by its period's pinned workweek" do
    # A Nov 29-Dec 12 run pinned to a Monday workweek covers Mon Nov 23 to
    # Sun Dec 13, the profile's first day; by the Sunday calendar it ends
    # Dec 12.
    TenantScope.with_company(company.id) do
      monday = CompanyWorkweek.create!(company: company, starts_on_weekday: 1, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2020, 1, 6), ends_on: Date.new(2020, 12, 27), source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current, notes: "Old Monday workweek")
      period = build(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 17), status: "committed", company_workweek: monday)
      period.save!(validate: false)
      create(:payroll_item, pay_period: period, employee: worker)
    end

    confirm_single!

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Committed payroll already used this profile. Add a new profile instead")
  end

  # A copy gets no exception: an approved shift on its dates is sent back
  # for a fix first, then the copy is confirmed and the time approved again.
  context "when the profile is a go-live copy" do
    before { TenantScope.with_company(company.id) { profile.update_columns(source: "production_migration") } }

    let(:first_day_shift) { shift!(clock_in: guam(Date.new(2026, 12, 13), 8), clock_out: guam(Date.new(2026, 12, 13), 16)) }

    it "is refused by an approval on its first day, even one that recorded the copy's own pay basis" do
      approve!(first_day_shift, metadata: { "work_profile_pay_basis" => "hourly", "work_profile_overtime_status" => "nonexempt" })

      expect_refused_on_both_endpoints
    end

    it "is confirmed once that shift is sent back for a fix in time review" do
      approve!(first_day_shift, metadata: { "work_profile_pay_basis" => "hourly" })
      confirm_single!
      expect(response).to have_http_status(:unprocessable_content)

      approve!(first_day_shift, status: "needs_correction")
      confirm_bulk!

      expect(response).to have_http_status(:ok)
      expect(profile.reload.confirmation_status).to eq("confirmed")
    end

    # The copy ended Sat Dec 19 and a confirmed profile starts Sun Dec 20.
    # A shift approved from Dec 19 10 PM to Dec 20 6 AM: its Dec 20 slice is
    # priced under the confirmed profile, so the copy can't be rewritten.
    it "is refused by an overnight approval that runs out of an ended copy into the next profile" do
      newer = TenantScope.with_company(company.id) do
        profile.update_columns(ends_on: Date.new(2026, 12, 19))
        create(:employee_work_profile, employee: worker, effective_on: Date.new(2026, 12, 20), confirmed_by: admin)
      end
      overnight = shift!(clock_in: guam(Date.new(2026, 12, 19), 22), clock_out: guam(Date.new(2026, 12, 20), 6))
      approve!(overnight, metadata: { "work_profile_pay_basis" => "hourly" })

      expect_refused_on_both_endpoints(current: newer)
    end
  end

  it "is refused after an approved overnight shift that ends on one of the profile's dates" do
    # Saturday Dec 12, 8 PM to Sunday Dec 13, 4 AM: the clock-out day is the profile's first day.
    approve!(shift!(clock_in: guam(Date.new(2026, 12, 12), 20), clock_out: guam(Date.new(2026, 12, 13), 4)))

    expect_refused_on_both_endpoints
  end
end
