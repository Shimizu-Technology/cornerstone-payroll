# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261226170000_make_lunch_unpaid_at_any_length")

RSpec.describe MakeLunchUnpaidAtAnyLength do
  let(:connection) { ApplicationRecord.connection }
  let(:company) { create(:company) }
  let(:user) { create(:user, company: company, role: "org_admin") }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def check(name)
    connection.select_value("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = #{connection.quote(name)}")
  end

  def minimum_default
    connection.columns(:timekeeping_breaks).find { |column| column.name == "minimum_unpaid_meal_seconds" }.default
  end

  def insert_type!(**attributes)
    ApplicationRecord.transaction(requires_new: true) do
      TenantScope.as_system(reason: "lunch any length migration spec") do
        TimekeepingBreakType.insert_all!([ { company_id: company.id, created_by_user_id: user.id, name: "Lunch", kind: "unpaid_meal",
          paid: false, expected_minutes: 30, minimum_unpaid_minutes: 30 }.merge(attributes) ])
      end
    end
  end

  def reset_columns
    [ TimekeepingBreak, TimekeepingBreakType, TimekeepingPolicySetting ].each(&:reset_column_information)
  end

  after { reset_columns }

  it "goes up, down and up again, restoring the 30-minute checks and default on the way down" do
    expect(minimum_default).to eq("0")
    expect(check("tk_break_meal_floor_check")).to include(">= 0")
    expect(check("timekeeping_breaks_compensation_check")).not_to include("1800")

    migrate(:down)
    reset_columns
    expect(minimum_default).to eq("1800")
    expect(check("tk_break_meal_floor_check")).to include(">= 1800")
    expect(check("timekeeping_breaks_compensation_check")).to include("duration_seconds >= 1800")
    expect(check("tk_break_types_pay_check")).to include("expected_minutes >= minimum_unpaid_minutes")
    expect(check("tk_policy_meal_minimum_check")).to include("long_meal_threshold_minutes")
    expect { insert_type!(minimum_unpaid_minutes: 0) }.to raise_error(ActiveRecord::StatementInvalid, /tk_break_types_pay_check/)

    migrate(:up)
    reset_columns
    expect(minimum_default).to eq("0")
    expect(check("tk_break_meal_floor_check")).to include(">= 0")
    expect(check("timekeeping_breaks_compensation_check")).not_to include("1800")
    expect(check("tk_break_types_pay_check")).not_to include("expected_minutes")
    expect(check("tk_policy_meal_minimum_check")).not_to include("long_meal_threshold_minutes")
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "accepts what code from before this change writes, so a mid-deploy write still saves" do
    expect { insert_type!(minimum_unpaid_minutes: 30, expected_minutes: 45) }.not_to raise_error
    expect { insert_type!(name: "Quick lunch", minimum_unpaid_minutes: 0, expected_minutes: 15) }.not_to raise_error
    expect { insert_type!(name: "Bad", minimum_unpaid_minutes: -1) }.to raise_error(ActiveRecord::StatementInvalid, /tk_break_types_pay_check/)
  end

  it "refuses to roll back once a row relies on the looser checks" do
    insert_type!(minimum_unpaid_minutes: 0, expected_minutes: 15)
    expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /timekeeping_break_types/)
  end
end
