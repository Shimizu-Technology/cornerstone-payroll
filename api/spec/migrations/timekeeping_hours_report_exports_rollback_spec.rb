# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261211040000_create_timekeeping_hours_report_exports")

RSpec.describe "Timekeeping hours report exports rollback" do
  let(:company) { create(:company, name: "Hours Export Rollback Client") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:migration) { CreateTimekeepingHoursReportExports.new }

  def roll_back!
    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      yield if block_given?
      raise ActiveRecord::Rollback
    end
  end

  it "rolls back on an empty database and comes back up with RLS and the append-only guard" do
    ApplicationRecord.with_connection do |connection|
      roll_back! do
        expect(connection.table_exists?(:timekeeping_hours_report_exports)).to be(false)
        expect(connection.select_value("SELECT to_regproc('protect_timekeeping_hours_report_exports')")).to be_nil
        migration.suppress_messages { migration.up }
        expect(connection.table_exists?(:timekeeping_hours_report_exports)).to be(true)
        forced = connection.select_value(<<~SQL)
          SELECT relforcerowsecurity FROM pg_class
          WHERE relname = 'timekeeping_hours_report_exports' AND relnamespace = current_schema()::regnamespace
        SQL
        rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
        expect(forced).to eq(rls_enforced)
        expect(connection.select_value("SELECT count(*) FROM pg_policies WHERE tablename = 'timekeeping_hours_report_exports'").to_i).to be >= 1
        expect(connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_hours_report_exports_append_only'").to_i).to eq(1)
      end
      expect(connection.table_exists?(:timekeeping_hours_report_exports)).to be(true)
    end
  end

  it "refuses to drop saved exports" do
    TenantScope.with_company(company.id) do
      bytes = "Staff hours summary\n"
      TimekeepingHoursReportExport.create!(
        company: company, reference: "HR-ROLLBACK-1", export_kind: "summary_csv", period_start: Date.new(2026, 12, 1),
        period_end: Date.new(2026, 12, 7), period_source: "custom", scope: {}, summary: { "totals" => {} }, readiness: "complete",
        content_sha256: Digest::SHA256.hexdigest(bytes), source_fingerprint: "c" * 64, file_name: "summary.csv", content_type: "text/csv",
        byte_size: bytes.bytesize, content: bytes, created_by_user: admin, created_at: Time.current
      )
    end

    expect { roll_back! }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    ApplicationRecord.with_connection do |connection|
      expect(connection.table_exists?(:timekeeping_hours_report_exports)).to be(true)
    end
  end
end
