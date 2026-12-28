# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261213034339_configure_timekeeping_break_lengths")

RSpec.describe ConfigureTimekeepingBreakLengths do
  let(:connection) { ApplicationRecord.connection }

  def policies
    connection.select_rows("SELECT tablename, policyname FROM pg_policies WHERE schemaname = current_schema() ORDER BY 1, 2")
  end

  after do
    [ TimekeepingPolicySetting, TimekeepingBreak, TimekeepingKioskSetting ].each(&:reset_column_information)
  end

  it "rolls back and reinstalls the defaults and compensation guard without changing RLS" do
    before = policies
    migration = described_class.new
    migration.suppress_messages { migration.down }
    expect(connection.column_exists?(:timekeeping_breaks, :minimum_unpaid_meal_seconds)).to be(false)
    expect(connection.column_exists?(:timekeeping_policy_settings, :rest_break_minutes)).to be(false)
    expect(connection.column_exists?(:timekeeping_policy_settings, :minimum_unpaid_meal_minutes)).to be(false)
    expect(policies).to eq(before)

    company = create(:company)
    connection.execute("INSERT INTO timekeeping_policy_settings (company_id, created_at, updated_at) VALUES (#{company.id}, NOW(), NOW())")
    migration.suppress_messages { migration.up }
    # minimum_unpaid_meal_minutes is ignored by the model since Dec 26, 2026, so it is read in SQL.
    expect(connection.select_rows("SELECT rest_break_minutes, minimum_unpaid_meal_minutes FROM timekeeping_policy_settings " \
      "WHERE company_id = #{company.id}")).to eq([ [ 15, 30 ] ])
    expect(connection.columns(:timekeeping_breaks).find { |column| column.name == "minimum_unpaid_meal_seconds" })
      .to have_attributes(default: "1800", null: false)
    expect(policies).to eq(before)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  # The lunch minimum's tie to the long-lunch limit was dropped on Dec 26, 2026 (20261226170000).
  it "rejects invalid lengths and lengths above the long-break limits in SQL" do
    company = create(:company)
    [ { rest_break_minutes: 0 }, { rest_break_minutes: 31 }, { minimum_unpaid_meal_minutes: 29 } ].each do |attributes|
      column, value = attributes.first
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          connection.execute("INSERT INTO timekeeping_policy_settings (company_id, #{column}, created_at, updated_at) " \
            "VALUES (#{company.id}, #{value}, NOW(), NOW())")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_policy_/)
    end
  end
end
