# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261227150000_allow_system_long_break_reviews")

# Piece 1b: the 12-hour automatic close records a long-break review with
# capture_channel "system" and nobody on record.
RSpec.describe AllowSystemLongBreakReviews do
  let(:table) { :timekeeping_shift_exceptions }
  let(:changed) { described_class::CHECKS.keys.map(&:to_s) + [ described_class::SYSTEM_CHECK.to_s ] }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def definition(connection, name)
    connection.check_constraints(table).find { |constraint| constraint.name == name.to_s }&.expression
  end

  def not_validated(connection)
    connection.select_values("SELECT conname FROM pg_constraint WHERE conrelid = 'timekeeping_shift_exceptions'::regclass AND NOT convalidated")
  end

  # Foreign keys and triggers off, so a bare row can stand in for history; the checks still apply.
  def insert_row!(connection, overrides = {})
    columns = {
      company_id: 1, clock_subject_id: 1, employee_id: 1, shift_id: 1, module_switch_id: 1, actor_user_id: 1,
      employee_account_link_id: 1, exception_type: "long_break_review", authority_kind: "worker_report",
      capture_channel: "phone", recorded_at: "2026-12-08 00:00:00", work_date: "2026-12-08",
      workweek_started_on: "2026-12-06", timezone: "Pacific/Guam", reason: "Review", evidence_summary: "Evidence",
      client_action_key: "spec-#{SecureRandom.hex(4)}", metadata: { "break_id" => "1" }, created_at: "2026-12-08 00:00:00"
    }.merge(overrides)
    ApplicationRecord.transaction(requires_new: true) do
      connection.execute("SET LOCAL session_replication_role = replica")
      values = columns.values.map { |value| connection.quote(value.is_a?(Hash) ? value.to_json : value) }.join(", ")
      connection.execute("INSERT INTO #{table} (#{columns.keys.join(', ')}) VALUES (#{values})")
    end
  end

  def system_row(overrides = {})
    { capture_channel: "system", actor_user_id: nil, employee_account_link_id: nil }.merge(overrides)
  end

  def force_rls!(connection)
    connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
    connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
  end

  it "goes down and up again with phone, staff and kiosk reviews in the table, leaving them as they were" do
    ApplicationRecord.with_connection do |connection|
      insert_row!(connection)
      insert_row!(connection, capture_channel: "manual_recovery", employee_account_link_id: nil, metadata: { "break_id" => "2" })
      insert_row!(connection, capture_channel: "kiosk", actor_user_id: nil, employee_account_link_id: nil, kiosk_device_id: 1,
        kiosk_session_id: 1, metadata: { "break_id" => "3" })
      before = connection.select_rows("SELECT id, capture_channel, actor_user_id FROM #{table} ORDER BY id")

      migrate(:down)
      expect(definition(connection, :timekeeping_shift_exceptions_actor_check)).not_to include("system")
      expect(definition(connection, described_class::SYSTEM_CHECK)).to be_nil
      expect { insert_row!(connection, system_row(metadata: { "break_id" => "4" })) }.to raise_error(ActiveRecord::StatementInvalid, /check constraint/)
      expect(not_validated(connection)).to be_empty

      migrate(:up)
      expect(not_validated(connection)).to be_empty
      changed.each { |name| expect(definition(connection, name)).to include("system") }
      expect(connection.select_rows("SELECT id, capture_channel, actor_user_id FROM #{table} ORDER BY id")).to eq(before)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "lets the system write a long-break review with nobody on record, and nothing else" do
    ApplicationRecord.with_connection do |connection|
      expect { insert_row!(connection, system_row) }.not_to raise_error
      refusals = [
        system_row(exception_type: "meal_waiver", worker_consented: true, metadata: {}),
        system_row(actor_user_id: 1, metadata: { "break_id" => "5" }),
        system_row(employee_account_link_id: 1, metadata: { "break_id" => "6" }),
        system_row(kiosk_device_id: 1, kiosk_session_id: 1, metadata: { "break_id" => "7" }),
        system_row(employee_id: nil, metadata: { "break_id" => "8" }),
        # Every other channel still needs a person.
        { capture_channel: "manual_recovery", actor_user_id: nil, employee_account_link_id: nil, metadata: { "break_id" => "9" } }
      ]
      refusals.each do |row|
        expect { insert_row!(connection, row) }.to raise_error(ActiveRecord::StatementInvalid, /check constraint/), row.inspect
      end
    end
  end

  it "runs up again after an interruption without changing anything" do
    ApplicationRecord.with_connection do |connection|
      before = changed.to_h { |name| [ name, definition(connection, name) ] }
      expect { migrate(:up) }.not_to raise_error
      expect(changed.to_h { |name| [ name, definition(connection, name) ] }).to eq(before)
    end
  end

  it "refuses to roll back while a system review is kept, with row security forced and no company chosen" do
    ApplicationRecord.with_connection do |connection|
      insert_row!(connection, system_row)
      force_rls!(connection)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("RESET app.current_company_id")
          migrate(:down)
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /System long-break reviews must be retained/)
      expect(definition(connection, described_class::SYSTEM_CHECK)).to be_present
    end
  end
end
