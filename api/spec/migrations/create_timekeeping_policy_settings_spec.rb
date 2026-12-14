# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207150100_create_timekeeping_policy_settings")

# p1.08 B5 (defaults-policy-research-memo 3.2): rollback parity with the kiosk
# settings table. The down refuses whenever any company has a row.
RSpec.describe CreateTimekeepingPolicySettings do
  let(:company) { create(:company) }
  let(:table) { "timekeeping_policy_settings" }
  let(:check_names) do
    %w[
      tk_policy_settings_long_break_pay_policy_check tk_policy_settings_long_meal_check tk_policy_settings_long_rest_check
      tk_policy_settings_stale_shift_check tk_policy_settings_post_schedule_check tk_policy_settings_unscheduled_long_shift_check
      tk_policy_settings_late_delivery_check tk_policy_settings_meal_reporting_check tk_policy_settings_wording_approval_pair_check
      tk_policy_settings_wording_note_check tk_policy_settings_version_check
    ]
  end

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def force_rls!(connection, *tables)
    tables.each do |name|
      connection.execute("ALTER TABLE #{name} ENABLE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE #{name} FORCE ROW LEVEL SECURITY")
    end
  end

  after { TimekeepingPolicySetting.reset_column_information }

  # After B6 (20261207150000), before the work lines (20261207160000).
  it "owns its migration version alone" do
    versions = Dir[Rails.root.join("db/migrate/*.rb")].map { |path| File.basename(path).to_i }
    expect(versions.count(20_261_207_150_100)).to eq(1)
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the table, guards, checks and tenant policy with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        force_rls!(connection, "non_employee_checks") if enforced

        migrate(:down)
        expect(connection.table_exists?(table)).to be(false)
        expect(connection.select_value("SELECT to_regprocedure('protect_timekeeping_policy_settings()')::text")).to be_nil

        migrate(:up)
        expect(connection.check_constraints(table).map(&:name)).to match_array(check_names)
        expect(connection.index_exists?(table, :company_id, unique: true, name: "idx_tk_policy_settings_company")).to be(true)
        expect(connection.indexes(table).find { |index| index.name == "idx_tk_policy_settings_updated_by" }.where)
          .to eq("(updated_by_user_id IS NOT NULL)")
        expect(connection.foreign_keys(table).map { |key| [ key.to_table, key.column, key.on_delete ] }).to match_array([
          [ "companies", "company_id", :restrict ],
          [ "users", "updated_by_user_id", :restrict ],
          [ "users", "kiosk_wording_approved_by_user_id", :restrict ]
        ])
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        # SET LOCAL, so it lasts only for the migration's transaction.
        expect(connection.select_value("SHOW lock_timeout")).to eq("5s")
      end
    end
  end

  it "rolls back an empty table under forced RLS" do
    ApplicationRecord.with_connection do |connection|
      force_rls!(connection, table)
      migrate(:down)
      expect(connection.table_exists?(table)).to be(false)
    end
  end

  it "refuses to roll back once any company has a row, even with RLS forced and no company scope set" do
    TenantScope.with_company(company.id) { TimekeepingPolicySetting.create!(company: company) }
    ApplicationRecord.with_connection do |connection|
      force_rls!(connection, table)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("RESET app.current_company_id")
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /policy settings must be retained/)
      expect(connection.table_exists?(table)).to be(true)
      expect(TenantScope.with_company(company.id) { TimekeepingPolicySetting.count }).to eq(1)
    end
  end

  # An owner the forced policy applies to sees no rows under another tenant's
  # scope and would drop the settings. With row_security off it fails closed.
  it "turns row security off for its check, so a NOSUPERUSER NOBYPASSRLS owner fails closed instead of seeing no rows" do
    TenantScope.with_company(company.id) { TimekeepingPolicySetting.create!(company: company) }
    ApplicationRecord.with_connection do |connection|
      force_rls!(connection, table)
      role = "policy_settings_owner_#{SecureRandom.hex(4)}"
      connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      connection.execute("ALTER TABLE #{table} OWNER TO #{role}")
      connection.execute("GRANT SELECT, UPDATE ON #{table} TO #{role}")
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("SET LOCAL app.current_company_id = '#{company.id + 1_000_000}'")
          connection.execute("SET LOCAL ROLE #{role}")
          expect(connection.select_value("SELECT count(*) FROM #{table}")).to eq(0)
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect(connection.table_exists?(table)).to be(true)
    end
  end
end
