# frozen_string_literal: true

require "rails_helper"

# p2.09: a shift left open 12 hours closes into review with the system as
# author, and missing work details on or after the required-details date put
# it in Unassigned.
RSpec.describe Timekeeping::StuckShifts do
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let!(:organization) { create(:organization) }
  let!(:company) { demo_company_for(organization, "stuck-demo") }
  let!(:off_company) { demo_company_for(organization, "stuck-off") }
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let!(:employee) { TenantScope.with_company(company.id) { create(:employee, company: company, department: nil, first_name: "Ana") } }
  let!(:off_employee) { TenantScope.with_company(off_company.id) { create(:employee, company: off_company, department: nil) } }

  around do |example|
    travel_to(guam.local(2026, 12, 7, 20, 0, 0))
    example.run
  ensure
    travel_back
  end

  before do
    [ company, off_company ].each do |row|
      TenantScope.with_company(row.id) do
        ModuleSwitch.turn_on_for_demo!(row, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      end
    end
  end

  def open_shift!(target_company, target_employee, clocked_in_at, status: "working")
    TenantScope.with_company(target_company.id) do
      subject = TimekeepingClockSubject.find_or_create_by!(company: target_company, employee: target_employee, subject_kind: "employee")
      work_date = PayrollBusinessClock.date_for(clocked_in_at)
      shift = TimekeepingShift.create!(
        company: target_company, clock_subject: subject,
        module_switch: CompanyModuleSwitch.open.find_by!(company_id: target_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY),
        status: "working", timezone: "Pacific/Guam", clocked_in_at: clocked_in_at, clock_in_work_date: work_date,
        workweek_started_on: work_date - work_date.wday
      )
      if status == "on_break"
        shift.update!(status: "on_break")
        TimekeepingBreak.create!(
          company: target_company, clock_subject: subject, employee: target_employee, shift: shift, module_switch: shift.module_switch,
          actor_user: admin, break_type: "unpaid_meal", capture_channel: "manual_recovery", status: "active",
          started_at: clocked_in_at + 13.hours, start_work_date: work_date, workweek_started_on: work_date - work_date.wday,
          timezone: "Pacific/Guam", start_action_key: "brk-#{SecureRandom.hex(4)}"
        )
      end
      shift
    end
  end

  it "closes an overdue shift at the 12-hour mark, pending review, with a system record and audit entry" do
    shift = open_shift!(company, employee, guam.local(2026, 12, 7, 6, 0, 0))
    fresh = open_shift!(company, create_employee("Ben"), guam.local(2026, 12, 7, 10, 0, 0))

    expect(described_class.new.sweep!).to eq(1)

    TenantScope.with_company(company.id) do
      shift.reload
      expect(shift).to be_completed
      expect(shift.clocked_in_at).to eq(guam.local(2026, 12, 7, 6, 0, 0))
      expect(shift.clocked_out_at).to eq(guam.local(2026, 12, 7, 18, 0, 0))
      expect(shift.worked_seconds).to eq(12 * 3600)
      expect(shift.review_decisions).to be_empty

      closure = TimekeepingShiftAutoClosure.find_by!(company_id: company.id, shift_id: shift.id)
      expect(closure).to have_attributes(prior_status: "working", threshold_seconds: 12 * 3600, closed_at: shift.clocked_out_at,
        detected_at: Time.current, required_details_missing: false, period_locked: false)
      expect(closure.metadata["author"]).to eq("system")

      audit = AuditLog.where(company_id: company.id, action: "timekeeping_shift#auto_close").sole
      expect(audit.user_id).to be_nil
      expect(audit.actor_type).to eq("system_job") if audit.respond_to?(:actor_type)
      expect(audit.metadata).to include("shift_id" => shift.id, "auto_closure_id" => closure.id)

      expect(fresh.reload).to be_active
    end

    # A second sweep finds nothing left to close and never closes twice.
    expect(described_class.new.sweep!).to eq(0)
    expect(TenantScope.with_company(company.id) { TimekeepingShiftAutoClosure.where(company_id: company.id).count }).to eq(1)
  end

  it "leaves companies with Phone clock off untouched" do
    shift = open_shift!(off_company, off_employee, guam.local(2026, 12, 7, 6, 0, 0))
    TenantScope.with_company(off_company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: off_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      ModuleSwitch.turn_off!(off_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: activation.id, reason: "Demo paused")
    end

    expect(described_class.new.sweep!).to eq(0)
    expect(described_class.new.close_overdue!(company: off_company, shift_id: shift.id)).to be_nil
    TenantScope.with_company(off_company.id) do
      expect(shift.reload).to be_active
      expect(TimekeepingShiftAutoClosure.where(company_id: off_company.id)).to be_empty
    end
  end

  it "ends a break still open after the 12-hour mark at its start, counted as paid, and never claims time after now" do
    shift = open_shift!(company, employee, guam.local(2026, 12, 7, 6, 0, 0), status: "on_break")

    closure = described_class.new.close_overdue!(company: company, shift_id: shift.id)

    TenantScope.with_company(company.id) do
      shift.reload
      brk = shift.breaks.sole
      expect(closure.prior_status).to eq("on_break")
      expect(closure.closed_break_id).to eq(brk.id)
      expect(shift.clocked_out_at).to eq(guam.local(2026, 12, 7, 19, 0, 0))
      expect(brk).to have_attributes(status: "completed", ended_at: shift.clocked_out_at, paid: true, fully_relieved: nil)
      expect(shift.worked_seconds).to eq(13 * 3600)
    end
  end

  it "skips a shift that is not yet overdue or that a clock-out already completed" do
    shift = open_shift!(company, employee, guam.local(2026, 12, 7, 9, 0, 0))
    expect(described_class.new.close_overdue!(company: company, shift_id: shift.id)).to be_nil

    travel_to(guam.local(2026, 12, 7, 23, 0, 0))
    TenantScope.with_company(company.id) do
      shift.update!(status: "completed", clocked_out_at: guam.local(2026, 12, 7, 17, 0, 0), clock_out_work_date: Date.new(2026, 12, 7),
        worked_seconds: 8 * 3600)
    end
    expect(described_class.new.close_overdue!(company: company, shift_id: shift.id)).to be_nil
    expect(TenantScope.with_company(company.id) { TimekeepingShiftAutoClosure.count }).to eq(0)
  end

  it "notes a locked period on the close record without refusing the close" do
    TenantScope.with_company(company.id) do
      TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 1), ends_on: Date.new(2026, 12, 7), status: "locked",
        lock_reason: "Reviewed", locked_by_user: admin, locked_at: Time.current, action_key: "lock-1", request_fingerprint: "a" * 64)
    end
    shift = open_shift!(company, employee, guam.local(2026, 12, 7, 6, 0, 0))

    closure = described_class.new.close_overdue!(company: company, shift_id: shift.id)

    expect(closure.period_locked).to be(true)
    expect(TenantScope.with_company(company.id) { shift.reload }).to be_completed
  end

  describe "Unassigned routing" do
    let!(:reviewer) { create(:user, role: :manager, organization: organization, company: company) }

    before do
      refresh_practice_choices!(company)
      CompanyAssignment.create!(user: reviewer, company: company)
      assign_review_group!(company, employee, admin)
      TenantScope.with_company(company.id) do
        group = TimekeepingWorkerAssignment.active.find_by!(company_id: company.id).review_group
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer, status: "active",
          assigned_by_user: admin, assigned_at: 3.days.ago)
        TimekeepingWorkDetailSetting.create!(company: company, required_from: Date.new(2026, 12, 6), task_required: false, version: 1)
      end
    end

    it "lists an auto-closed session missing details on or after the required date in Unassigned, and not one before it" do
      travel_to(guam.local(2026, 12, 5, 20, 0, 0))
      earlier = open_shift!(company, employee, guam.local(2026, 12, 5, 6, 0, 0))
      before_cutover = described_class.new.close_overdue!(company: company, shift_id: earlier.id)
      travel_to(guam.local(2026, 12, 7, 20, 0, 0))
      after_cutover = open_shift!(company, employee, guam.local(2026, 12, 7, 6, 0, 0))
      closure = described_class.new.close_overdue!(company: company, shift_id: after_cutover.id)

      expect(before_cutover.required_details_missing).to be(false)
      expect(closure.required_details_missing).to be(true)
      expect(closure.metadata["missing_details"]).to eq(%w[client category])

      payload = TenantScope.with_company(company.id) do
        Timekeeping::WorkLines::Review.new.workspace_payload(company: company, actor: reviewer, filters: { from: "2026-12-01", to: "2026-12-07" })
      end
      items = payload.fetch("unassigned")
      expect(items.map { |item| item["shift_id"] }).to eq([ after_cutover.id.to_s ])
      expect(items.first).to include("auto_closed" => true, "issues" => [ "missing_details" ], "worked_minutes" => 720)
      expect(items.first["lines"].first["missing"]).to eq(%w[client category])
    end
  end

  def create_employee(first_name)
    TenantScope.with_company(company.id) { create(:employee, company: company, department: nil, first_name: first_name) }
  end
end
