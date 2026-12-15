# frozen_string_literal: true

require "rails_helper"

# p3.16 (#889) x #1324: a reviewer's staff-assisted (manual) entry is a native
# write like the worker's own punch, so the dated period ownership fence
# closes it on dates native timekeeping doesn't own right now.
RSpec.describe Timekeeping::StaffAssistedEntry, "period ownership fence" do
  include NativeTimePayFixture
  include PeriodOwnershipFenceHelpers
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
        flight: TimekeepingWorkCategory.create!(company: company, name: "Flight Hours", status: "active", created_by_user: admin)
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
  end

  def record
    TenantScope.with_company(company.id) do
      described_class.new(audience: :staff).record!(company: company, actor: admin, employee_id: ana.id,
        action_key: "staff-#{SecureRandom.hex(4)}", clocked_in_at: "2026-12-09T08:00:00+10:00",
        clocked_out_at: "2026-12-09T16:30:00+10:00", reason: "Phone was dead all day", recovery_source: "outage",
        site_id: catalog[:hangar].id.to_s, work_category_id: catalog[:flight].id.to_s)
    end
  end

  def shifts
    TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).count }
  end

  it "refuses a manual entry while the fence is legacy_only and writes nothing" do
    force_fence!(company, admin, state: "legacy_only", generation: 0, effective_on: Date.new(2026, 12, 1))

    expect { record }.to raise_error(Timekeeping::ShiftReview::ConflictError) { |error|
      expect(error.code).to eq(Timekeeping::PeriodOwnershipFence::BLOCKED_CODE)
      expect(error.details).to include(state: "legacy_only")
    }
    expect(shifts).to eq(0)
  end

  it "refuses a manual entry on a legacy date once native_active" do
    force_fence!(company, admin, state: "native_active", effective_on: Date.new(2026, 12, 16))

    expect { record }.to raise_error(Timekeeping::ShiftReview::ConflictError, /external time source/)
    expect(shifts).to eq(0)
  end

  it "records a manual entry on a native date once native_active" do
    force_fence!(company, admin, state: "native_active", effective_on: Date.new(2026, 12, 1))

    expect(record.status_code).to eq(201)
    expect(shifts).to eq(1)
  end
end
