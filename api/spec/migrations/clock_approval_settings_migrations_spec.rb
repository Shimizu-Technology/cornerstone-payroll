# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261222090000_add_accuracy_allowance_to_timekeeping_location_policies")
require Rails.root.join("db/migrate/20261222100000_add_clock_out_grace_to_timekeeping_clock_rules")

# Both settings migrations add one column and a check to an RLS table. Each is
# lock-safe and refuses to roll back over a saved value, even when the role
# running it is under forced row security with no company scope.
RSpec.describe "Clock approval settings migrations" do
  def migrate(migration, direction)
    migration.suppress_messages { migration.public_send(direction) }
  end

  def force_rls!(connection, table)
    connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
    connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
  end

  def rls_state(connection, table)
    connection.select_one(<<~SQL)
      SELECT relrowsecurity, relforcerowsecurity,
        (SELECT count(*) FROM pg_policies WHERE tablename = #{connection.quote(table)}) AS policies
      FROM pg_class WHERE relname = #{connection.quote(table)} AND relnamespace = current_schema()::regnamespace
    SQL
  end

  after do
    TimekeepingClockRule.reset_column_information
    TimekeepingLocationPolicy.reset_column_information
  end

  shared_examples "a lock-safe settings column" do
    let(:table) { described_class::TABLE.to_s }
    let(:column) { described_class::COLUMN }

    def column?(connection) = connection.column_exists?(table, column)

    it "rolls back and comes up again, repeatably, leaving the table's row security and policies as they were" do
      ApplicationRecord.with_connection do |connection|
        before = rls_state(connection, table)
        expect(before["policies"].to_i).to be >= 1
        ApplicationRecord.transaction(requires_new: true) do
          2.times { migrate(described_class.new, :down) }
          expect(column?(connection)).to be(false)
          expect(connection.check_constraints(table).map(&:name)).not_to include(described_class::CHECK.to_s)

          2.times { migrate(described_class.new, :up) }
          expect(column?(connection)).to be(true)
          check = connection.check_constraints(table).find { |c| c.name == described_class::CHECK.to_s }
          expect(check).to be_present
          expect(check.validated?).to be(true)
          expect(rls_state(connection, table)).to eq(before)
          raise ActiveRecord::Rollback
        end
        expect(column?(connection)).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
      end
    end

    it "adds the column under a 5s lock timeout, and validates the check under a session lock timeout" do
      ApplicationRecord.with_connection do |connection|
        ApplicationRecord.transaction(requires_new: true) do
          migrate(described_class.new, :down)
          migration = described_class.new
          seen = {}
          allow(migration).to receive(:add_column).and_wrap_original do |original, *args, **options|
            seen[:add_column] = connection.select_value("SHOW lock_timeout")
            original.call(*args, **options)
          end
          allow(migration).to receive(:validate_check_constraint).and_wrap_original do |original, *args, **options|
            seen[:validate] = connection.select_value("SHOW lock_timeout")
            original.call(*args, **options)
          end
          migrate(migration, :up)
          expect(seen).to eq(add_column: "5s", validate: "5s")
          raise ActiveRecord::Rollback
        end
      end
    end

    it "restores the session lock timeout after validating, even when validation fails" do
      ApplicationRecord.with_connection do |connection|
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("SET lock_timeout = '17s'")
          migration = described_class.new
          expect { migration.send(:with_session_lock_timeout) { raise ActiveRecord::LockWaitTimeout, "lock timeout" } }
            .to raise_error(ActiveRecord::LockWaitTimeout)
          expect(connection.select_value("SHOW lock_timeout")).to eq("17s")
          raise ActiveRecord::Rollback
        end
      end
    end

    it "has Postgres refuse a value out of range" do
      row = saved_row!(in_range_value)
      expect { TenantScope.with_company(row.company_id) { row.update_columns(column => out_of_range_value) } }
        .to raise_error(ActiveRecord::StatementInvalid, /#{described_class::CHECK}/)
    end

    it "refuses to roll back over a saved value, with RLS forced and no company scope set" do
      saved_row!(retained_value)
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, table)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("RESET app.current_company_id")
            migrate(described_class.new, :down)
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /#{Regexp.escape(described_class::RETAINED_MESSAGE)}/)
        expect(column?(connection)).to be(true)
      end
    end

    it "rolls back when every row still has the default" do
      saved_row!(default_value)
      ApplicationRecord.with_connection do |connection|
        ApplicationRecord.transaction(requires_new: true) do
          migrate(described_class.new, :down)
          expect(column?(connection)).to be(false)
          raise ActiveRecord::Rollback
        end
      end
    end

    # An owner the forced policy applies to would see no rows under another
    # company's scope and drop the saved value. With row_security off it fails closed.
    it "fails closed for a NOSUPERUSER, NOBYPASSRLS owner under forced RLS instead of seeing no rows" do
      row = saved_row!(retained_value)
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, table)
        role = "settings_owner_#{SecureRandom.hex(4)}"
        connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
        connection.execute("ALTER TABLE #{table} OWNER TO #{role}")
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            connection.execute("SET LOCAL app.current_company_id = '#{row.company_id + 1_000_000}'")
            connection.execute("SET LOCAL ROLE #{role}")
            expect(connection.select_value("SELECT count(*) FROM #{table}")).to eq(0)
            migrate(described_class.new, :down)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
        expect(column?(connection)).to be(true)
      end
    end
  end

  describe AddClockOutGraceToTimekeepingClockRules do
    let(:in_range_value) { 30 }
    let(:out_of_range_value) { 31 }
    let(:retained_value) { 5 }
    let(:default_value) { nil }

    def saved_row!(grace)
      company = demo_company_for(create(:organization), "clock-out-grace-#{SecureRandom.hex(3)}")
      TenantScope.with_company(company.id) do
        TimekeepingClockRule.create!(company: company, auto_approve_clock_out_grace_minutes: grace)
      end
    end

    it_behaves_like "a lock-safe settings column"
  end

  describe AddAccuracyAllowanceToTimekeepingLocationPolicies do
    let(:in_range_value) { 250 }
    let(:out_of_range_value) { 251 }
    let(:retained_value) { 250 }
    let(:default_value) { 100 }

    def saved_row!(meters)
      organization = create(:organization)
      company = demo_company_for(organization, "gps-allowance-#{SecureRandom.hex(3)}")
      user = create(:user, role: :org_admin, organization: organization, company: company)
      TenantScope.with_company(company.id) do
        TimekeepingLocationPolicy.create!(company: company, enforcement: "flag", unavailable_action: "block",
          updated_by_user: user, accuracy_allowance_meters: meters)
      end
    end

    it_behaves_like "a lock-safe settings column"
  end
end
