# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261212174524_add_native_ids_to_payroll_crosswalk_tables")

# p4.04 (#996). Runs inside one transaction that is rolled back: PostgreSQL
# DDL is transactional, so the schema is untouched afterwards.
RSpec.describe AddNativeIdsToPayrollCrosswalkTables, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:native_columns) do
    {
      "work_hour_client_links" => %w[native_tax_client_id],
      "work_hour_rows" => %w[native_tax_client_id native_category_id native_task_id native_user_id native_entry_ids],
      "work_hour_staff_links" => %w[native_user_id],
      "timekeeping_work_lines" => %w[native_tax_client_id native_category_id native_task_id]
    }
  end

  def rolled_back
    ApplicationRecord.transaction do
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    [ WorkHourClientLink, WorkHourRow, WorkHourStaffLink, TimekeepingWorkLine ].each(&:reset_column_information)
  end

  def validated_checks
    connection.select_rows(<<~SQL).to_h
      SELECT conname, convalidated FROM pg_constraint
      WHERE conname IN (#{(described_class::CHECKS.values + [ described_class::ENTRY_IDS_CHECK ]).map { |name| connection.quote(name) }.join(', ')})
    SQL
  end

  def columns(table)
    connection.columns(table).map(&:name)
  end

  def work_line_guard
    connection.select_value(<<~SQL)
      SELECT p.proname FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
      WHERE t.tgrelid = 'timekeeping_work_lines'::regclass AND t.tgname = 'timekeeping_work_lines_append_only'
    SQL
  end

  it "rolls back to the legacy columns and the append-only work line guard, and comes back up" do
    rolled_back do
      migration.down
      native_columns.each { |table, natives| expect(columns(table) & natives).to be_empty }
      expect(columns("work_hour_rows")).to include("tax_client_id", "category_id", "task_id", "tax_user_id", "entry_ids")
      expect(work_line_guard).to eq("protect_timekeeping_work_line_evidence")
      expect(connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'protect_timekeeping_work_line_native_ids'")).to eq(0)

      migration.up
      native_columns.each { |table, natives| expect(columns(table)).to include(*natives) }
      expect(work_line_guard).to eq("protect_timekeeping_work_line_native_ids")
      expect(validated_checks.size).to eq(5)
      expect(validated_checks.values).to all(be(true))
      expect(DatabaseIntegrity.verify!(connection)).to be(true)

      # Every step can be repeated after an interruption.
      migration.up
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "keeps every legacy ID as it was and checks each native ID against its legacy column" do
    # Every write, the organization included, rolls back with the transaction:
    # this group runs without transactional tests.
    rolled_back do
      organization = create(:organization)
      import = WorkHourImport.create!(organization: organization, status: "succeeded", trigger: "manual",
        range_start: Date.new(2026, 1, 1), range_end: Date.new(2026, 1, 31))
      link = WorkHourClientLink.create!(organization: organization, tax_client_id: 1, disposition: "internal")
      staff = WorkHourStaffLink.create!(organization: organization, tax_user_id: 2, disposition: "no_payroll")
      row = WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: 2, tax_client_id: 1,
        client_name: "Legacy client 1", approval_state: "approved", hours: 1, work_date: Date.new(2026, 1, 10), entry_ids: [ 5 ])
      expect(row.reload.native_entry_ids).to eq([])

      {
        "UPDATE work_hour_client_links SET native_tax_client_id = 0 WHERE id = #{link.id}" => /work_hour_client_links_native_ids_check/,
        "UPDATE work_hour_staff_links SET native_user_id = 0 WHERE id = #{staff.id}" => /work_hour_staff_links_native_ids_check/,
        "UPDATE work_hour_staff_links SET native_user_id = -5 WHERE id = #{staff.id}" => /work_hour_staff_links_native_ids_check/,
        "UPDATE work_hour_rows SET native_category_id = 3 WHERE id = #{row.id}" => /work_hour_rows_native_ids_check/,
        "UPDATE work_hour_rows SET native_user_id = -1 WHERE id = #{row.id}" => /work_hour_rows_native_ids_check/,
        "UPDATE work_hour_rows SET native_entry_ids = '{}'::jsonb WHERE id = #{row.id}" => /work_hour_rows_native_entry_ids_check/
      }.each do |sql, message|
        expect { ApplicationRecord.transaction(requires_new: true) { connection.execute(sql) } }
          .to raise_error(ActiveRecord::StatementInvalid, message)
      end
      connection.execute("UPDATE work_hour_rows SET native_tax_client_id = 2, native_user_id = 9 WHERE id = #{row.id}")

      migration.down
      WorkHourRow.reset_column_information
      expect(WorkHourRow.find(row.id).slice(:tax_user_id, :tax_client_id, :entry_ids).values).to eq([ 2, 1, [ 5 ] ])
      migration.up
      WorkHourRow.reset_column_information
      expect(WorkHourRow.find(row.id).slice(:tax_client_id, :native_tax_client_id, :native_entry_ids).values).to eq([ 1, nil, [] ])
    end
  end
end
