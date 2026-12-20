# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261220140000_create_onboarding_form_tracker")

RSpec.describe CreateOnboardingFormTracker do
  let(:tables) { %w[onboarding_form_settings onboarding_form_batches onboarding_form_sends employee_form_searches] }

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

  it "locks all four tables before checking they are empty, then reverses and reinstalls them" do
    ApplicationRecord.with_connection do |connection|
      sql = statements_during { migrate(:down) }
      lock = sql.index { |statement| statement.match?(/\ALOCK TABLE .* IN ACCESS EXCLUSIVE MODE\z/) }
      first_check = sql.index { |statement| statement.include?("SELECT EXISTS") }
      expect(lock).not_to be_nil
      expect(tables).to all(satisfy { |table| sql[lock].include?(table) })
      expect(lock).to be < first_check
      tables.each { |table| expect(connection.table_exists?(table)).to be(false) }

      migrate(:up)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      expect(RlsDatabase.table_status(connection).map { |row| row.fetch("table") }).to include(*tables)
    end
  end

  it "refuses to roll back once a table has a row" do
    OnboardingFormSetting.create!(company: create(:company))
    expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /onboarding_form_settings has rows/)
  end
end
