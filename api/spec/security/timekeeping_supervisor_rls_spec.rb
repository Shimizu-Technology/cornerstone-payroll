# frozen_string_literal: true

require "rails_helper"

# p3.01 (#874): under enforced row-level security as the runtime role, a
# company-scoped time supervisor reviews only its assigned company's shifts.
# Another company's shift is invisible in its scope, and the other company
# refuses it outright.
RSpec.describe "Time supervisor RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, slug: "sup-rls-org-a-#{SecureRandom.hex(4)}") }
  let!(:org_b) { create(:organization, slug: "sup-rls-org-b-#{SecureRandom.hex(4)}") }
  let!(:company_a) { demo_company(org_a, "a") }
  let!(:company_b) { demo_company(org_b, "b") }
  let!(:sibling_a) { demo_company(org_a, "a2") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: org_a, company: company_a) }
  let!(:admin_b) { create(:user, role: :org_admin, organization: org_b, company: company_b) }
  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: org_a, company: company_a, email: "rls.sup@demo-clock.example")
  end
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, department: nil) } }
  let!(:employee_b) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_b, department: nil) } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "rls.sup@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def demo_company(org, key)
    create(:company,
      organization: org,
      name: "Supervisor RLS Demo #{key.upcase}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "sup-rls-#{key}-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "sup-rls-#{key}" })
  end

  def reviewed_shift!(company:, admin:, employee:, reviewer:)
    TenantScope.with_company(company.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin, expected_id: nil)
      CompanyAssignment.create!(user: reviewer, company: company, granted_by: admin) if reviewer.time_supervisor?
      group = TimekeepingReviewGroup.create!(company: company, name: "Team", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(
        company: company, review_group: group, user: reviewer, status: "active", assigned_by_user: admin, assigned_at: Time.current
      )
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      in_at = Time.zone.parse("2026-12-05 08:00:00 +10:00").utc
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject, employee: employee, review_group: group, version: 1,
        status: "active", assigned_by_user: admin, assigned_at: in_at - 1.hour
      )
      TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "phone",
        clocked_in_at: in_at, clocked_out_at: in_at + 8.hours,
        clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 5),
        workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
        worked_seconds: 28_800, paid_break_seconds: 0, unpaid_break_seconds: 0
      )
    end
  end

  it "keeps the supervisor's review inside its assigned company under enforced RLS" do
    shift_a = reviewed_shift!(company: company_a, admin: admin_a, employee: employee_a, reviewer: supervisor)
    shift_b = reviewed_shift!(company: company_b, admin: admin_b, employee: employee_b, reviewer: admin_b)
    review = Timekeeping::ShiftReview.new

    TenantScope.with_company(company_a.id) do
      expect(supervisor.supervisor_company_ids).to eq([ company_a.id ])
      expect(supervisor.accessible_company_ids).to eq([])
      payload = review.workspace_payload(company: company_a, actor: supervisor)
      expect(payload["shifts"].map { |row| row["id"] }).to eq([ shift_a.id.to_s ])

      # Company B's shift id is invisible inside company A's scope.
      expect(TimekeepingShift.where(id: shift_b.id)).to be_empty
      expect {
        review.shift_detail_payload(company: company_a, actor: supervisor, shift_id: shift_b.id)
      }.to raise_error(Timekeeping::ShiftReview::NotFoundError)
    end

    TenantScope.with_company(sibling_a.id) do
      expect(Timekeeping::ShiftReview.can_review_company?(user: supervisor, company: sibling_a)).to be(false)
    end

    TenantScope.with_company(company_b.id) do
      expect(Timekeeping::ShiftReview.can_review_company?(user: supervisor, company: company_b)).to be(false)
      expect { review.workspace_payload(company: company_b, actor: supervisor) }
        .to raise_error(Timekeeping::ShiftReview::ForbiddenError)
      expect { review.shift_detail_payload(company: company_b, actor: supervisor, shift_id: shift_b.id) }
        .to raise_error(Timekeeping::ShiftReview::ForbiddenError)
    end
  end
end
