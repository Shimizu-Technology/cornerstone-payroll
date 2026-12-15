# frozen_string_literal: true

require "rails_helper"

RSpec.describe "AddNativeClockProjectionToDailyTimeRecords migration integrity", type: :model do
  let(:company) { create(:company, demo: true) }
  let(:employee) { create(:employee, company: company, department: nil) }
  let(:valid_fp) { "a" * 64 }

  it "enforces native_clock contract check constraints, native_clock-scoped revision uniqueness, and immutability at DB and model levels" do
    TenantScope.with_company(company.id) do
      # Valid native_clock row succeeds
      dtr = DailyTimeRecord.create!(
        company: company,
        employee: employee,
        work_date: Date.new(2026, 12, 7),
        workweek_started_on: Date.new(2026, 12, 6),
        scheduled_hours: 0,
        actual_worked_hours: 8.0,
        source: "native_clock",
        ledger_key: "native_clock",
        revision: 1,
        projection_fingerprint: valid_fp,
        projection_evidence: { "worked_seconds" => 28_800 }
      )
      expect(dtr).to be_persisted

      # Stored native_clock projection evidence cannot be mutated in place
      expect(dtr.update(projection_evidence: { "worked_seconds" => 32_400 })).to eq(false)
      expect(dtr.errors[:base]).to include("Daily time records must be corrected by creating a new revision")
      expect(dtr.reload.projection_evidence).to eq({ "worked_seconds" => 28_800 })

      # Retained legacy rows with duplicate historical revisions on non-native ledgers remain compatible
      legacy_1 = DailyTimeRecord.create!(
        company: company,
        employee: employee,
        work_date: Date.new(2026, 12, 7),
        workweek_started_on: Date.new(2026, 12, 6),
        scheduled_hours: 8,
        actual_worked_hours: 8,
        source: "manual",
        ledger_key: "authoritative",
        revision: 1,
        superseded_at: 1.day.ago
      )
      legacy_2 = DailyTimeRecord.create!(
        company: company,
        employee: employee,
        work_date: Date.new(2026, 12, 7),
        workweek_started_on: Date.new(2026, 12, 6),
        scheduled_hours: 8,
        actual_worked_hours: 7.5,
        source: "manual",
        ledger_key: "authoritative",
        revision: 1,
        superseded_at: 1.hour.ago
      )
      expect(legacy_1).to be_persisted
      expect(legacy_2).to be_persisted

      # Mixing native_clock source with authoritative ledger is rejected by DB constraint
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          DailyTimeRecord.insert!({
            company_id: company.id,
            employee_id: employee.id,
            work_date: Date.new(2026, 12, 8),
            workweek_started_on: Date.new(2026, 12, 6),
            scheduled_hours: 0,
            actual_worked_hours: 8.0,
            pto_hours: 0,
            holiday_hours: 0,
            source: "native_clock",
            ledger_key: "authoritative",
            revision: 1,
            projection_fingerprint: valid_fp,
            projection_evidence: {},
            created_at: Time.current,
            updated_at: Time.current
          })
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /daily_time_records_native_clock_contract_check/)

      # Non-native rows with projection_fingerprint or projection_evidence are rejected by DB constraint
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          DailyTimeRecord.insert!({
            company_id: company.id,
            employee_id: employee.id,
            work_date: Date.new(2026, 12, 8),
            workweek_started_on: Date.new(2026, 12, 6),
            scheduled_hours: 8,
            actual_worked_hours: 8.0,
            pto_hours: 0,
            holiday_hours: 0,
            source: "manual",
            ledger_key: "authoritative",
            revision: 1,
            projection_fingerprint: valid_fp,
            projection_evidence: {},
            created_at: Time.current,
            updated_at: Time.current
          })
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /daily_time_records_native_clock_contract_check/)

      # native_clock ledger without valid 64-hex projection_fingerprint is rejected by DB constraint
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          DailyTimeRecord.insert!({
            company_id: company.id,
            employee_id: employee.id,
            work_date: Date.new(2026, 12, 9),
            workweek_started_on: Date.new(2026, 12, 6),
            scheduled_hours: 0,
            actual_worked_hours: 8.0,
            pto_hours: 0,
            holiday_hours: 0,
            source: "native_clock",
            ledger_key: "native_clock",
            revision: 1,
            projection_fingerprint: "not-a-sha256",
            projection_evidence: {},
            created_at: Time.current,
            updated_at: Time.current
          })
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /daily_time_records_native_clock_contract_check/)

      # Duplicate revision on native_clock (employee_id, work_date, ledger_key, revision) is rejected even if superseded
      dtr.update!(superseded_at: Time.current)
      # Once superseded, superseded_at cannot be cleared or mutated again
      expect(dtr.update(superseded_at: nil)).to eq(false)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          DailyTimeRecord.insert!({
            company_id: company.id,
            employee_id: employee.id,
            work_date: Date.new(2026, 12, 7),
            workweek_started_on: Date.new(2026, 12, 6),
            scheduled_hours: 0,
            actual_worked_hours: 7.5,
            pto_hours: 0,
            holiday_hours: 0,
            source: "native_clock",
            ledger_key: "native_clock",
            revision: 1,
            projection_fingerprint: "b" * 64,
            projection_evidence: {},
            created_at: Time.current,
            updated_at: Time.current
          })
        end
      }.to raise_error(ActiveRecord::RecordNotUnique, /idx_daily_time_records_revision_lineage/)

      # payroll_time_allocations rejects native_clock time on an item that does
      # not hold applied Payroll time (p2.11 allows it only through that path)
      pay_period = create(:pay_period, company: company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24))
      payroll_item = create(:payroll_item, company: company, pay_period: pay_period, employee: employee)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          PayrollTimeAllocation.insert!({
            company_id: company.id,
            employee_id: employee.id,
            payroll_item_id: payroll_item.id,
            daily_time_record_id: dtr.id,
            work_date: Date.new(2026, 12, 7),
            scheduled_hours: 0,
            regular_hours: 8,
            overtime_hours: 0,
            pto_hours: 0,
            holiday_hours: 0,
            source: "native_clock",
            ledger_key: "native_clock",
            created_at: Time.current,
            updated_at: Time.current
          })
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /paid only through applied Payroll time/)
    end
  end
end
