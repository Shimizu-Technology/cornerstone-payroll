# frozen_string_literal: true

require "rails_helper"

# p3.10 (#883): under enforced row-level security as the runtime role, the
# workforce hours export and the activity history read only the current
# company's rows, even when handed another company's review group ids.
RSpec.describe "Workforce hours exports and activity history RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  let!(:org_a) { create(:organization, slug: "wf-rls-org-a-#{SecureRandom.hex(4)}") }
  let!(:org_b) { create(:organization, slug: "wf-rls-org-b-#{SecureRandom.hex(4)}") }
  let!(:company_a) { demo_company(org_a, "a") }
  let!(:company_b) { demo_company(org_b, "b") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: org_a, company: company_a) }
  let!(:admin_b) { create(:user, role: :org_admin, organization: org_b, company: company_b) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, department: nil, first_name: "Ana") } }
  let!(:employee_b) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_b, department: nil, first_name: "Bea") } }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def demo_company(org, key)
    create(:company,
      organization: org,
      name: "Workforce RLS Demo #{key.upcase}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "wf-rls-#{key}-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "wf-rls-#{key}" })
  end

  def team_shift!(company:, admin:, employee:)
    TenantScope.with_company(company.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin, expected_id: nil)
      group = TimekeepingReviewGroup.create!(company: company, name: "Team", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(
        company: company, review_group: group, user: admin, status: "active", assigned_by_user: admin, assigned_at: Time.current
      )
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      in_at = Time.zone.parse("2026-12-05 08:00:00 +10:00").utc
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject, employee: employee, review_group: group, version: 1,
        status: "active", assigned_by_user: admin, assigned_at: in_at - 1.hour
      )
      shift = TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "phone",
        clocked_in_at: in_at, clocked_out_at: in_at + 8.hours,
        clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 5),
        workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
        worked_seconds: 28_800, paid_break_seconds: 0, unpaid_break_seconds: 0
      )
      TimekeepingPunch.create!(
        company: company, clock_subject: subject, shift: shift, module_switch: activation, actor_user: admin,
        punch_type: "clock_in", capture_channel: "manual_recovery", occurred_at: in_at, work_date: Date.new(2026, 12, 5),
        workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam", client_action_key: "wf-rls-#{SecureRandom.hex(4)}"
      )
      [ group, shift ]
    end
  end

  it "keeps both reports inside the current company" do
    group_a, shift_a = team_shift!(company: company_a, admin: admin_a, employee: employee_a)
    group_b, shift_b = team_shift!(company: company_b, admin: admin_b, employee: employee_b)

    TenantScope.with_company(company_a.id) do
      access = Timekeeping::WorkforceAccess.resolve!(company: company_a, actor: admin_a, controller_path: "api/v1/admin/timekeeping_workforce_exports")
      expect(access.group_ids).to eq([ group_a.id ])

      payload = Timekeeping::WorkforceHoursExport.new(
        company: company_a, review_groups: access.review_groups, from_date: Date.new(2026, 12, 1), to_date: Date.new(2026, 12, 7)
      ).payload
      expect(payload["rows"].map { |row| row["shift_id"] }).to eq([ shift_a.id ])
      expect(payload["totals"]["worked_seconds"]).to eq(28_800)

      # Handed company B's group, company A's scope still returns nothing of B's.
      tampered = Timekeeping::WorkforceHoursExport.new(
        company: company_a, review_groups: [ group_b ], from_date: Date.new(2026, 12, 1), to_date: Date.new(2026, 12, 7)
      ).payload
      expect(tampered["rows"]).to eq([])

      events = Timekeeping::ActivityHistory.new(access: access, filters: { from_date: "2026-12-01", to_date: "2026-12-31" }).page["events"]
      expect(events.map { |event| event["shift_id"] }.compact.uniq).to eq([ shift_a.id ])
      expect(events.map { |event| event.dig("worker", "name") }.compact.uniq).to all(start_with("Ana"))

      tampered_access = access.with(group_ids: [ group_b.id ])
      tampered_events = Timekeeping::ActivityHistory.new(access: tampered_access, filters: { from_date: "2026-12-01", to_date: "2026-12-31" }).page["events"]
      expect(tampered_events.map { |event| event["shift_id"] }).not_to include(shift_b.id)

      expect {
        Timekeeping::WorkforceAccess.resolve!(company: company_a, actor: admin_a, controller_path: "api/v1/admin/timekeeping_workforce_exports",
          review_group_id: group_b.id)
      }.to raise_error(Timekeeping::ShiftReview::ForbiddenError)
    end

    TenantScope.with_company(company_b.id) do
      expect {
        Timekeeping::WorkforceAccess.resolve!(company: company_b, actor: admin_a, controller_path: "api/v1/admin/timekeeping_workforce_exports")
      }.to raise_error(Timekeeping::ShiftReview::ForbiddenError)
    end
  end
end
