# frozen_string_literal: true

require "rails_helper"

# #1324: a reviewer's staff-assisted entry carries the shift's site, work
# category and breaks, validated and paid the way a worker's own recovery is.
RSpec.describe Timekeeping::StaffAssistedEntry do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:setup) { native_pay_setup!(company, admin) }
  let(:ana) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana") }
  let(:catalog) do
    TenantScope.with_company(company.id) do
      {
        hangar: TimekeepingSite.create!(company: company, name: "Main Hangar", timezone: "Pacific/Guam", status: "active", created_by_user: admin),
        ramp: TimekeepingSite.create!(company: company, name: "North Ramp", timezone: "Pacific/Guam", status: "active", created_by_user: admin),
        flight: TimekeepingWorkCategory.create!(company: company, name: "Flight Hours", status: "active", created_by_user: admin),
        admin_duties: TimekeepingWorkCategory.create!(company: company, name: "Admin Duties", status: "active", created_by_user: admin)
      }
    end
  end

  before do
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 10, 18)
    ana
    catalog
    TenantScope.with_company(company.id) do
      assignment = TimekeepingWorkerAssignment.find_by!(company_id: company.id, employee_id: ana.id)
      TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: catalog[:hangar], is_primary: true)
      TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: catalog[:flight])
    end
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def record(**overrides)
    admin
    TenantScope.with_company(company.id) do
      described_class.new(audience: :staff).record!(company: company, actor: admin, employee_id: ana.id,
        action_key: "staff-#{SecureRandom.hex(4)}", clocked_in_at: "2026-12-09T08:00:00+10:00",
        clocked_out_at: "2026-12-09T16:30:00+10:00", reason: "Phone was dead all day", recovery_source: "outage",
        **overrides)
    end
  end

  def refusal(**overrides)
    record(**overrides)
    raise "expected the entry to be refused"
  rescue Timekeeping::ShiftReview::Error => e
    e
  end

  it "records the assigned site and work category against the recovered clock-in" do
    result = record(site_id: catalog[:hangar].id.to_s, work_category_id: catalog[:flight].id.to_s)

    expect(result.status_code).to eq(201)
    expect(result.payload.dig("shift", "work_choice")).to include("site_id" => catalog[:hangar].id.to_s,
      "work_category_id" => catalog[:flight].id.to_s, "work_category_name" => "Flight Hours")
    TenantScope.with_company(company.id) do
      choice = TimekeepingWorkChoiceRecord.find_by!(shift_id: result.payload.dig("shift", "id").to_i)
      expect(choice).to have_attributes(capture_channel: "manual_recovery", actor_user_id: admin.id,
        employee_account_link_id: nil, work_date: Date.new(2026, 12, 9))
      expect(choice.punch).to have_attributes(punch_type: "clock_in", capture_channel: "manual_recovery")
      recovery = TimekeepingRecoveryEvent.find_by!(shift_id: choice.shift_id)
      expect(recovery.changes_summary.dig("after", "work_category_id")).to eq(catalog[:flight].id.to_s)
    end
  end

  it "refuses a site or category not assigned to the worker, or from another company, and writes nothing" do
    other = native_pay_company!(organization: create(:organization), name: "Other Kitchen")
    other_category = TenantScope.with_company(other.id) do
      TimekeepingWorkCategory.create!(company: other, name: "Flight Hours", status: "active", created_by_user: admin)
    end

    expect(refusal(site_id: catalog[:hangar].id, work_category_id: catalog[:admin_duties].id).code).to eq("work_category_not_assigned")
    expect(refusal(site_id: catalog[:ramp].id, work_category_id: catalog[:flight].id).code).to eq("site_not_assigned")
    expect(refusal(site_id: catalog[:hangar].id, work_category_id: other_category.id).code).to eq("work_category_not_assigned")
    expect(refusal(site_id: catalog[:hangar].id).code).to eq("incomplete_work_choice")
    expect(refusal(site_id: catalog[:hangar].id, work_category_id: catalog[:flight].id, assignment_version: 9).code)
      .to eq("assignment_changed")
    TenantScope.with_company(company.id) do
      expect(TimekeepingShift.where(company_id: company.id)).to be_empty
    end
  end

  it "pays rests and short, interrupted or uncertain meals, and leaves only a fully relieved 30-minute meal unpaid" do
    result = record(breaks: [
      { "break_type" => "paid_rest", "started_at" => "2026-12-09T10:00:00+10:00", "ended_at" => "2026-12-09T10:15:00+10:00" },
      { "break_type" => "unpaid_meal", "started_at" => "2026-12-09T12:00:00+10:00", "ended_at" => "2026-12-09T12:30:00+10:00",
        "fully_relieved" => true },
      { "break_type" => "unpaid_meal", "started_at" => "2026-12-09T13:00:00+10:00", "ended_at" => "2026-12-09T13:20:00+10:00",
        "fully_relieved" => true },
      { "break_type" => "unpaid_meal", "started_at" => "2026-12-09T14:00:00+10:00", "ended_at" => "2026-12-09T14:40:00+10:00",
        "interrupted" => true },
      { "break_type" => "unpaid_meal", "started_at" => "2026-12-09T15:00:00+10:00", "ended_at" => "2026-12-09T15:30:00+10:00" }
    ])

    shift = result.payload["shift"]
    expect(shift["unpaid_break_seconds"]).to eq(1800)
    expect(shift["paid_break_seconds"]).to eq(900 + 1200 + 2400 + 1800)
    expect(shift["worked_seconds"]).to eq((8.5 * 3600).to_i - 1800)
    expect(shift["breaks"].map { |brk| [ brk["duration_seconds"], brk["paid"], brk["qualifying_unpaid_meal"] ] }).to eq([
      [ 900, true, false ], [ 1800, false, true ], [ 1200, true, false ], [ 2400, true, false ], [ 1800, true, false ]
    ])
    TenantScope.with_company(company.id) do
      expect(TimekeepingBreak.where(shift_id: shift["id"].to_i).pluck(:capture_channel, :actor_user_id, :employee_account_link_id).uniq)
        .to eq([ [ "manual_recovery", admin.id, nil ] ])
    end
  end

  it "refuses breaks outside the shift, overlapping, or an on-duty meal marked relieved" do
    outside = [ { "break_type" => "paid_rest", "started_at" => "2026-12-09T07:50:00+10:00", "ended_at" => "2026-12-09T08:05:00+10:00" } ]
    overlapping = [
      { "break_type" => "paid_rest", "started_at" => "2026-12-09T10:00:00+10:00", "ended_at" => "2026-12-09T10:15:00+10:00" },
      { "break_type" => "unpaid_meal", "started_at" => "2026-12-09T10:10:00+10:00", "ended_at" => "2026-12-09T10:45:00+10:00" }
    ]
    on_duty = [ { "break_type" => "on_duty_meal", "started_at" => "2026-12-09T12:00:00+10:00", "ended_at" => "2026-12-09T12:30:00+10:00",
      "fully_relieved" => true } ]

    expect(refusal(breaks: outside).code).to eq("invalid_break_time")
    expect(refusal(breaks: overlapping).code).to eq("overlapping_break")
    expect(refusal(breaks: on_duty).code).to eq("invalid_break_relief")
    expect(refusal(breaks: "lunch").code).to eq("invalid_breaks")
  end

  it "replays the same entry with its breaks and choice, and refuses the key for a different one" do
    entry = { action_key: "staff-replay-1", site_id: catalog[:hangar].id, work_category_id: catalog[:flight].id,
      breaks: [ { "break_type" => "paid_rest", "started_at" => "2026-12-09T10:00:00+10:00", "ended_at" => "2026-12-09T10:15:00+10:00" } ] }
    first = record(**entry)
    replay = record(**entry)

    expect(replay.replayed).to be(true)
    expect(replay.payload).to eq(first.payload)
    expect(refusal(**entry, breaks: []).code).to eq("action_key_conflict")
  end

  # The worker moved from Flight Hours to Admin Duties after the worked day:
  # the entry is checked against the assignment in force when the work began.
  it "validates the choice against the assignment in force at the recorded clock-in, not today's" do
    TenantScope.with_company(company.id) do
      Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: ana.id,
        params: { review_group_id: setup[:group].id, site_ids: [ catalog[:hangar].id ], primary_site_id: catalog[:hangar].id,
                  work_category_ids: [ catalog[:admin_duties].id ] },
        authorize: ->(_locked) { admin })
    end

    expect(refusal(site_id: catalog[:hangar].id, work_category_id: catalog[:admin_duties].id).code).to eq("work_category_not_assigned")
    expect(refusal(site_id: catalog[:hangar].id, work_category_id: catalog[:flight].id, assignment_version: 2).code)
      .to eq("assignment_changed")
    result = record(site_id: catalog[:hangar].id, work_category_id: catalog[:flight].id, assignment_version: 1)
    expect(result.payload.dig("shift", "work_choice")).to include("work_category_name" => "Flight Hours", "assignment_version" => 1)
  end

  it "refuses a choice when the worker had no assignment when the work began" do
    expect(refusal(clocked_in_at: "2026-11-25T08:00:00+10:00", clocked_out_at: "2026-11-25T12:00:00+10:00",
      site_id: catalog[:hangar].id, work_category_id: catalog[:flight].id).code).to be_in(%w[no_assignment_at_time review_group_unauthorized])
  end
end
