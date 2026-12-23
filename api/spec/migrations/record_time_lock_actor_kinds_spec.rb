# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221030000_record_time_lock_actor_kinds")

RSpec.describe RecordTimeLockActorKinds do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Lock Kind Backfill Client") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:manager) do
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company).tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end
  let(:migration) { described_class.new }

  def lock!(starts_on, by:, status: "locked", unlocked_by: nil)
    TenantScope.with_company(company.id) do
      lock = TimekeepingPeriodLock.create!(company: company, starts_on: starts_on, ends_on: starts_on, status: "locked", lock_reason: "Reviewed",
        locked_by_user: by, locked_at: Time.current, action_key: "lock-#{starts_on}", request_fingerprint: SecureRandom.hex(32))
      if status == "unlocked"
        lock.update!(status: "unlocked", unlock_reason: "Fix", unlocked_by_user: unlocked_by, unlocked_at: Time.current, unlock_action_key: "unlock-#{starts_on}")
      end
      lock
    end
  end

  def kinds
    ApplicationRecord.connection.select_rows(<<~SQL)
      SELECT starts_on::text, locked_by_kind, unlocked_by_kind FROM timekeeping_period_locks
      WHERE company_id = #{company.id} ORDER BY starts_on
    SQL
  end

  it "backfills existing locks, unlocked ones included, and then keeps a lock's kind fixed" do
    lock!(Date.new(2026, 12, 1), by: admin, status: "unlocked", unlocked_by: manager)
    lock!(Date.new(2026, 12, 2), by: manager)

    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        expect(connection.column_exists?(:timekeeping_period_locks, :locked_by_kind)).to be(false)
        migration.suppress_messages { migration.up }
        TimekeepingPeriodLock.reset_column_information

        expect(kinds).to eq([ %w[2026-12-01 cornerstone your_team], [ "2026-12-02", "your_team", nil ] ])
        expect do
          connection.transaction(requires_new: true) do
            connection.execute("UPDATE timekeeping_period_locks SET locked_by_kind = 'cornerstone' WHERE company_id = #{company.id} AND starts_on = '2026-12-02'")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
        expect(connection.select_value("SELECT tgenabled FROM pg_trigger WHERE tgname = 'timekeeping_period_locks_lifecycle'")).to eq("O")
        raise ActiveRecord::Rollback
      end
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  ensure
    TimekeepingPeriodLock.reset_column_information
  end
end
