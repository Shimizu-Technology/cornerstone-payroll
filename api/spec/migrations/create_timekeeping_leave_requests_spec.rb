# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261214180500_create_timekeeping_leave_requests")

RSpec.describe CreateTimekeepingLeaveRequests do
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Leave Rollback Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "leave-rollback-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "leave-rollback" })
  end
  let(:worker) { create(:user, role: :manager, organization: organization, company: company) }
  let(:employee) { create(:employee, company: company, department: nil) }

  def leave_schema_intact?(connection)
    connection.table_exists?(:timekeeping_leave_requests) &&
      connection.table_exists?(:timekeeping_leave_request_events) &&
      connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_scheduled_shifts_leave_conflict'").to_i == 1 &&
      connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'guard_timekeeping_leave_request_write'").to_i == 1
  end

  it "rolls back cleanly on an empty database and restores on re-apply" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(connection.table_exists?(:timekeeping_leave_requests)).to be(false)
        expect(connection.table_exists?(:timekeeping_leave_request_events)).to be(false)
        expect(connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_scheduled_shifts_leave_conflict'").to_i).to eq(0)
        expect(connection.select_value("SELECT count(*) FROM pg_proc WHERE proname LIKE '%timekeeping_leave%'").to_i).to eq(0)
        expect(connection.table_exists?(:timekeeping_scheduled_shifts)).to be(true)

        migration.suppress_messages { migration.up }
        expect(leave_schema_intact?(connection)).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        raise ActiveRecord::Rollback
      end
      expect(leave_schema_intact?(connection)).to be(true)
    end
  end

  it "does not let a NULL slip past the part-day minutes or the event transition checks" do
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      attrs = {
        company: company, clock_subject: subject, employee: employee, requested_by_user: worker, leave_type: "sick",
        start_date: Date.new(2026, 12, 9), end_date: Date.new(2026, 12, 9),
        starts_at: Time.utc(2026, 12, 8, 14), ends_at: Time.utc(2026, 12, 8, 18)
      }
      # A part day needs both minute values; one NULL used to evaluate to UNKNOWN and pass.
      [ { start_time_minutes: 540, end_time_minutes: nil }, { start_time_minutes: nil, end_time_minutes: 600 } ].each do |minutes|
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            TimekeepingLeaveRequest.new(**attrs, partial_day: true, **minutes).save!(validate: false)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_leave_requests_partial_check/)
      end

      # Only the submission event may have no from_status. The row guard triggers are
      # switched off inside this rolled-back transaction so the CHECK itself is what refuses it.
      request = TimekeepingLeaveRequest.create!(**attrs)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          ApplicationRecord.connection.execute("ALTER TABLE timekeeping_leave_request_events DISABLE TRIGGER USER")
          TimekeepingLeaveRequestEvent.new(company: company, leave_request: request, version: 1, event_type: "decision_undone",
            from_status: nil, to_status: "pending", actor_user: worker, actor_role: "reviewer", created_at: Time.current).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_leave_request_events_transition_check/)
    end

    ApplicationRecord.with_connection do |connection|
      guard = connection.select_value("SELECT pg_get_functiondef('guard_timekeeping_leave_request_event_insert'::regproc)")
      expect(guard).to include("previous_status IS DISTINCT FROM new.from_status").or include("previous_status IS DISTINCT FROM NEW.from_status")
    end
  end

  it "refuses to roll back while leave history is retained" do
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      request = TimekeepingLeaveRequest.create!(
        company: company, clock_subject: subject, employee: employee, requested_by_user: worker, leave_type: "sick",
        start_date: Date.new(2026, 12, 9), end_date: Date.new(2026, 12, 9),
        starts_at: Time.utc(2026, 12, 8, 14), ends_at: Time.utc(2026, 12, 9, 14)
      )
      TimekeepingLeaveRequestEvent.create!(company: company, leave_request: request, version: 0, event_type: "submitted",
        to_status: "pending", actor_user: worker, actor_role: "worker", created_at: Time.current)
    end

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          migration = described_class.new
          migration.suppress_messages { migration.down }
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(leave_schema_intact?(connection)).to be(true)
    end
  end
end
