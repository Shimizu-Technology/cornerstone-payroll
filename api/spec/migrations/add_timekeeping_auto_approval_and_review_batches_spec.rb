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

  it "has Postgres reject an undone review batch with no undo reason, action key or fingerprint" do
    organization = create(:organization)
    company = demo_company_for(organization, "undo-details-check")
    admin = create(:user, role: :org_admin, organization: organization, company: company)
    batch_id = TenantScope.with_company(company.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      TimekeepingReviewBatch.create!(
        company: company, module_switch: activation, actor_user: admin, actor_role: "org_admin", review_status: "approved",
        reason: "Routine approvals", action_key: "undo-details-1", request_fingerprint: "a" * 64, status: "active",
        requested_count: 1, saved_count: 1, refused_count: 0, review_group_ids: [ 1 ], results_snapshot: [],
        finalized_at: Time.current.floor(6)
      ).id
    end

    complete = { "undo_reason" => "'Recheck'", "undo_action_key" => "'undo-1'", "undo_request_fingerprint" => "'#{'b' * 64}'" }
    ApplicationRecord.with_connection do |connection|
      complete.each_key do |missing|
        assignments = complete.merge(missing => "NULL").map { |column, value| "#{column} = #{value}" }.join(", ")
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute(<<~SQL)
              UPDATE timekeeping_review_batches
              SET status = 'undone', undone_at = now(), undone_by_user_id = #{admin.id}, #{assignments}
              WHERE id = #{batch_id}
            SQL
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_review_batches_lifecycle_check/), "#{missing} was accepted as NULL"
      end

      # All three present: the undo is accepted.
      assignments = complete.map { |column, value| "#{column} = #{value}" }.join(", ")
      ApplicationRecord.transaction(requires_new: true) do
        connection.execute(<<~SQL)
          UPDATE timekeeping_review_batches
          SET status = 'undone', undone_at = now(), undone_by_user_id = #{admin.id}, #{assignments}
          WHERE id = #{batch_id}
        SQL
        raise ActiveRecord::Rollback
      end
    end
  end
end
