# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261214034500_create_guam_ccpwr_schedules")

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards.
RSpec.describe CreateGuamCcpwrSchedules, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") { yield }
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    GuamCcpwrSchedule.reset_column_information
  end

  def table?
    connection.select_value("SELECT to_regclass('guam_ccpwr_schedules') IS NOT NULL")
  end

  it "rolls back cleanly and comes back up with its guard and all 14 seeded GDOL 2026-08-24 rows" do
    rolled_back do
      migration.down
      expect(table?).to be(false)

      migration.up
      GuamCcpwrSchedule.reset_column_information
      rows = GuamCcpwrSchedule.order(:occupation_key)
      expect(rows.size).to eq(14)
      expect(rows).to all(be_valid)
      expect(rows.to_h { |row| [ row.occupation_key, row.hourly_rate ] })
        .to eq(GuamCcpwrScheduleSeeds::ROWS.to_h { |row| [ row[:occupation_key], BigDecimal(row[:hourly_rate]) ] })
      expect(rows.map(&:source_sha256).uniq).to eq([ GuamCcpwrScheduleSeeds::SOURCE_SHA256 ])
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "rejects a NaN hourly rate in the database" do
    rolled_back do
      migration.down
      migration.up
      expect do
        connection.transaction(requires_new: true) do
          connection.execute(<<~SQL)
            INSERT INTO guam_ccpwr_schedules (occupation_key, occupation_name, hourly_rate, version, effective_from,
              source_url, source_document_date, source_sha256, source_reference, approved_at, created_at, updated_at)
            SELECT 'nan_probe', 'NaN probe', 'NaN'::numeric, 1, effective_from, source_url, source_document_date,
              source_sha256, source_reference, approved_at, now(), now()
            FROM guam_ccpwr_schedules WHERE occupation_key = 'carpenters' AND version = 1
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /guam_ccpwr_schedules_hourly_rate_positive/)
    end
  end

  it "refuses to roll back once a later schedule version exists" do
    rolled_back do
      migration.down
      migration.up
      GuamCcpwrSchedule.reset_column_information
      v1 = GuamCcpwrSchedule.find_by!(occupation_key: "carpenters", version: 1)
      GuamCcpwrSchedule.where(id: v1.id).update_all(effective_to: Date.new(2028, 8, 23), updated_at: Time.current)
      GuamCcpwrSchedule.create!(
        v1.attributes.slice("occupation_key", "occupation_name", "hourly_rate",
          "source_url", "source_document_date", "source_sha256", "source_reference")
          .merge(version: 2, effective_from: Date.new(2028, 8, 24), approved_at: Time.current)
      )

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /beyond the seeded 2026-08-24 schedule must be retained/)
    end
  end
end
