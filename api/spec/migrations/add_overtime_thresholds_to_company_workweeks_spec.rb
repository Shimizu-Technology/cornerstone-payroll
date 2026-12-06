# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206190000_add_overtime_thresholds_to_company_workweeks")

RSpec.describe "AddOvertimeThresholdsToCompanyWorkweeks migration integrity", type: :model do
  let(:company) { create(:company, demo: true) }
  let(:employee) { create(:employee, company: company, employment_type: "hourly", pay_rate: 20.00) }
  let(:admin) { create(:user, company: company, role: "admin") }

  it "defaults thresholds and mixed_rate_pay_basis, enforces DB check constraints, and guards rollback on custom thresholds or verified mixed-rate profiles" do
    TenantScope.with_company(company.id) do
      default_ww = CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: "legacy_system_default",
        confirmation_status: "needs_confirmation"
      )
      expect(default_ww.weekly_overtime_threshold_hours).to eq(40.0.to_d)
      expect(default_ww.daily_overtime_threshold_hours).to be_nil

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(<<~SQL)
            UPDATE company_workweeks SET weekly_overtime_threshold_hours = 0 WHERE id = #{default_ww.id}
          SQL
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /company_workweeks_weekly_ot_threshold_check/)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(<<~SQL)
            UPDATE company_workweeks SET weekly_overtime_threshold_hours = 45 WHERE id = #{default_ww.id}
          SQL
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /company_workweeks_weekly_ot_threshold_check/)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(<<~SQL)
            UPDATE company_workweeks SET daily_overtime_threshold_hours = 25 WHERE id = #{default_ww.id}
          SQL
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /company_workweeks_daily_ot_threshold_check/)

      profile = EmployeeWorkProfile.create!(
        company: company,
        employee: employee,
        effective_on: Date.new(2026, 1, 1),
        pay_basis: "hourly",
        overtime_status: "nonexempt",
        timekeeping_mode: "manual",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: admin,
        confirmed_at: Time.current
      )
      expect(profile.mixed_rate_pay_basis).to be_nil

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(<<~SQL)
            UPDATE employee_work_profiles SET mixed_rate_pay_basis = 'unsupported_value' WHERE id = #{profile.id}
          SQL
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /employee_work_profiles_mixed_rate_pay_basis_check/)
    end

    migration = AddOvertimeThresholdsToCompanyWorkweeks.new

    # Rollback succeeds inside a rolled-back savepoint when only defaults exist
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        expect(connection.column_exists?(:company_workweeks, :daily_overtime_threshold_hours)).to be(false)
        expect(connection.column_exists?(:company_workweeks, :weekly_overtime_threshold_hours)).to be(false)
        expect(connection.column_exists?(:employee_work_profiles, :mixed_rate_pay_basis)).to be(false)
        raise ActiveRecord::Rollback
      end
      expect(connection.column_exists?(:company_workweeks, :daily_overtime_threshold_hours)).to be(true)
      expect(connection.column_exists?(:company_workweeks, :weekly_overtime_threshold_hours)).to be(true)
      expect(connection.column_exists?(:employee_work_profiles, :mixed_rate_pay_basis)).to be(true)
    end

    # Rollback refuses when verified mixed_rate_pay_basis exists
    TenantScope.with_company(company.id) do
      EmployeeWorkProfile.where(company_id: company.id).update_all(mixed_rate_pay_basis: "weighted_average_778_115")
    end

    expect {
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
      end
    }.to raise_error(ActiveRecord::IrreversibleMigration, /Verified mixed-rate pay basis markers exist/)

    # Rollback refuses when custom daily threshold exists
    TenantScope.with_company(company.id) do
      EmployeeWorkProfile.where(company_id: company.id).update_all(mixed_rate_pay_basis: nil)
      CompanyWorkweek.where(company_id: company.id).update_all(daily_overtime_threshold_hours: 8.0)
    end

    expect {
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
      end
    }.to raise_error(ActiveRecord::IrreversibleMigration, /Custom company workweek overtime thresholds exist/)
  end
end
