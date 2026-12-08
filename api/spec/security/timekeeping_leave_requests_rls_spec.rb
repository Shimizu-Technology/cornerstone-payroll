# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping leave request RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:tables) { %w[timekeeping_leave_requests timekeeping_leave_request_events] }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company,
      name: "Leave RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "leave-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "leave-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      name: "Leave RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "leave-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "leave-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  # Any user row can request in a fixture; demo portal logins need an approved address.
  let!(:worker_a) { create(:user, role: :manager, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) } }

  around do |example|
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 8, 8, 0, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers the leave tables as direct-protected in RlsTables" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates leave requests and their history by company and keeps history append-only under RLS" do
    ids = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin_a, expected_id: nil)
      subject = TimekeepingClockSubject.create!(company: company_a, employee: employee_a, subject_kind: "employee")
      request = TimekeepingLeaveRequest.create!(
        company: company_a, clock_subject: subject, employee: employee_a, requested_by_user: worker_a, leave_type: "vacation",
        start_date: Date.new(2026, 12, 9), end_date: Date.new(2026, 12, 9),
        starts_at: Time.find_zone("Pacific/Guam").local(2026, 12, 9), ends_at: Time.find_zone("Pacific/Guam").local(2026, 12, 10)
      )
      event = TimekeepingLeaveRequestEvent.create!(company: company_a, leave_request: request, version: 0, event_type: "submitted",
        to_status: "pending", actor_user: worker_a, actor_role: "worker", created_at: Time.current)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM timekeeping_leave_requests WHERE id = #{request.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("UPDATE timekeeping_leave_requests SET start_date = start_date + 1 WHERE id = #{request.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /facts are immutable/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("UPDATE timekeeping_leave_requests SET status = 'approved' WHERE id = #{request.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /advances its version by one/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("UPDATE timekeeping_leave_request_events SET reason = 'rewritten' WHERE id = #{event.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM timekeeping_leave_request_events WHERE id = #{event.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      # A status change without its history event fails when constraints are checked.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          request.update_columns(status: "cancelled", version: 1, cancelled_at: Time.current, cancelled_by_user_id: worker_a.id)
          connection.execute("SET CONSTRAINTS timekeeping_leave_requests_history IMMEDIATE")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /needs its history event/)
      # An event that skips a step is refused.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          request.update_columns(status: "cancelled", version: 1, cancelled_at: Time.current, cancelled_by_user_id: worker_a.id)
          TimekeepingLeaveRequestEvent.create!(company: company_a, leave_request: request, version: 1, event_type: "cancellation_undone",
            from_status: "cancelled", to_status: "pending", actor_user: worker_a, actor_role: "worker", created_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /current version and status/)

      { request_id: request.id, event_id: event.id }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingLeaveRequest.where(id: ids[:request_id]).count).to eq(1)
      expect(TimekeepingLeaveRequestEvent.where(id: ids[:event_id]).count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingLeaveRequest.where(id: ids[:request_id]).count).to eq(0)
      expect(TimekeepingLeaveRequestEvent.where(id: ids[:event_id]).count).to eq(0)
    end

    expect { TimekeepingLeaveRequest.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_leave_requests/)
    expect { TimekeepingLeaveRequestEvent.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_leave_request_events/)
  end
end
