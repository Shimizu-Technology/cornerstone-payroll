# frozen_string_literal: true

require "rails_helper"

# #1324: the first native close's money check reconciles a Payroll time
# paycheck priced by rate bucket from its exact weighted-overtime cents, and
# rejects cents that are missing or no longer the ones Payroll time applied.
RSpec.describe Timekeeping::Cutover::FirstNativeCloseVerifier do
  include NativeTimePayFixture
  include NativeMultiRateFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:setup) { native_pay_setup!(company, admin) }
  let(:site) do
    TenantScope.with_company(company.id) do
      TimekeepingSite.create!(company: company, name: "Main Hangar", timezone: guam, status: "active", created_by_user: admin)
    end
  end
  let(:categories) do
    TenantScope.with_company(company.id) do
      [ "Flight Hours", "Ground Instruction", "Admin Duties", "Other" ].index_with do |name|
        TimekeepingWorkCategory.create!(company: company, name: name, status: "active", created_by_user: admin)
      end
    end
  end

  before { ensure_verified_test_tax_years(2026) }

  # The verifier's money reconciliation for one paycheck: [expected gross,
  # gross difference, blocker codes].
  def reconcile(item)
    verifier = described_class.allocate
    verifier.instance_variable_set(:@blockers, [])
    verifier.instance_variable_set(:@company, company)
    verifier.instance_variable_set(:@pay_period, item.pay_period)
    verifier.send(:verify_native_exact_pay, item)
    expected, diff = verifier.send(:compute_expected_gross_and_diff, item)
    [ expected, diff, verifier.instance_variable_get(:@blockers).map { |row| row["code"] } ]
  end

  def with_buckets!(item)
    item.update_columns(custom_columns_data: item.custom_columns_data.merge(
      "wage_rate_hours" => item.wage_rate_hours.map { |entry| yield(entry.dup) }
    ))
    item.reload
  end

  context "with a weighted-overtime week" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    def weighted_item!
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, (0..4).map { |offset| [ d("11-22") + offset, "Flight Hours", "6" ] } +
        [ [ d("11-28"), "Admin Duties", "11" ] ]) # 30h Flight + 11h Admin, 1h overtime
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      paid!(period, kai).first
    end

    it "reconciles $1,022.32 from the exact cents" do
      item = weighted_item!
      TenantScope.with_company(company.id) do
        expect(item.gross_pay.to_d).to eq(BigDecimal("1022.32"))
        expect(reconcile(item)).to eq([ BigDecimal("1022.32"), 0, [] ])
      end
    end

    it "rejects cents that are no longer the ones Payroll time applied" do
      item = weighted_item!
      TenantScope.with_company(company.id) do
        tampered = with_buckets!(item) do |entry|
          entry["label"] == "Admin Duties" ? entry.merge("overtime_pay" => (entry["overtime_pay"].to_d + 5).to_s("F")) : entry
        end
        _expected, diff, codes = reconcile(tampered)
        expect(codes).to include("native_exact_pay_mismatch")
        expect(diff).not_to eq(0)
      end
    end

    it "rejects a void-and-redo copy whose buckets no longer match its origin one to one" do
      item = weighted_item!
      TenantScope.with_company(company.id) do
        period = item.pay_period
        native_lifecycle(period.reload, admin).approve!
        native_lifecycle(period.reload, admin).commit!
        PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
          pay_period: period.reload, actor: admin, reason: "Void and redo the rehearsal run", acknowledge_later_runs: true)
        replacement = PayPeriodCorrectionService.create_correction_run!(source_pay_period: period.reload, actor: admin,
          reason: "Redo the run")
        copy = replacement.payroll_items.find_by!(employee_id: item.employee_id)
        expect(reconcile(copy).last).to be_empty

        flight_only = with_buckets!(copy) { |entry| entry }
        flight_only.update_columns(custom_columns_data: flight_only.custom_columns_data.merge(
          "wage_rate_hours" => flight_only.wage_rate_hours.reject { |entry| entry["label"] == "Admin Duties" }
        ))
        expect(reconcile(flight_only.reload).last).to include("native_exact_pay_invalid")
      end
    end

    it "rejects a paycheck whose buckets were all removed" do
      item = weighted_item!
      TenantScope.with_company(company.id) do
        item.update_columns(custom_columns_data: item.custom_columns_data.except("wage_rate_hours"))
        expect(item.reload.wage_rate_hours).to be_empty
        expect(reconcile(item).last).to include("native_exact_pay_invalid")
      end
    end

    it "rejects a paycheck with a bucket repeated" do
      item = weighted_item!
      TenantScope.with_company(company.id) do
        doubled = item.wage_rate_hours + item.wage_rate_hours.select { |entry| entry["label"] == "Flight Hours" }
        item.update_columns(custom_columns_data: item.custom_columns_data.merge("wage_rate_hours" => doubled))
        expect(reconcile(item.reload).last).to include("native_exact_pay_invalid")
      end
    end

    # #1335: holiday hours at a rate Payroll time didn't price, applied again.
    it "reconciles a leave-only bucket beside the exact buckets" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10, "Ground Instruction" => 20 }, weighted: true)
      category_shifts!(kai, (0..4).map { |offset| [ d("11-22") + offset, "Flight Hours", "6" ] } +
        [ [ d("11-28"), "Admin Duties", "11" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      apply_native_time!(period, admin)
      item = TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        rate = kai.wage_rates_on(nov_end).find { |row| row.label == "Ground Instruction" }
        leave = { "employee_wage_rate_id" => rate.id, "label" => "Ground Instruction", "rate" => 20, "regular_hours" => 0,
          "overtime_hours" => 0, "holiday_hours" => 8, "pto_hours" => 0 }
        item.update_columns(holiday_hours: 8, custom_columns_data: item.custom_columns_data.merge(
          "wage_rate_hours" => PayrollWageRateInput.normalize(payroll_item: item, entries: item.wage_rate_hours + [ leave ])
        ))
        item
      end
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        expect(item.reload.gross_pay.to_d).to eq(BigDecimal("1182.32"))
        expect(reconcile(item)).to eq([ BigDecimal("1182.32"), 0, [] ])
      end
    end

    it "rejects a bucket missing its exact cents" do
      item = weighted_item!
      TenantScope.with_company(company.id) do
        stripped = with_buckets!(item) { |entry| entry["label"] == "Admin Duties" ? entry.except("regular_pay", "overtime_pay") : entry }
        expect(reconcile(stripped).last).to include("native_exact_pay_invalid")
      end
    end
  end

  context "with the January half of a spanning workweek" do
    before { travel_to Time.find_zone!(guam).local(2027, 1, 5, 9) }

    it "reconciles $111.00 from the exact cents" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, spanning_lines(dec_admin_last: "3", jan_admin_second: "3"))
      period!(Date.new(2026, 12, 16), Date.new(2026, 12, 31), Date.new(2026, 12, 31))
      january = native_pay_period!(company, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15),
        pay_date: Date.new(2027, 1, 20))
      apply_native_time!(january, admin)
      TenantScope.with_company(company.id) do
        # 2027 withholding isn't verified yet, so only the gross step runs.
        item = gross_only!(january.payroll_items.find_by!(employee_id: kai.id), kai)
        item.save!
        expect(reconcile(item.reload)).to eq([ BigDecimal("111"), 0, [] ])
      end
    end

    def copy_of!(origin, employee)
      other = native_pay_period!(company, start_date: Date.new(2027, 1, 16), end_date: Date.new(2027, 1, 31),
        pay_date: Date.new(2027, 2, 5))
      other.payroll_items.create!(company_id: company.id, employee: employee, employment_type: "hourly",
        pay_rate: origin.pay_rate, hours_worked: origin.hours_worked, overtime_hours: origin.overtime_hours,
        wage_rate_hours: origin.wage_rate_hours, timekeeping_source: "correction_reference", financial_correction_origin_item: origin)
    end

    it "reports an empty copy whose Payroll time origin lost the buckets its application recorded" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, spanning_lines(dec_admin_last: "3", jan_admin_second: "3"))
      period!(Date.new(2026, 12, 16), Date.new(2026, 12, 31), Date.new(2026, 12, 31))
      january = native_pay_period!(company, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15),
        pay_date: Date.new(2027, 1, 20))
      apply_native_time!(january, admin)
      TenantScope.with_company(company.id) do
        item = january.payroll_items.find_by!(employee_id: kai.id)
        item.update_columns(custom_columns_data: item.custom_columns_data.except("wage_rate_hours"))
        copy = copy_of!(item.reload, kai)
        expect(reconcile(copy).last).to include("native_exact_pay_invalid")
      end
    end

    it "passes a single-rate Payroll time paycheck and its copy, with no buckets on either side" do
      ben, = aire_worker!("Ben", { "Flight Hours" => 20 })
      category_shifts!(ben, [ [ Date.new(2027, 1, 2), "Flight Hours", "8" ] ])
      january = period!(Date.new(2027, 1, 1), Date.new(2027, 1, 15), Date.new(2027, 1, 20))
      apply_native_time!(january, admin)
      TenantScope.with_company(company.id) do
        item = gross_only!(january.payroll_items.find_by!(employee_id: ben.id), ben)
        item.save!
        expect(item.reload.wage_rate_hours).to be_empty
        expect(reconcile(item)).to eq([ BigDecimal("160"), 0, [] ])
        copy = copy_of!(item, ben)
        expect(reconcile(copy).last).to be_empty
        expect(gross_only!(copy, ben).gross_pay.to_d).to eq(160)
        # The calculated copy reconciles too, not only the uncalculated one.
        expect(copy.payroll_item_earnings.sum(&:amount).to_d).to eq(160)
        expect(reconcile(copy)).to eq([ BigDecimal("160"), 0, [] ])
      end
    end
  end
end
