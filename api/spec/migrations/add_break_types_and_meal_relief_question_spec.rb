# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221000000_add_break_types_and_meal_relief_question")

RSpec.describe AddBreakTypesAndMealReliefQuestion do
  let(:tables) { %w[timekeeping_break_types timekeeping_breaks timekeeping_shift_exceptions timekeeping_policy_settings] }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def statements_during
    sql = []
    callback = ->(*, payload) { sql << payload[:sql] unless payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    sql
  end

  def column_default(connection, table, column)
    connection.columns(table).find { |candidate| candidate.name == column }&.default
  end

  it "locks the tables before checking for W-B1 rows, then reverses with no backfill and reinstalls" do
    ApplicationRecord.with_connection do |connection|
      sql = statements_during { migrate(:down) }
      lock = sql.index { |statement| statement.match?(/\ALOCK TABLE .* IN ACCESS EXCLUSIVE MODE\z/) }
      first_check = sql.index { |statement| statement.include?("SELECT EXISTS") }
      expect(lock).not_to be_nil
      expect(tables).to all(satisfy { |table| sql[lock].include?(table) })
      expect(lock).to be < first_check
      expect(sql.grep(/\A\s*(UPDATE|INSERT)/i)).to be_empty
      expect(connection.table_exists?("timekeeping_break_types")).to be(false)
      expect(connection.column_exists?(:timekeeping_breaks, :company_break_type_id)).to be(false)
      expect(connection.column_exists?(:timekeeping_policy_settings, :meal_relief_question)).to be(false)
      expect(column_default(connection, "timekeeping_kiosk_settings", "break_types")).to eq("{paid_rest,unpaid_meal}")

      sql = statements_during { migrate(:up) }
      expect(sql.grep(/\A\s*(UPDATE|INSERT)/i)).to be_empty
      expect(column_default(connection, "timekeeping_kiosk_settings", "break_types")).to eq("{unpaid_meal}")
      relief = connection.columns("timekeeping_policy_settings").find { |column| column.name == "meal_relief_question" }
      expect([ relief.type, relief.null, relief.default ]).to eq([ :boolean, false, "false" ])
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      expect(RlsDatabase.table_status(connection).map { |row| row.fetch("table") }).to include("timekeeping_break_types")
    end
  end

  it "keeps existing kiosk break_types rows as they are" do
    company = create(:company)
    TenantScope.with_company(company.id) do
      TimekeepingKioskSetting.create!(company: company, break_types: %w[paid_rest unpaid_meal])
    end
    migrate(:down)
    migrate(:up)
    TenantScope.with_company(company.id) do
      expect(TimekeepingKioskSetting.find_by!(company_id: company.id).break_types).to eq(%w[paid_rest unpaid_meal])
    end
  end

  it "refuses to roll back once W-B1 data exists" do
    company = create(:company)
    TenantScope.with_company(company.id) { TimekeepingPolicySetting.create!(company: company, meal_relief_question: true) }
    expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /timekeeping_policy_settings has W-B1 rows/)
  end
end
