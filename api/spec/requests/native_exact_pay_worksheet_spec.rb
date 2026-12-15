# frozen_string_literal: true

require "rails_helper"

# #1324: saving a worksheet row that Payroll time priced by rate bucket must
# keep its exact weighted-overtime cents. The worksheet never sends them, so
# the server restores them from a trusted source: the Payroll time paycheck
# itself, or for a void-and-redo copy, the Payroll time paycheck it came from.
RSpec.describe "Worksheet saves on Payroll time rate buckets", type: :request do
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
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

  before do
    ensure_verified_test_tax_years(2026)
    company
    admin
    allow_any_instance_of(Api::V1::Admin::PayrollItemsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayrollItemsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(admin)
  end

  # The buckets as the worksheet sends them: rates and hours, no saved cents.
  def worksheet_buckets(item)
    item.wage_rate_hours.map do |entry|
      entry.slice("employee_wage_rate_id", "label", "rate", "regular_hours", "overtime_hours", "holiday_hours",
        "pto_hours", "is_primary", "active")
    end
  end

  def save_row!(period, item, buckets: worksheet_buckets(item))
    patch "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}",
      params: { payroll_item: { wage_rate_hours: buckets } }, as: :json
  end

  describe "a void-and-redo copy of a weighted-overtime paycheck" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    def replacement_copy!
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, (0..4).map { |offset| [ d("11-22") + offset, "Flight Hours", "6" ] } +
        [ [ d("11-28"), "Admin Duties", "11" ] ]) # 30h Flight + 11h Admin, 1h overtime
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      paid!(period, kai)
      replacement = TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).approve!
        native_lifecycle(period.reload, admin).commit!
        PayPeriodCorrectionService.void!(authorization: rollback, pay_period: period.reload, actor: admin,
          reason: "Void and redo the rehearsal run", acknowledge_later_runs: true)
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: period.reload, actor: admin, reason: "Redo the run")
      end
      [ replacement, TenantScope.with_company(company.id) { replacement.payroll_items.find_by!(employee_id: kai.id) } ]
    end

    it "keeps $1,022.32 when the row is saved unchanged" do
      replacement, copy = replacement_copy!
      save_row!(replacement, copy)
      expect(response).to have_http_status(:ok), response.body

      TenantScope.with_company(company.id) do
        expect(copy.reload.wage_rate_hours.map { |entry| entry.key?("overtime_pay") }).to all(be(true))
        copy.calculate!
        expect(copy.reload.gross_pay.to_d).to eq(BigDecimal("1022.32"))
      end
    end

    {
      "only Flight Hours" => ->(buckets) { buckets.reject { |entry| entry["label"] == "Admin Duties" } },
      "Flight Hours twice beside Admin Duties" => ->(buckets) { buckets + buckets.select { |entry| entry["label"] == "Flight Hours" } }
    }.each do |label, edit|
      it "refuses a save holding #{label}" do
        replacement, copy = replacement_copy!
        save_row!(replacement, copy, buckets: edit.call(worksheet_buckets(copy)))

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["errors"].join).to include("weighted regular rate")
        TenantScope.with_company(company.id) do
          copy.calculate!
          expect(copy.reload.gross_pay.to_d).to eq(BigDecimal("1022.32"))
        end
      end
    end

    it "refuses a save that changes the hours, and keeps the copy as it was" do
      replacement, copy = replacement_copy!
      changed = worksheet_buckets(copy).map do |entry|
        entry["label"] == "Admin Duties" ? entry.merge("regular_hours" => entry["regular_hours"] - 1) : entry
      end
      save_row!(replacement, copy, buckets: changed)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"].join).to include("weighted regular rate")
      TenantScope.with_company(company.id) do
        copy.calculate!
        expect(copy.reload.gross_pay.to_d).to eq(BigDecimal("1022.32"))
      end
    end
  end

  describe "a January copy of a spanning-workweek paycheck" do
    before { travel_to Time.find_zone!(guam).local(2027, 1, 5, 9) }

    it "keeps $111.00 when the row is saved unchanged" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, spanning_lines(dec_admin_last: "3", jan_admin_second: "3"))
      period!(Date.new(2026, 12, 16), Date.new(2026, 12, 31), Date.new(2026, 12, 31))
      january = native_pay_period!(company, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15),
        pay_date: Date.new(2027, 1, 20))
      apply_native_time!(january, admin)
      other, copy = TenantScope.with_company(company.id) do
        item = january.payroll_items.find_by!(employee_id: kai.id)
        other = native_pay_period!(company, start_date: Date.new(2027, 1, 16), end_date: Date.new(2027, 1, 31),
          pay_date: Date.new(2027, 2, 5))
        [ other, other.payroll_items.create!(company_id: company.id, employee: kai, employment_type: "hourly",
          pay_rate: item.pay_rate, hours_worked: item.hours_worked, overtime_hours: item.overtime_hours,
          wage_rate_hours: item.wage_rate_hours, timekeeping_source: "correction_reference",
          financial_correction_origin_item: item) ]
      end

      # A January payroll can't commit until 2027 withholding is verified, so
      # no real void-and-redo copy exists yet. This copy runs the worksheet
      # save's own normalization step (PayrollWageRateInput.normalize, as the
      # controller calls it) on the buckets the worksheet sends.
      TenantScope.with_company(company.id) do
        copy.wage_rate_hours = PayrollWageRateInput.normalize(payroll_item: copy, entries: worksheet_buckets(copy))
        copy.save!
        expect(copy.reload.wage_rate_hours.map { |entry| entry.values_at("regular_pay", "overtime_pay") }).to eq([ [ "0.0", "111.0" ] ])
        expect(gross_only!(copy, kai).gross_pay.to_d).to eq(111)
      end
      expect(other).to be_persisted
    end
  end

  describe "a Payroll time paycheck on a secondary rate only" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    it "keeps the applied pay rate and stays fresh when saved unchanged" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 })
      category_shifts!(kai, [ [ d("11-23"), "Admin Duties", "8" ], [ d("11-24"), "Admin Duties", "6" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      apply_native_time!(period, admin)
      item = TenantScope.with_company(company.id) { period.payroll_items.find_by!(employee_id: kai.id) }
      expect(item.pay_rate.to_d).to eq(30)

      save_row!(period, item)
      expect(response).to have_http_status(:ok), response.body
      TenantScope.with_company(company.id) do
        expect(item.reload.pay_rate.to_d).to eq(30)
        expect(item.wage_rate_hours.map { |entry| entry.values_at("label", "regular_pay") }).to eq([ [ "Admin Duties", "140.0" ] ])
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem).to be_nil
        PayrollWageRateInput.reprice_saved!(item)
        expect(item.pay_rate.to_d).to eq(30)
      end
    end
  end

  # Calculate Payroll can send a worker's hours with no rate buckets at all.
  describe "Calculate Payroll with a Payroll time paycheck's buckets left out" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    def applied_run!
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, (0..4).map { |offset| [ d("11-22") + offset, "Flight Hours", "6" ] } +
        [ [ d("11-28"), "Admin Duties", "11" ] ]) # 30h Flight + 11h Admin, 1h overtime
      ben, = aire_worker!("Ben", { "Flight Hours" => 20 })
      category_shifts!(ben, [ [ d("11-24"), "Flight Hours", "8" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      apply_native_time!(period, admin)
      items = TenantScope.with_company(company.id) { period.payroll_items.index_by(&:employee_id) }
      [ period, items.fetch(kai.id), items.fetch(ben.id) ]
    end

    def run_payroll!(period, hours)
      post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: { hours: hours },
        headers: { "X-Company-Id" => company.id.to_s }, as: :json
    end

    it "keeps the buckets and the $1,022.32 when the hours come back unchanged with no buckets" do
      period, kai_item, ben_item = applied_run!
      run_payroll!(period, kai_item.employee_id.to_s => { regular: kai_item.hours_worked.to_f,
        overtime: kai_item.overtime_hours.to_f, wage_rates: [] })

      expect(response).to have_http_status(:ok), response.body
      TenantScope.with_company(company.id) do
        expect(kai_item.reload.wage_rate_hours.size).to eq(2)
        expect(kai_item.gross_pay.to_d).to eq(BigDecimal("1022.32"))
        # A single-rate Payroll time paycheck still calculates from its scalar hours.
        expect(ben_item.reload.wage_rate_hours).to be_empty
        expect(ben_item.gross_pay.to_d).to eq(160)
      end
    end

    it "refuses new scalar hours in place of the buckets" do
      period, kai_item, = applied_run!
      run_payroll!(period, kai_item.employee_id.to_s => { regular: kai_item.hours_worked.to_f + 1,
        overtime: kai_item.overtime_hours.to_f })

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "hours_source_conflict")
      expect(response.parsed_body.dig("hours_source_conflict", "can_replace")).to be(false)
      expect(response.parsed_body.dig("hours_source_conflict", "replacement_hold")).to include("Apply Payroll time again")
      TenantScope.with_company(company.id) do
        expect(kai_item.reload.wage_rate_hours.size).to eq(2)
        expect(period.reload.status).not_to eq("calculated")
      end
    end
  end

  describe "Calculate Payroll on a void-and-redo copy with its buckets left out" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    def replacement_run!
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, (0..4).map { |offset| [ d("11-22") + offset, "Flight Hours", "6" ] } +
        [ [ d("11-28"), "Admin Duties", "11" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      paid!(period, kai)
      replacement = TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).approve!
        native_lifecycle(period.reload, admin).commit!
        PayPeriodCorrectionService.void!(authorization: rollback, pay_period: period.reload, actor: admin,
          reason: "Void and redo the rehearsal run", acknowledge_later_runs: true)
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: period.reload, actor: admin, reason: "Redo the run")
      end
      [ replacement, TenantScope.with_company(company.id) { replacement.payroll_items.find_by!(employee_id: kai.id) } ]
    end

    def run_payroll!(period, hours)
      post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: { hours: hours },
        headers: { "X-Company-Id" => company.id.to_s }, as: :json
    end

    it "keeps the copy's buckets and $1,022.32 when its hours come back unchanged with no buckets" do
      replacement, copy = replacement_run!
      run_payroll!(replacement, copy.employee_id.to_s => { regular: copy.hours_worked.to_f, overtime: copy.overtime_hours.to_f,
        wage_rates: [] })

      expect(response).to have_http_status(:ok), response.body
      TenantScope.with_company(company.id) do
        expect(copy.reload.wage_rate_hours.size).to eq(2)
        expect(copy.gross_pay.to_d).to eq(BigDecimal("1022.32"))
      end
    end

    it "refuses new scalar hours in place of the copy's buckets" do
      replacement, copy = replacement_run!
      run_payroll!(replacement, copy.employee_id.to_s => { regular: copy.hours_worked.to_f + 1, overtime: copy.overtime_hours.to_f })

      errors = response.parsed_body.dig("results", "errors") || response.parsed_body["errors"]
      expect(errors.to_s).to include("weighted regular rate")
      TenantScope.with_company(company.id) do
        expect(copy.reload.wage_rate_hours.size).to eq(2)
        expect(replacement.reload.status).not_to eq("calculated")
      end
    end
  end

  # #1335: holiday or PTO hours at a rate Payroll time didn't price, entered
  # beside the unchanged worked buckets, and scalar leave sent with them.
  describe "leave beside a Payroll time paycheck's rate buckets" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    def applied!
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10, "Ground Instruction" => 20 }, weighted: true)
      category_shifts!(kai, (0..4).map { |offset| [ d("11-22") + offset, "Flight Hours", "6" ] } +
        [ [ d("11-28"), "Admin Duties", "11" ] ]) # 30h Flight + 11h Admin, 1h overtime
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      apply_native_time!(period, admin)
      [ kai, period, TenantScope.with_company(company.id) { period.payroll_items.find_by!(employee_id: kai.id) } ]
    end

    def ground_leave(kai, holiday)
      rate = TenantScope.with_company(company.id) { kai.wage_rates_on(nov_end).find { |row| row.label == "Ground Instruction" } }
      { "employee_wage_rate_id" => rate.id, "label" => "Ground Instruction", "rate" => 20, "regular_hours" => 0,
        "overtime_hours" => 0, "holiday_hours" => holiday, "pto_hours" => 0, "is_primary" => false, "active" => true }
    end

    def save_leave!(period, item, buckets:, holiday:)
      patch "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}",
        params: { payroll_item: { wage_rate_hours: buckets, holiday_hours: holiday } }, as: :json
    end

    it "saves, calculates and applies again with a new holiday bucket, keeping the weighted overtime" do
      kai, period, item = applied!
      save_leave!(period, item, buckets: worksheet_buckets(item) + [ ground_leave(kai, 8) ], holiday: 8)
      expect(response).to have_http_status(:ok), response.body

      TenantScope.with_company(company.id) do
        ground = item.reload.wage_rate_hours.find { |entry| entry["label"] == "Ground Instruction" }
        expect(ground.values_at("regular_pay", "overtime_pay", "exact_rate")).to eq([ "0.0", "0.0", "20.0" ])
        expect(item.holiday_hours.to_d).to eq(8)
        expect(gross_only!(item, kai).gross_pay.to_d).to eq(BigDecimal("1182.32")) # $1,022.32 + 8h x $20
        # The leave changed the applied buckets, so Payroll time is applied again before the run goes on.
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem&.first).to eq("payroll_time_stale")
      end

      apply_native_time!(period, admin)
      TenantScope.with_company(company.id) do
        expect(item.reload.wage_rate_hours.find { |entry| entry["label"] == "Ground Instruction" }["holiday_hours"].to_d).to eq(8)
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem).to be_nil
        expect(gross_only!(item, kai).gross_pay.to_d).to eq(BigDecimal("1182.32"))
      end

      # Saving the row unchanged keeps it as Payroll time applied it.
      save_leave!(period, item.reload, buckets: worksheet_buckets(item), holiday: 8)
      expect(response).to have_http_status(:ok), response.body
      TenantScope.with_company(company.id) do
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem).to be_nil
        item.reload.calculate!
        expect(item.reload.gross_pay.to_d).to eq(BigDecimal("1182.32"))
      end
    end

    it "never takes cents a request sends on a leave bucket" do
      kai, period, item = applied!
      sneaky = ground_leave(kai, 8).merge("regular_pay" => "50.00", "overtime_pay" => "0.00", "exact_rate" => "20.0")
      save_leave!(period, item, buckets: worksheet_buckets(item) + [ sneaky ], holiday: 8)

      expect(response).to have_http_status(:ok), response.body
      TenantScope.with_company(company.id) do
        ground = item.reload.wage_rate_hours.find { |entry| entry["label"] == "Ground Instruction" }
        expect(ground.values_at("regular_pay", "overtime_pay")).to eq([ "0.0", "0.0" ])
        expect(gross_only!(item, kai).gross_pay.to_d).to eq(BigDecimal("1182.32"))
      end
    end

    it "refuses a leave bucket with no pay rate ID or label" do
      kai, period, item = applied!
      [ ground_leave(kai, 8).except("employee_wage_rate_id"), ground_leave(kai, 8).merge("employee_wage_rate_id" => nil, "label" => "") ]
        .each do |bucket|
          save_leave!(period, item, buckets: worksheet_buckets(item) + [ bucket ], holiday: 8)
          expect(response).to have_http_status(:unprocessable_entity)
          expect(response.parsed_body["errors"].join).to include("against one of this worker's pay rates")
        end
      TenantScope.with_company(company.id) do
        expect(item.reload.wage_rate_hours.map { |entry| entry["label"] }).to contain_exactly("Flight Hours", "Admin Duties")
        expect(item.holiday_hours.to_d).to eq(0)
      end
    end

    def run_payroll!(period, hours)
      post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: { hours: hours },
        headers: { "X-Company-Id" => company.id.to_s }, as: :json
    end

    def run_errors
      (response.parsed_body.dig("results", "errors") || response.parsed_body["errors"] || response.parsed_body["error"]).to_s
    end

    it "refuses Calculate Payroll leave that disagrees with the buckets, or arrives without them" do
      _kai, period, item = applied!
      hours = { regular: item.hours_worked.to_f, overtime: item.overtime_hours.to_f }
      run_payroll!(period, item.employee_id.to_s => hours.merge(wage_rates: worksheet_buckets(item), holiday: 8))
      expect(run_errors).to include("don't match the hours entered against")

      run_payroll!(period, item.employee_id.to_s => hours.merge(pto: 4))
      expect(run_errors).to include("Enter holiday or PTO hours against one of their rates")

      TenantScope.with_company(company.id) do
        expect([ item.reload.holiday_hours.to_d, item.pto_hours.to_d ]).to eq([ 0, 0 ])
        expect(item.wage_rate_hours.sum { |entry| entry["holiday_hours"].to_d + entry["pto_hours"].to_d }).to eq(0)
        expect(period.reload.status).not_to eq("calculated")
      end
    end

    it "takes Calculate Payroll leave that matches the buckets sent with it" do
      kai, period, item = applied!
      run_payroll!(period, item.employee_id.to_s => { regular: item.hours_worked.to_f, overtime: item.overtime_hours.to_f,
        wage_rates: worksheet_buckets(item) + [ ground_leave(kai, 8) ], holiday: 8 })
      expect(run_errors).not_to include("don't match")

      TenantScope.with_company(company.id) do
        ground = item.reload.wage_rate_hours.find { |entry| entry["label"] == "Ground Instruction" }
        expect([ ground["holiday_hours"].to_d, ground["regular_pay"] ]).to eq([ 8, "0.0" ])
        expect(item.holiday_hours.to_d).to eq(8)
      end
    end

    it "refuses scalar holiday hours that don't match the buckets sent with them" do
      _kai, period, item = applied!
      save_leave!(period, item, buckets: worksheet_buckets(item), holiday: 8)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"].join).to include("don't match the hours entered against")
      TenantScope.with_company(company.id) do
        expect(item.reload.holiday_hours.to_d).to eq(0)
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem).to be_nil
      end
    end
  end
end
