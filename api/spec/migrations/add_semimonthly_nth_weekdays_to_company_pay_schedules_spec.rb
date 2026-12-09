# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261209110000_add_semimonthly_nth_weekdays_to_company_pay_schedules")
require Rails.root.join("db/migrate/20261209110100_validate_semimonthly_nth_weekdays_company_pay_schedules")

RSpec.describe AddSemimonthlyNthWeekdaysToCompanyPaySchedules, type: :migration do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:expand_migration) { described_class.new.tap { |instance| instance.verbose = false } }
  let(:validate_migration) { ValidateSemimonthlyNthWeekdaysCompanyPaySchedules.new.tap { |instance| instance.verbose = false } }

  def ensure_migrated_up!
    connection.clear_cache!
    unless connection.column_exists?(:company_pay_schedules, :semimonthly_weekday)
      connection.transaction do
        expand_migration.up
        validate_migration.up
      end
      CompanyPaySchedule.reset_column_information
      connection.clear_cache!
    end
  end

  def constraint_names
    connection.check_constraints(:company_pay_schedules).map(&:name)
  end

  def period_rule_check
    connection.check_constraints(:company_pay_schedules)
      .find { |check| check.name == described_class::PERIOD_RULE_CONSTRAINT }
  end

  after do
    ensure_migrated_up!
  end

  it "validates all 4 constraints cleanly over pre-existing manual, weekly, biweekly, classic semimonthly, legacy 15th/month-end, and needs_confirmation rows" do
    org = create(:organization, slug: "mig-nth-preexisting-#{SecureRandom.hex(4)}")
    company = create(:company, organization: org)
    actor = create(:user, organization: org, company: company, role: "admin")

    begin
      expect(CompanyPaySchedule.where(period_rule: "semimonthly_nth_weekdays").count).to eq(0)
      connection.transaction { expand_migration.down }
      connection.clear_cache!

      legacy_schedule_class = Class.new(ActiveRecord::Base) do
        self.table_name = "company_pay_schedules"
      end
      legacy_schedule_class.reset_column_information

      now = Time.current
      seeded_ids = [
        {
          company_id: company.id, frequency: "semimonthly", period_rule: "manual", pay_date_rule: "manual",
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by_id: actor.id,
          confirmed_at: now, notes: "Pre-existing manual",
          effective_on: Date.new(2024, 1, 1), ends_on: Date.new(2024, 3, 31)
        },
        {
          company_id: company.id, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
          pay_date_rule: "days_after_period_end", pay_date_offset_days: 5,
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by_id: actor.id,
          confirmed_at: now, notes: "Pre-existing weekly",
          effective_on: Date.new(2024, 4, 1), ends_on: Date.new(2024, 6, 30)
        },
        {
          company_id: company.id, frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
          period_anchor_date: Date.new(2024, 7, 7), pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by_id: actor.id,
          confirmed_at: now, notes: "Pre-existing biweekly",
          effective_on: Date.new(2024, 7, 1), ends_on: Date.new(2024, 9, 30)
        },
        {
          company_id: company.id, frequency: "semimonthly", period_rule: "semimonthly",
          pay_date_rule: "days_after_period_end", pay_date_offset_days: 5,
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by_id: actor.id,
          confirmed_at: now, notes: "Pre-existing classic semimonthly",
          effective_on: Date.new(2024, 10, 1), ends_on: Date.new(2024, 12, 31)
        },
        {
          company_id: company.id, frequency: "semimonthly", period_rule: "semimonthly",
          pay_date_rule: "semimonthly_15th_and_month_end",
          source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by_id: actor.id,
          confirmed_at: now, notes: "Pre-existing legacy 15th/month-end",
          effective_on: Date.new(2025, 1, 1), ends_on: Date.new(2025, 6, 30)
        },
        {
          company_id: company.id, frequency: "semimonthly", period_rule: "manual", pay_date_rule: "manual",
          source: "legacy_system_default", confirmation_status: "needs_confirmation",
          effective_on: Date.new(2025, 7, 1), ends_on: nil
        }
      ].map { |attrs| legacy_schedule_class.create!(attrs).id }

      expect {
        connection.transaction do
          expand_migration.up
          validate_migration.up
        end
      }.not_to raise_error
      CompanyPaySchedule.reset_column_information
      connection.clear_cache!

      expected_constraints = [
        described_class::PERIOD_RULE_CONSTRAINT,
        described_class::WEEKDAY_CONSTRAINT,
        described_class::ORDINALS_CONSTRAINT,
        described_class::CONFIG_CONSTRAINT
      ]
      validated_checks = connection.check_constraints(:company_pay_schedules)
        .select { |check| check.name.in?(expected_constraints) }
      expect(validated_checks.map(&:name)).to match_array(expected_constraints)
      expect(validated_checks).to all(be_validated)

      rows = CompanyPaySchedule.where(id: seeded_ids).order(:effective_on).to_a
      expect(rows.size).to eq(6)
      expect(rows.map(&:pay_date_rule)).to include("semimonthly_15th_and_month_end")
      expect(rows.map(&:confirmation_status)).to include("needs_confirmation")
      expect(rows).to all(have_attributes(
        semimonthly_weekday: nil,
        semimonthly_first_ordinal: nil,
        semimonthly_second_ordinal: nil
      ))
    ensure
      ensure_migrated_up!
      CompanyPaySchedule.where(company_id: company.id).delete_all
      actor.delete
      company.delete
      org.delete
    end
  end

  it "admits all existing period_rule values plus semimonthly_nth_weekdays and rejects invalid values" do
    org = create(:organization, slug: "mig-nth-rules-#{SecureRandom.hex(4)}")
    company = create(:company, organization: org)
    actor = create(:user, organization: org, company: company, role: "admin")

    begin
      # Every pre-existing period_rule value remains accepted under the replaced CHECK
      manual = company.company_pay_schedules.create!(
        frequency: "semimonthly", period_rule: "manual", pay_date_rule: "manual",
        effective_on: Date.new(2025, 1, 1), ends_on: Date.new(2025, 3, 31)
      )
      weekly = company.company_pay_schedules.create!(
        frequency: "weekly", period_rule: "weekly", period_start_weekday: 0, pay_date_rule: "manual",
        effective_on: Date.new(2025, 4, 1), ends_on: Date.new(2025, 6, 30)
      )
      biweekly = company.company_pay_schedules.create!(
        frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
        period_anchor_date: Date.new(2025, 7, 6), pay_date_rule: "manual",
        effective_on: Date.new(2025, 7, 1), ends_on: Date.new(2025, 9, 30)
      )
      semimonthly = company.company_pay_schedules.create!(
        frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "manual",
        effective_on: Date.new(2025, 10, 1), ends_on: Date.new(2025, 12, 31)
      )
      nth = company.company_pay_schedules.create!(
        frequency: "semimonthly", period_rule: "semimonthly_nth_weekdays",
        semimonthly_weekday: 3, semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 0,
        source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: actor, confirmed_at: Time.current, notes: "Synthetic 2nd and 4th Wed",
        effective_on: Date.new(2026, 1, 1)
      )

      expect([ manual, weekly, biweekly, semimonthly, nth ].map(&:period_rule)).to eq(
        %w[manual weekly biweekly semimonthly semimonthly_nth_weekdays]
      )
      expect(period_rule_check.validated?).to be(true)

      expect {
        manual.update_columns(period_rule: "fortnightly")
      }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_period_rule_check/)
    ensure
      CompanyPaySchedule.where(company_id: company.id).delete_all
      actor.delete
      company.delete
      org.delete
    end
  end

  it "refuses down with ActiveRecord::IrreversibleMigration when any semimonthly_nth_weekdays row exists" do
    org = create(:organization, slug: "mig-nth-refuse-#{SecureRandom.hex(4)}")
    company = create(:company, organization: org)
    actor = create(:user, organization: org, company: company, role: "admin")

    begin
      row = company.company_pay_schedules.create!(
        frequency: "semimonthly", period_rule: "semimonthly_nth_weekdays",
        semimonthly_weekday: 3, semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 0,
        source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: actor, confirmed_at: Time.current, notes: "Synthetic schedule blocking rollback",
        effective_on: Date.new(2026, 1, 1)
      )

      expect {
        connection.transaction { expand_migration.down }
      }.to raise_error(ActiveRecord::IrreversibleMigration, /semimonthly_nth_weekdays/)
      expect(CompanyPaySchedule.exists?(row.id)).to be(true)
      expect(connection.column_exists?(:company_pay_schedules, :semimonthly_weekday)).to be(true)
      expect(constraint_names).to include(
        described_class::PERIOD_RULE_CONSTRAINT,
        described_class::WEEKDAY_CONSTRAINT,
        described_class::ORDINALS_CONSTRAINT,
        described_class::CONFIG_CONSTRAINT
      )
    ensure
      CompanyPaySchedule.where(company_id: company.id).delete_all
      actor.delete
      company.delete
      org.delete
    end
  end

  it "rolls back cleanly when no semimonthly_nth_weekdays row exists and re-applies cleanly" do
    expect(CompanyPaySchedule.where(period_rule: "semimonthly_nth_weekdays").count).to eq(0)

    expect { connection.transaction { expand_migration.down } }.not_to raise_error
    CompanyPaySchedule.reset_column_information

    expect(connection.column_exists?(:company_pay_schedules, :semimonthly_weekday)).to be(false)
    expect(connection.column_exists?(:company_pay_schedules, :semimonthly_first_ordinal)).to be(false)
    expect(connection.column_exists?(:company_pay_schedules, :semimonthly_second_ordinal)).to be(false)
    expect(constraint_names).not_to include(
      described_class::WEEKDAY_CONSTRAINT,
      described_class::ORDINALS_CONSTRAINT,
      described_class::CONFIG_CONSTRAINT
    )
    expect(period_rule_check.expression).not_to include("semimonthly_nth_weekdays")
    expect(period_rule_check.expression).to include("manual", "weekly", "biweekly", "semimonthly")

    expect {
      connection.transaction do
        expand_migration.up
        validate_migration.up
      end
    }.not_to raise_error
    CompanyPaySchedule.reset_column_information

    expect(connection.column_exists?(:company_pay_schedules, :semimonthly_weekday)).to be(true)
    expect(connection.column_exists?(:company_pay_schedules, :semimonthly_first_ordinal)).to be(true)
    expect(connection.column_exists?(:company_pay_schedules, :semimonthly_second_ordinal)).to be(true)
    expect(constraint_names).to include(
      described_class::PERIOD_RULE_CONSTRAINT,
      described_class::WEEKDAY_CONSTRAINT,
      described_class::ORDINALS_CONSTRAINT,
      described_class::CONFIG_CONSTRAINT
    )
    expect(connection.check_constraints(:company_pay_schedules)
      .select { |c| c.name.in?([ described_class::PERIOD_RULE_CONSTRAINT, described_class::WEEKDAY_CONSTRAINT, described_class::ORDINALS_CONSTRAINT, described_class::CONFIG_CONSTRAINT ]) }
      .all?(&:validated?)).to be(true)
  end
end
