# frozen_string_literal: true

require "rails_helper"

# p3.05 (#878): an approved leave request and a scheduled shift for the same
# worker never both commit, whether the writers go through the services
# (Company FOR UPDATE) or straight to the database (per-worker advisory lock
# in both guard triggers).
RSpec.describe "Leave and schedule conflict concurrency", type: :model do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  def thread_wait_seconds = 15

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let!(:organization) { create(:organization, slug: "leave-conc-org-#{SecureRandom.hex(4)}") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Leave Concurrency Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "leave-conc-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "leave-conc" })
  end
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company, email: "leave-conc-admin-#{SecureRandom.hex(4)}@example.com") }
  let!(:requester) { create(:user, role: :manager, organization: organization, company: company, email: "leave-conc-req-#{SecureRandom.hex(4)}@example.com") }
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:auth) { ->(_locked) { admin } }

  before { travel_to(guam.local(2026, 12, 7, 20, 0, 0)) }

  after do
    travel_back
    tables = %w[
      timekeeping_leave_request_events timekeeping_leave_requests timekeeping_scheduled_shifts timekeeping_schedule_presets
      timekeeping_clock_subjects company_module_switches audit_logs
    ]
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      conn.transaction do
        conn.execute("SET LOCAL lock_timeout = '5s'")
        conn.execute("SET LOCAL row_security = off")
        tables.each { |table| conn.execute("ALTER TABLE #{table} DISABLE TRIGGER ALL") }
        tables.each { |table| conn.execute("DELETE FROM #{table} WHERE company_id = #{company.id}") }
        %w[employee_compensation_changes employee_status_events employee_work_profiles employee_wage_rates employees].each do |table|
          conn.execute("DELETE FROM #{table} WHERE company_id = #{company.id}")
        end
        conn.execute("DELETE FROM users WHERE id IN (#{admin.id}, #{requester.id})")
        conn.execute("DELETE FROM companies WHERE id = #{company.id}")
        conn.execute("DELETE FROM organizations WHERE id = #{organization.id}")
        tables.each { |table| conn.execute("ALTER TABLE #{table} ENABLE TRIGGER ALL") }
      end
    end
  end

  def run_concurrently(*blocks)
    gate = Queue.new
    outcomes = Array.new(blocks.length) { {} }
    threads = blocks.each_with_index.map do |block, index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          gate.pop
          TenantScope.with_company(company.id) { outcomes[index][:result] = block.call }
        end
      rescue StandardError => error
        outcomes[index][:error] = error
      end
    end
    blocks.length.times { gate << :go }
    threads.each { |thread| raise "thread did not finish within #{thread_wait_seconds}s" unless thread.join(thread_wait_seconds) }
    outcomes
  end

  def pending_request!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil) unless ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)
      ApplicationRecord.transaction do
        subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: employee, subject_kind: "employee")
        request = TimekeepingLeaveRequest.create!(
          company: company, clock_subject: subject, employee: employee, requested_by_user: requester, leave_type: "vacation",
          start_date: Date.new(2026, 12, 9), end_date: Date.new(2026, 12, 9),
          starts_at: guam.local(2026, 12, 9), ends_at: guam.local(2026, 12, 10)
        )
        TimekeepingLeaveRequestEvent.create!(company: company, leave_request: request, version: 0, event_type: "submitted",
          to_status: "pending", actor_user: requester, actor_role: "worker", created_at: Time.current)
        request
      end
    end
  end

  def counts
    TenantScope.with_company(company.id) do
      [
        TimekeepingLeaveRequest.where(company_id: company.id, status: "approved").count,
        TimekeepingScheduledShift.where(company_id: company.id, status: "scheduled").count
      ]
    end
  end

  it "lets exactly one of a concurrent approval and an overlapping schedule win through the services" do
    request = pending_request!
    approve = -> { Timekeeping::LeaveRequests.new.approve!(company: company, actor: admin, id: request.id, expected_version: 0) }
    schedule = lambda do
      Timekeeping::ScheduleBoard.new.create_shifts!(
        company: company, authorize: auth,
        params: { employee_ids: [ employee.id ], work_dates: %w[2026-12-09], start_time_minutes: 540, end_time_minutes: 1020 }
      )
    end

    outcomes = run_concurrently(approve, schedule)

    expect(outcomes.count { |outcome| outcome[:result] }).to eq(1)
    error = outcomes.filter_map { |outcome| outcome[:error] }.sole
    expect(error).to be_a(Timekeeping::Assignments::ConflictError)
    expect(%w[leave_schedule_conflict approved_leave_conflict]).to include(error.code)
    expect(counts.sum).to eq(1)
  end

  [ :approve_first, :schedule_first ].each do |order|
    it "serializes raw database writers on the per-worker lock (#{order})" do
      request = pending_request!
      subject_id = request.clock_subject_id
      started = Queue.new

      approve = lambda do
        ApplicationRecord.transaction do
          request.reload.update_columns(status: "approved", version: 1, decided_at: Time.current, decided_by_user_id: admin.id)
          TimekeepingLeaveRequestEvent.create!(company: company, leave_request: request, version: 1, event_type: "approved",
            from_status: "pending", to_status: "approved", actor_user: admin, actor_role: "reviewer", created_at: Time.current)
          started << :approve if order == :approve_first
          sleep 0.5 if order == :approve_first
        end
      end
      schedule = lambda do
        ApplicationRecord.transaction do
          TimekeepingScheduledShift.create!(company: company, clock_subject_id: subject_id, employee: employee, work_date: Date.new(2026, 12, 9),
            starts_at: guam.local(2026, 12, 9, 9), ends_at: guam.local(2026, 12, 9, 17), status: "scheduled", created_by_user: admin)
          started << :schedule if order == :schedule_first
          sleep 0.5 if order == :schedule_first
        end
      end

      first, second = order == :approve_first ? [ approve, schedule ] : [ schedule, approve ]
      outcomes = Array.new(2) { {} }
      threads = [ first, second ].each_with_index.map do |block, index|
        Thread.new do
          started.pop if index == 1
          ActiveRecord::Base.connection_pool.with_connection do
            TenantScope.with_company(company.id) { outcomes[index][:result] = block.call }
          end
        rescue StandardError => error
          outcomes[index][:error] = error
        end
      end
      threads.each { |thread| raise "thread did not finish within #{thread_wait_seconds}s" unless thread.join(thread_wait_seconds) }

      expect(outcomes[0][:error]).to be_nil
      expect(outcomes[1][:error]).to be_a(ActiveRecord::StatementInvalid)
      expect(outcomes[1][:error].message).to match(/Approved leave conflicts/)
      expect(counts).to eq(order == :approve_first ? [ 1, 0 ] : [ 0, 1 ])
    end
  end
end
