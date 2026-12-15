# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261215063000_add_timekeeping_auto_approval_and_review_batches")

RSpec.describe AddTimekeepingAutoApprovalAndReviewBatches do
  # CONCURRENTLY cannot run inside the example's transaction.
  let(:migration) { KioskPlainIndexMigration.wrap(described_class.new) }

  def intact?(connection)
    connection.table_exists?(:timekeeping_review_batches) &&
      connection.column_exists?(:timekeeping_clock_rules, :auto_approve_ordinary_shifts) &&
      connection.column_exists?(:timekeeping_clock_rules, :auto_approve_max_minutes) &&
      connection.column_exists?(:timekeeping_shift_review_decisions, :decision_source) &&
      connection.column_exists?(:timekeeping_shift_review_decisions, :review_batch_id) &&
      connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_review_batches_lifecycle'").to_i == 1
  end

  it "rolls back on an empty database and comes back up with guards, constraints, and RLS policies" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        expect(connection.table_exists?(:timekeeping_review_batches)).to be(false)
        expect(connection.column_exists?(:timekeeping_clock_rules, :auto_approve_ordinary_shifts)).to be(false)
        expect(connection.column_exists?(:timekeeping_shift_review_decisions, :review_batch_id)).to be(false)
        expect(connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'protect_timekeeping_review_batches'").to_i).to eq(0)

        migration.suppress_messages { migration.up }
        expect(intact?(connection)).to be(true)
        rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
        forced = connection.select_value(<<~SQL)
          SELECT relforcerowsecurity FROM pg_class
          WHERE relname = 'timekeeping_review_batches'
            AND relnamespace = current_schema()::regnamespace
        SQL
        expect(forced).to eq(rls_enforced)
        expect(connection.select_value("SELECT count(*) FROM pg_policies WHERE tablename = 'timekeeping_review_batches'").to_i).to be >= 1
        raise ActiveRecord::Rollback
      end
      expect(intact?(connection)).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back while auto-approval rules or review batch history are retained" do
    company = demo_company_for(create(:organization), "auto-approve-rollback")
    TenantScope.with_company(company.id) do
      TimekeepingClockRule.create!(company: company, auto_approve_ordinary_shifts: true, auto_approve_max_minutes: 480)
    end

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(intact?(connection)).to be(true)
    end
  end
end
