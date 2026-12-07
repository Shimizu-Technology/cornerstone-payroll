# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207150000_add_meal_intervals_to_shift_corrections")

RSpec.describe AddMealIntervalsToShiftCorrections do
  let(:migration) { described_class.new }

  def constraint_definition(connection)
    connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conname = 'tk_shift_corrections_meal_intervals_check'
        AND conrelid = 'timekeeping_shift_corrections'::regclass
    SQL
  end

  it "runs down and up again on an empty database" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        expect(connection.column_exists?(:timekeeping_shift_corrections, :corrected_unpaid_meal_intervals)).to be(false)
        expect(constraint_definition(connection)).to be_nil

        migration.suppress_messages { migration.up }
        column = connection.columns(:timekeeping_shift_corrections).find { |c| c.name == "corrected_unpaid_meal_intervals" }
        expect(column.sql_type).to eq("jsonb")
        expect(column.null).to be(false)
        expect(column.default).to eq("[]")
        expect(constraint_definition(connection)).to include("jsonb_typeof(corrected_unpaid_meal_intervals) = 'array'")
        raise ActiveRecord::Rollback
      end
      expect(connection.column_exists?(:timekeeping_shift_corrections, :corrected_unpaid_meal_intervals)).to be(true)
    end
  end
end
