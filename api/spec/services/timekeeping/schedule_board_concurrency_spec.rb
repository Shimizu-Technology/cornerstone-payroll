# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping::ScheduleBoard concurrency", type: :model do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  def thread_wait_seconds = 15

  let!(:organization) { create(:organization, slug: "board-conc-org-#{SecureRandom.hex(4)}") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Board Concurrency Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "board-conc-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "board-conc" })
  end
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company, email: "board-conc-admin-#{SecureRandom.hex(4)}@example.com") }
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:auth) { ->(_locked) { admin } }
  let(:board) { Timekeeping::ScheduleBoard.new }

  before { travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 7, 20, 0, 0)) }

  after do
    travel_back
    tables = %w[
      timekeeping_shift_attendances timekeeping_recovery_events timekeeping_clock_actions timekeeping_punches
      timekeeping_shifts timekeeping_scheduled_shifts timekeeping_schedule_presets timekeeping_review_group_reviewers
      timekeeping_worker_assignments timekeeping_review_groups timekeeping_clock_subjects company_module_switches audit_logs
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
        conn.execute("DELETE FROM users WHERE id = #{admin.id}")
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

  def preset_id
    @preset_id ||= TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      board.create_preset!(company: company, params: { name: "Day", start_time_minutes: 540, end_time_minutes: 1020 }, authorize: auth)[:id]
    end
  end

  it "lets exactly one of two overlapping bulk schedules win, with no deadlock" do
    id = preset_id
    request = -> { board.create_shifts!(company: company, params: { preset_id: id, employee_ids: [ employee.id ], work_dates: %w[2026-12-08] }, authorize: auth) }

    outcomes = run_concurrently(request, request)

    expect(outcomes.count { |outcome| outcome[:result] }).to eq(1)
    errors = outcomes.filter_map { |outcome| outcome[:error] }
    expect(errors.length).to eq(1)
    expect(errors.first).to be_a(Timekeeping::Assignments::ConflictError)
    expect(errors.first.code).to eq("scheduled_shift_overlap")
    expect(TenantScope.with_company(company.id) { TimekeepingScheduledShift.where(company_id: company.id).scheduled.count }).to eq(1)
  end

  it "never clears a scheduled shift that a concurrent staff-assisted entry matched" do
    id = preset_id
    # The worker joins the review group the day before the shift.
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 12, 0, 0))
    TenantScope.with_company(company.id) do
      group = TimekeepingReviewGroup.create!(company: company, name: "Front", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: admin, status: "active", assigned_by_user: admin,
        assigned_at: Time.current)
      board.assign_worker!(company: company, employee_id: employee.id, params: { review_group_id: group.id }, authorize: auth)
    end
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 7, 20, 0, 0))
    scheduled_id = TenantScope.with_company(company.id) do
      result = board.create_shifts!(company: company, params: { preset_id: id, employee_ids: [ employee.id ], work_dates: %w[2026-12-07] }, authorize: auth)
      result.dig(:scheduled_shifts, 0, :id)
    end

    clear = -> { board.clear_week!(company: company, params: { week_start: "2026-12-06", reason: "Test week", expected_count: 1, expected_clearable_shift_ids: [ scheduled_id ] }, authorize: auth) }
    entry = lambda do
      Timekeeping::StaffAssistedEntry.new.record!(
        company: company, actor: admin, employee_id: employee.id, action_key: "conc-entry",
        clocked_in_at: "2026-12-07T08:58:00+10:00", clocked_out_at: "2026-12-07T12:00:00+10:00",
        reason: "Clock refused during outage", recovery_source: "outage"
      )
    end

    outcomes = run_concurrently(clear, entry)

    expect(outcomes[1][:error]).to be_nil
    attendance = TenantScope.with_company(company.id) { TimekeepingShiftAttendance.where(company_id: company.id).sole }
    scheduled = TenantScope.with_company(company.id) { TimekeepingScheduledShift.where(company_id: company.id).sole }
    if outcomes[0][:error]
      # The entry won: it matched the shift and the clear saw the week change.
      expect(outcomes[0][:error].code).to eq("clear_week_changed")
      expect(attendance.scheduled_shift_id).to eq(scheduled.id)
      expect(scheduled).to be_scheduled
    else
      # The clear won: the entry then found nothing scheduled.
      expect(scheduled).to be_cleared
      expect(attendance).to have_attributes(scheduled_shift_id: nil, attendance_status: "unscheduled")
    end
    expect(TenantScope.with_company(company.id) { TimekeepingShiftAttendance.where(company_id: company.id).joins(:scheduled_shift).where(timekeeping_scheduled_shifts: { status: "cleared" }).count }).to eq(0)
  end
end
