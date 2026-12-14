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
    expect(TimekeepingPolicySetting.find_by!(company: company)).to have_attributes(rest_break_minutes: 15, minimum_unpaid_meal_minutes: 30)
    expect(connection.columns(:timekeeping_breaks).find { |column| column.name == "minimum_unpaid_meal_seconds" })
      .to have_attributes(default: "1800", null: false)
    expect(policies).to eq(before)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "rejects invalid lengths and lengths above the long-break limits in SQL" do
    company = create(:company)
    [ { rest_break_minutes: 0 }, { rest_break_minutes: 31 }, { minimum_unpaid_meal_minutes: 29 },
      { minimum_unpaid_meal_minutes: 91 } ].each do |attributes|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          TimekeepingPolicySetting.insert_all!([ attributes.merge(company_id: company.id) ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_policy_/)
    end
  end
end
