# frozen_string_literal: true

require "rails_helper"

# #1324 acceptance: multi-rate AIRE workers paid from native time. The five
# shapes below re-derive the November 16-30, 2026 dry run (p3.18) from its
# numeric evidence only: each worker's per-day category lines, the wage rate
# each line paid at and the dollars. Names, rates IDs and labels are synthetic.
# Each worker's native paycheck is compared with a twin paycheck holding the
# rate buckets the legacy AIRE import wrote, calculated by the same payroll
# calculator: hours, earnings, gross and net must differ by $0.00.
RSpec.describe Timekeeping::NativePayApply do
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

  before do
    ensure_verified_test_tax_years(2026)
  end

  # The twin paycheck: the legacy import's rate buckets, priced by the same
  # calculator. Label => [regular, overtime].
  def legacy_reference!(period, twin, buckets)
    TenantScope.with_company(company.id) do
      rates = twin.wage_rates_on(period.end_date).index_by(&:label)
      item = period.payroll_items.create!(company_id: company.id, employee: twin, employment_type: "hourly",
        pay_rate: rates.values.find(&:is_primary).rate)
      item.wage_rate_hours = buckets.map do |label, (regular, overtime)|
        rate = rates.fetch(label)
        { "employee_wage_rate_id" => rate.id, "label" => label, "rate" => rate.rate, "is_primary" => rate.is_primary,
          "active" => true, "regular_hours" => regular, "overtime_hours" => overtime.to_d, "holiday_hours" => 0, "pto_hours" => 0 }
      end
      item.hours_worked = buckets.values.sum { |regular, _| regular.to_d }
      item.overtime_hours = buckets.values.sum { |_, overtime| overtime.to_d }
      item.save!
      item
    end
  end

  def earnings(item)
    item.payroll_item_earnings.reload.order(:category, :label).map do |earning|
      [ earning.category, earning.label, earning.hours&.to_d, earning.rate&.to_d, earning.amount.to_d ]
    end
  end

  def money(item)
    item.reload.slice(:hours_worked, :overtime_hours, :gross_pay, :net_pay, :total_deductions, :withholding_tax,
      :social_security_tax, :medicare_tax).transform_values(&:to_d)
  end

  context "with the five November 16-30 multi-rate shapes" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    # W73ba-shape: $30 / $30 / $10, three rates on Nov 21 and two on Nov 20 and
    # 23, and an "Other" line the company mapping pays as Flight Hours.
    let(:shapes) do
      {
        "Kai" => {
          rates: { "Flight Hours" => 30, "Ground Instruction" => 30, "Admin Duties" => 10 },
          # $30 and $10 in one workweek: the work profile must be verified
          # for the weighted average before native time can pay it.
          weighted: true,
          lines: [
            [ d("11-17"), "Flight Hours", "0.7" ], [ d("11-18"), "Ground Instruction", "1.0" ],
            [ d("11-19"), "Flight Hours", "1.3" ], [ d("11-20"), "Flight Hours", "1.5" ],
            [ d("11-20"), "Ground Instruction", "1.0" ], [ d("11-21"), "Flight Hours", "1.0" ],
            # AIRE's "Other" line paid as Flight Hours through mapping 3. A demo
            # company can't hold an AIRE source, so the line is Flight Hours
            # here; the mapping itself is covered below.
            [ d("11-21"), "Ground Instruction", "0.5" ], [ d("11-21"), "Flight Hours", "0.5" ],
            [ d("11-21"), "Ground Instruction", "1.0" ], [ d("11-22"), "Flight Hours", "0.7" ],
            [ d("11-23"), "Flight Hours", "1.0" ], [ d("11-23"), "Admin Duties", "5.25" ],
            [ d("11-29"), "Flight Hours", "0.6" ]
          ],
          legacy: { "Flight Hours" => [ "7.3", 0 ], "Ground Instruction" => [ "3.5", 0 ], "Admin Duties" => [ "5.25", 0 ] },
          wages: "376.5"
        },
        # W30d5-shape: identical-dollar rates, 41.97 hours over three workweeks.
        "Lani" => {
          rates: { "Flight Hours" => 30, "Ground Instruction" => 30 },
          lines: [
            [ d("11-16"), "Flight Hours", "2.0" ], [ d("11-16"), "Flight Hours", "2.0" ], [ d("11-16"), "Ground Instruction", "1.0" ],
            [ d("11-18"), "Ground Instruction", "2.0" ], [ d("11-18"), "Flight Hours", "1.3" ], [ d("11-18"), "Flight Hours", "0.5" ],
            [ d("11-18"), "Ground Instruction", "2.0" ], [ d("11-18"), "Flight Hours", "1.6" ], [ d("11-19"), "Flight Hours", "1.5" ],
            [ d("11-20"), "Flight Hours", "1.0" ], [ d("11-20"), "Flight Hours", "0.7" ], [ d("11-20"), "Flight Hours", "1.9" ],
            [ d("11-20"), "Flight Hours", "2.0" ], [ d("11-21"), "Flight Hours", "0.5" ], [ d("11-21"), "Flight Hours", "1.5" ],
            [ d("11-21"), "Flight Hours", "2.0" ], [ d("11-23"), "Flight Hours", "1.0" ], [ d("11-24"), "Flight Hours", "1.7" ],
            [ d("11-25"), "Flight Hours", "1.8" ], [ d("11-26"), "Flight Hours", "0.5" ], [ d("11-26"), "Flight Hours", "0.5" ],
            [ d("11-27"), "Ground Instruction", "2.0" ], [ d("11-27"), "Flight Hours", "1.3" ], [ d("11-27"), "Flight Hours", "0.5" ],
            [ d("11-28"), "Flight Hours", "1.6" ], [ d("11-28"), "Flight Hours", "0.77" ], [ d("11-28"), "Flight Hours", "0.5" ],
            [ d("11-30"), "Ground Instruction", "1.0" ], [ d("11-30"), "Ground Instruction", "2.0" ],
            [ d("11-30"), "Flight Hours", "1.5" ], [ d("11-30"), "Flight Hours", "1.8" ]
          ],
          legacy: { "Flight Hours" => [ "31.97", 0 ], "Ground Instruction" => [ "10.0", 0 ] },
          wages: "1259.1"
        },
        # W8793-shape.
        "Malia" => {
          rates: { "Flight Hours" => 30, "Ground Instruction" => 30 },
          lines: [
            [ d("11-17"), "Flight Hours", "1.9" ], [ d("11-17"), "Ground Instruction", "0.5" ], [ d("11-19"), "Flight Hours", "1.9" ],
            [ d("11-21"), "Flight Hours", "1.4" ], [ d("11-21"), "Ground Instruction", "1.5" ], [ d("11-21"), "Ground Instruction", "3.5" ],
            [ d("11-22"), "Flight Hours", "0.5" ], [ d("11-22"), "Flight Hours", "1.2" ], [ d("11-24"), "Flight Hours", "1.3" ],
            [ d("11-24"), "Flight Hours", "2.0" ], [ d("11-28"), "Flight Hours", "1.1" ], [ d("11-28"), "Flight Hours", "0.4" ],
            [ d("11-28"), "Flight Hours", "1.1" ], [ d("11-28"), "Ground Instruction", "1.0" ], [ d("11-30"), "Flight Hours", "1.5" ]
          ],
          legacy: { "Flight Hours" => [ "14.3", 0 ], "Ground Instruction" => [ "6.5", 0 ] },
          wages: "624.0"
        },
        # Wc2be-shape.
        "Noa" => {
          rates: { "Flight Hours" => 30, "Ground Instruction" => 30 },
          lines: [
            [ d("11-16"), "Flight Hours", "1.6" ], [ d("11-16"), "Flight Hours", "0.6" ], [ d("11-16"), "Flight Hours", "0.8" ],
            [ d("11-16"), "Flight Hours", "1.4" ], [ d("11-16"), "Ground Instruction", "1.0" ], [ d("11-18"), "Flight Hours", "1.4" ],
            [ d("11-19"), "Flight Hours", "1.1" ], [ d("11-20"), "Ground Instruction", "1.0" ], [ d("11-23"), "Flight Hours", "0.6" ],
            [ d("11-23"), "Flight Hours", "0.5" ], [ d("11-23"), "Ground Instruction", "1.0" ], [ d("11-23"), "Flight Hours", "0.9" ],
            [ d("11-23"), "Flight Hours", "0.7" ], [ d("11-24"), "Flight Hours", "1.1" ], [ d("11-24"), "Ground Instruction", "1.0" ],
            [ d("11-25"), "Flight Hours", "1.4" ], [ d("11-25"), "Flight Hours", "0.8" ], [ d("11-25"), "Flight Hours", "0.9" ],
            [ d("11-25"), "Flight Hours", "1.5" ], [ d("11-25"), "Flight Hours", "1.3" ], [ d("11-27"), "Ground Instruction", "1.5" ],
            [ d("11-27"), "Flight Hours", "0.6" ], [ d("11-30"), "Flight Hours", "1.0" ], [ d("11-30"), "Flight Hours", "1.3" ],
            [ d("11-30"), "Ground Instruction", "2.5" ]
          ],
          legacy: { "Flight Hours" => [ "19.5", 0 ], "Ground Instruction" => [ "8.0", 0 ] },
          wages: "825.0"
        },
        # Wf3e2-shape.
        "Pua" => {
          rates: { "Flight Hours" => 30, "Ground Instruction" => 30 },
          lines: [
            [ d("11-16"), "Ground Instruction", "1.0" ], [ d("11-16"), "Flight Hours", "0.5" ], [ d("11-16"), "Flight Hours", "1.6" ],
            [ d("11-16"), "Ground Instruction", "1.0" ], [ d("11-17"), "Ground Instruction", "1.0" ], [ d("11-18"), "Flight Hours", "3.0" ],
            [ d("11-18"), "Flight Hours", "3.1" ], [ d("11-19"), "Ground Instruction", "1.0" ], [ d("11-19"), "Flight Hours", "1.2" ]
          ],
          legacy: { "Flight Hours" => [ "9.4", 0 ], "Ground Instruction" => [ "4.0", 0 ] },
          wages: "402.0"
        }
      }
    end

    it "pays every shape at its legacy rates with a $0.00 difference in hours, earnings, gross and net" do
      workers = shapes.to_h do |name, shape|
        employee, twin = aire_worker!(name, shape[:rates], weighted: shape.fetch(:weighted, false))
        category_shifts!(employee, shape[:lines])
        [ name, [ employee, twin ] ]
      end
      authorize_native_pay!(company, admin, starts_on: nov_start)
      period = native_pay_period!(company, start_date: nov_start, end_date: nov_end, pay_date: Date.new(2026, 12, 4))
      twins = shapes.to_h { |name, shape| [ name, legacy_reference!(period, workers[name].last, shape[:legacy]) ] }

      result = apply_native_time!(period, admin)
      expect(result.application.lines.map { |line| line["outcome"] }.uniq).to eq([ "applied" ])
      calculate_native_period!(period, admin)

      TenantScope.with_company(company.id) do
        shapes.each do |name, shape|
          employee = workers[name].first
          native = period.payroll_items.find_by!(employee_id: employee.id)
          twin = twins[name]
          expect(native.hours_source_key).to eq("payroll_time")
          buckets = native.wage_rate_hours.to_h { |entry| [ entry["label"], [ entry["regular_hours"].to_d, entry["overtime_hours"].to_d ] ] }
          expect(buckets).to eq(shape[:legacy].transform_values { |regular, overtime| [ regular.to_d, overtime.to_d ] }), name
          expect(money(native)).to eq(money(twin)), name
          expect(earnings(native)).to eq(earnings(twin)), name
          expect(native.gross_pay.to_d).to eq(shape[:wages].to_d), name
          expect(native.payroll_time_allocations.native_clock.count).to eq(shape[:lines].map(&:first).uniq.size)
          line = result.application.lines.find { |row| row["employee_id"] == employee.id }
          expect(line["wage_rate_hours"].map { |bucket| bucket["employee_wage_rate_id"] })
            .to match_array(employee.employee_wage_rates.pluck(:id))
        end
      end

      native_lifecycle(period.reload, admin).approve!
      TenantScope.with_company(company.id) { expect(period.reload).to be_approved }
    end

    it "holds a multi-rate worker whose shift has no work category or a category no rate matches" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 })
      category_shifts!(kai, [ [ d("11-17"), "Ground Instruction", "2.0" ] ])
      lani, = aire_worker!("Lani", { "Flight Hours" => 30, "Admin Duties" => 10 })
      approved_native_shifts!(company: company, employee: lani, admin: admin, setup: setup, dates: [ d("11-18") ], hours: 2)
      authorize_native_pay!(company, admin, starts_on: nov_start)
      period = native_pay_period!(company, start_date: nov_start, end_date: nov_end, pay_date: Date.new(2026, 12, 4))

      rows = project_native_time!(company, admin, period)
      expect(preview_row(period, kai).dig("pay_preview", "rate_profile_status")).to eq("unmapped_work_category")
      expect(preview_row(period, lani).dig("pay_preview", "rate_profile_status")).to eq("missing_work_category")
      error = begin
        apply_native_time!(period, admin)
      rescue described_class::Error => e
        e
      end
      expect(error.code).to eq("apply_blocked")
      expect(error.details["blockers"].map { |row| row["code"] })
        .to contain_exactly("unmapped_work_category", "missing_work_category")
      TenantScope.with_company(company.id) do
        expect(period.payroll_items.where(hours_source_key: "payroll_time")).to be_empty
      end
    end
  end

  # The preview matches a native category with the AIRE import's matcher: a
  # live company's reviewed mapping still applies once cutover turned its
  # AIRE source off.
  it "pays an Other category as Flight Hours through the latest turned-off AIRE source's category mapping" do
    live = create(:company, organization: organization, payroll_environment: "live", auto_create_fit_check: false)
    employee = TenantScope.as_system(reason: "Lane H matcher spec") { create(:employee, :hourly, company: live, department: nil) }
    TenantScope.with_company(live.id) do
      # With every AIRE source off, the latest one's reviewed mappings apply.
      older = create(:time_tracking_source, company: live, source_type: "aire_services", active: false,
        cutoff_enforcement_starts_on: Date.new(2026, 11, 1))
      TimeTrackingCategoryMapping.create!(company: live, time_tracking_source: older, source_category_key: "other",
        earning_label: "Ground Instruction", import_enabled: true, reviewed_by: admin,
        reason: "Superseded Other mapping", evidence: "Earlier AIRE connection, replaced")
      source = create(:time_tracking_source, company: live, source_type: "aire_services", active: false,
        cutoff_enforcement_starts_on: Date.new(2026, 11, 16))
      TimeTrackingCategoryMapping.create!(company: live, time_tracking_source: source, source_category_key: "other",
        earning_label: "Flight Hours", import_enabled: true, reviewed_by: admin,
        reason: "Other pays as Flight Hours (mapping 3)", evidence: "p3.18 dry run, November 21 line 8")
      employee.employee_wage_rates.destroy_all
      flight = EmployeeWageRate.create!(employee: employee, company_id: live.id, label: "Flight Hours", rate: 30, is_primary: true)
      EmployeeWageRate.create!(employee: employee, company_id: live.id, label: "Ground Instruction", rate: 30)
      rates = employee.reload.wage_rates_on(nov_end)

      matcher = Timekeeping::NativeHoursWorksheetPreview.new.send(:category_rate_matcher, live.id, employee.id)
      expect(matcher.call({ "name" => "Other" }, rates, employee_id: employee.id).first(2)).to eq([ flight, "company_category_mapping" ])
      expect(matcher.call({ "name" => "Ground Instruction" }, rates, employee_id: employee.id).first.label).to eq("Ground Instruction")
      expect(matcher.call({ "name" => "Aircraft Maintenance" }, rates, employee_id: employee.id).first).to be_nil
    end
  end

  # 4h Admin Duties at clock-in, then 4h Flight Hours; closed either
  # directly or by a reviewer's missed clock-out recovery.
  def switched_shift!(employee, date, close:)
    shift = TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      in_at = Time.find_zone!(guam).local(date.year, date.month, date.day, 6).utc
      shift = TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation],
        status: "working", entry_source: "manual_recovery", timezone: guam, clocked_in_at: in_at,
        clock_in_work_date: date, workweek_started_on: date - date.wday.days, paid_break_seconds: 0, unpaid_break_seconds: 0)
      punch = TimekeepingPunch.create!(company: company, clock_subject: subject, employee: employee, shift: shift,
        module_switch: setup[:activation], actor_user: admin, punch_type: "clock_in", capture_channel: "manual_recovery",
        occurred_at: in_at, work_date: date, workweek_started_on: date - date.wday.days, timezone: guam,
        client_action_key: "lane-h-switch-#{shift.id}-in")
      selection = Timekeeping::Assignments.validate_selection!(company: company, clock_subject: subject, site_id: site.id,
        work_category_id: categories.fetch("Admin Duties").id)
      Timekeeping::Assignments.record_recovered_choice!(selection: selection, shift: shift, punch: punch, activation: setup[:activation])
      TimekeepingWorkCategorySwitch.create!(company: company, clock_subject: subject, shift: shift, employee: employee,
        sequence_number: 1, from_work_category_id: categories.fetch("Admin Duties").id, from_work_category_name: "Admin Duties",
        to_work_category: categories.fetch("Flight Hours"), to_work_category_name: "Flight Hours", switched_at: in_at + 4.hours,
        work_date: date, timezone: guam, capture_channel: "manual_recovery", actor_user: admin,
        client_action_key: "lane-h-switch-#{shift.id}", request_fingerprint: SecureRandom.hex(32), reason: "Started flying",
        created_at: Time.current.floor(6))
      if close == :direct
        shift.update!(status: "completed", clocked_out_at: in_at + 8.hours, clock_out_work_date: date, worked_seconds: 8 * 3600)
      end
      shift
    end
    if close == :missed_clock_out
      TenantScope.with_company(company.id) do
        Timekeeping::StaffAssistedEntry.new(audience: :staff).clock_out!(company: company, actor: admin, employee_id: employee.id,
          shift_id: shift.id, action_key: "lane-h-out-#{shift.id}",
          clocked_out_at: (shift.clocked_in_at + 8.hours).in_time_zone(guam).iso8601, reason: "Forgot to clock out")
      end
    end
    approve_native_shift!(company: company, shift: shift.reload, admin: admin, group: setup[:group], activation: setup[:activation]) unless close == :open
    shift
  end

  # AIRE mappings are keyed by AIRE's category slug, which a native category
  # carries as its code.
  it "matches a category's code to a mapping keyed by AIRE's slug before its name" do
    live = create(:company, organization: organization, payroll_environment: "live", auto_create_fit_check: false)
    employee = TenantScope.as_system(reason: "Lane H matcher spec") { create(:employee, :hourly, company: live, department: nil) }
    TenantScope.with_company(live.id) do
      source = create(:time_tracking_source, company: live, source_type: "aire_services", active: false,
        cutoff_enforcement_starts_on: Date.new(2026, 11, 16))
      TimeTrackingCategoryMapping.create!(company: live, time_tracking_source: source, source_category_key: "maintenance",
        earning_label: "Flight Hours", import_enabled: true, reviewed_by: admin,
        reason: "Maintenance pays as Flight Hours", evidence: "Reviewed AIRE category mapping")
      employee.employee_wage_rates.destroy_all
      flight = EmployeeWageRate.create!(employee: employee, company_id: live.id, label: "Flight Hours", rate: 30, is_primary: true)
      EmployeeWageRate.create!(employee: employee, company_id: live.id, label: "Admin Duties", rate: 10)
      rates = employee.reload.wage_rates_on(nov_end)
      preview = Timekeeping::NativeHoursWorksheetPreview.new
      matcher = preview.send(:category_rate_matcher, live.id, employee.id)

      expect(preview.send(:category_rate, matcher, "Aircraft Maintenance", "maintenance", rates, employee.id)).to eq(flight)
      expect(preview.send(:category_rate, matcher, "Aircraft Maintenance", nil, rates, employee.id)).to be_nil
      expect(preview.send(:category_rate, matcher, "Admin Duties", "ADM", rates, employee.id).label).to eq("Admin Duties")
    end
  end

  def wage_earnings_total(item)
    TenantScope.with_company(company.id) do
      item.payroll_item_earnings.reload.select { |row| row.category.in?(%w[regular overtime]) }.sum(0.to_d, &:amount)
    end
  end

  # What a weighted-average week owes (29 CFR 778.115): straight time for
  # every hour at its own rate, plus half the regular rate (straight time /
  # all hours) for each overtime hour. Hours are [rate, hours] pairs.
  def weighted_gross(hours, overtime)
    straight = hours.sum { |rate, value| rate.to_r * value.to_r }
    total = hours.sum { |_rate, value| value.to_r }
    (straight + straight / total / 2 * overtime.to_r).to_d(20).round(2)
  end

  # $30 Flight Hours and $10 Admin Duties in one workweek, some days both.
  context "with mixed dollar rates over 40 hours" do
    let(:week_lines) do
      [
        [ d("11-23"), "Flight Hours", "6" ], [ d("11-23"), "Admin Duties", "3" ],
        [ d("11-24"), "Flight Hours", "8" ], [ d("11-25"), "Flight Hours", "6" ],
        [ d("11-25"), "Admin Duties", "3" ], [ d("11-26"), "Flight Hours", "8" ],
        [ d("11-27"), "Flight Hours", "8" ], [ d("11-27"), "Admin Duties", "3" ]
      ]
    end

    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    it "pays the weighted regular-rate overtime premium the preview and the shadow comparator expect" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, week_lines) # 36h Flight Hours + 9h Admin Duties = 45h, 5h overtime
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))

      native, pay = paid!(period, kai)
      expect(pay).to include("rate_profile_status" => "verified_mixed_rate_weighted", "rate_source" => "work_category",
        "calculation_method" => "weighted_average_29_cfr_778_115", "effective_regular_rate" => 26.0,
        "estimated_overtime_premium_pay" => 65.0, "estimated_gross_pay" => 1235.0)
      expect([ native.hours_worked.to_d, native.overtime_hours.to_d ]).to eq([ 40.to_d, 5.to_d ])
      expect(native.gross_pay.to_d).to eq(1235) # 1,170 straight time + 0.5 x $26 x 5
      expect(wage_earnings_total(native)).to eq(1235)

      # Every hour is paid its own rate, and the premium on top is half the
      # weighted regular rate per overtime hour, whichever rate it fell on.
      buckets = native.wage_rate_hours
      premium = native.gross_pay.to_d - (36 * 30 + 9 * 10)
      rows = buckets.map do |entry|
        { hours: entry["regular_hours"].to_d + entry["overtime_hours"].to_d, rate: entry["rate"].to_d, ot: entry["overtime_hours"].to_d }
      end
      weighted, = Timekeeping::AireShadowComparator::Policy.premiums(rows)
      expect(weighted).to eq(65)
      expect(premium).to eq(65)
    end

    it "holds mixed dollar rates for a worker not verified for the weighted average" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 })
      category_shifts!(kai, week_lines)
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))

      expect(preview_row(period, kai).dig("pay_preview", "rate_profile_status")).to eq("unsupported_mixed_rate")
      expect { apply_native_time!(period, admin) }.to raise_error(described_class::Error) { |error|
        expect(error.details["blockers"].first["code"]).to eq("unsupported_mixed_rate")
      }
    end

    # Rounding each rate's hours to hundredths before pricing lost cents here.
    {
      "30h at $30 and 11h at $10" => [ { "Flight Hours" => 30, "Admin Duties" => 10 },
        [ [ "Flight Hours", "30" ], [ "Admin Duties", "11" ] ], "1022.32" ],
      "21h at $30, 13h at $10 and 7h at $20" => [ { "Flight Hours" => 30, "Admin Duties" => 10, "Ground Instruction" => 20 },
        [ [ "Flight Hours", "21" ], [ "Admin Duties", "13" ], [ "Ground Instruction", "7" ] ], "910.98" ],
      "30h01m at $30 and 10h59m at $10" => [ { "Flight Hours" => 30, "Admin Duties" => 10 },
        [ [ "Flight Hours", Rational(1801, 60) ], [ "Admin Duties", Rational(659, 60) ] ], "1022.65" ]
    }.each do |label, (rates, totals, expected)|
      it "pays #{label} over a 41-hour week to the exact cent" do
        kai, = aire_worker!("Kai", rates, weighted: true)
        # The first rate's hours over Sun-Thu, each other rate on its own
        # later day, so the 41st hour is overtime on the last rate.
        lines = totals.flat_map.with_index do |(category, hours), index|
          days = index.zero? ? 5 : 1
          per_day = hours.to_r / days
          (0...days).map { |offset| [ index.zero? ? d("11-22") + offset : d("11-26") + index, category, per_day ] }
        end
        category_shifts!(kai, lines)
        period = period!(nov_start, nov_end, Date.new(2026, 12, 4))

        native, pay = paid!(period, kai)
        expected_gross = weighted_gross(totals.map { |category, hours| [ rates.fetch(category), hours ] }, 1)
        expect(expected_gross).to eq(expected.to_d)
        expect(pay["estimated_gross_pay"].to_d).to eq(expected_gross)
        expect(native.gross_pay.to_d).to eq(expected_gross)
        expect(wage_earnings_total(native)).to eq(expected_gross)
        expect(native.overtime_hours.to_d).to eq(1)
      end
    end

    it "pays a worker who only worked their secondary rate at that rate" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 })
      category_shifts!(kai, [ [ d("11-23"), "Admin Duties", "8" ], [ d("11-24"), "Admin Duties", "6" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))

      native, pay = paid!(period, kai)
      expect(pay).to include("rate_source" => "work_category", "calculation_method" => "single_rate")
      expect(native.gross_pay.to_d).to eq(140)
      expect(native.wage_rate_hours.map { |entry| [ entry["label"], entry["regular_hours"].to_d ] }).to eq([ [ "Admin Duties", 14.to_d ] ])
    end

    it "fails freshness when hours move between rates after the apply, even with the same totals" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, [ [ d("11-23"), "Flight Hours", "6" ], [ d("11-24"), "Admin Duties", "4" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      native, = paid!(period, kai)

      TenantScope.with_company(company.id) do
        freshness = PayrollSourceFreshness.new(period.reload)
        expect(freshness.applied_time_problem).to be_nil
        # 6h Flight Hours and 4h Admin Duties become 5h and 5h.
        moved = native.wage_rate_hours.map { |entry| entry.merge("regular_hours" => 5) }
        expect(moved.sum { |entry| entry["regular_hours"] }).to eq(native.hours_worked.to_d)
        native.update_columns(custom_columns_data: native.custom_columns_data.merge("wage_rate_hours" => moved))
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem&.first).to eq("payroll_time_stale")
      end
    end
  end

  # Mid-shift category switches split one shift's time between rates.
  context "with a mid-shift work category switch" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    [ :direct, :missed_clock_out ].each do |close|
      it "prices each side of the switch at its own rate (#{close.to_s.humanize(capitalize: false)})" do
        kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
        switched_shift!(kai, d("11-24"), close: close)
        period = period!(nov_start, nov_end, Date.new(2026, 12, 4))

        native, pay = paid!(period, kai)
        expect(pay["estimated_gross_pay"]).to eq(160.0) # 4h x $10 + 4h x $30
        expect(native.gross_pay.to_d).to eq(160)
        expect(native.wage_rate_hours.to_h { |entry| [ entry["label"], entry["regular_hours"].to_d ] })
          .to eq("Admin Duties" => 4.to_d, "Flight Hours" => 4.to_d)
        TenantScope.with_company(company.id) do
          keys = PayrollSourceFreshness.new(period.reload).evidence.entries.map { |row| row["kind"] }
          expect(keys).to include("category_switch", "work_choice")
        end
      end
    end

    it "holds the switched shift's mixed rates for a worker not verified for the weighted average" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 })
      switched_shift!(kai, d("11-24"), close: :direct)
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))

      expect(preview_row(period, kai).dig("pay_preview", "rate_profile_status")).to eq("unsupported_mixed_rate")
    end
  end

  context "with a multi-rate paycheck whose leave totals disagree" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    # #1335: the single-rate path took the larger total and cleared the
    # buckets; now both stay as they were and the worker is held.
    it "holds a single-rate apply, keeping the buckets and the paycheck totals" do
      ben, = aire_worker!("Ben", { "Flight Hours" => 20 })
      category_shifts!(ben, [ [ d("11-24"), "Flight Hours", "8" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      item = TenantScope.with_company(company.id) do
        rate = ben.wage_rates_on(nov_end).first
        period.payroll_items.create!(company_id: company.id, employee: ben, employment_type: "hourly", pay_rate: 20,
          holiday_hours: 8, wage_rate_hours: [ { "employee_wage_rate_id" => rate.id, "label" => "Flight Hours", "rate" => 20,
            "regular_hours" => 0, "overtime_hours" => 0, "holiday_hours" => 4, "pto_hours" => 0 } ])
      end
      expect(preview_row(period, ben).dig("pay_preview", "calculation_method")).to eq("single_rate")

      expect { apply_native_time!(period, admin) }.to raise_error(described_class::Error) { |error|
        expect(error.details["blockers"].map { |row| row["message"] }.join).to include("don't match the hours saved against")
      }
      TenantScope.with_company(company.id) do
        item.reload
        expect(item.holiday_hours.to_d).to eq(8)
        expect(item.wage_rate_hours.map { |entry| entry["holiday_hours"].to_d }).to eq([ 4 ])
        expect(item.hours_source_key).to be_nil
      end
    end
  end

  context "with a single-rate Payroll time paycheck whose leave total was cleared" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    it "holds applying again at one rate, keeping the bucket leave and the zero total" do
      ben, = aire_worker!("Ben", { "Flight Hours" => 20 })
      category_shifts!(ben, [ [ d("11-24"), "Flight Hours", "8" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      apply_native_time!(period, admin)
      item = TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: ben.id)
        rate = ben.wage_rates_on(nov_end).first
        item.update_columns(holiday_hours: 0, custom_columns_data: item.custom_columns_data.merge("wage_rate_hours" => [
          { "employee_wage_rate_id" => rate.id, "label" => "Flight Hours", "rate" => 20, "regular_hours" => 0,
            "overtime_hours" => 0, "holiday_hours" => 4, "pto_hours" => 0 }
        ]))
        item
      end
      expect(item.hours_source_key).to eq("payroll_time")
      expect(preview_row(period, ben).dig("pay_preview", "calculation_method")).to eq("single_rate")

      expect { apply_native_time!(period, admin) }.to raise_error(described_class::Error) { |error|
        expect(error.details["blockers"].map { |row| row["message"] }.join).to include("don't match the hours saved against")
      }
      TenantScope.with_company(company.id) do
        item.reload
        expect(item.holiday_hours.to_d).to eq(0)
        expect(item.wage_rate_hours.map { |entry| entry["holiday_hours"].to_d }).to eq([ 4 ])
        expect(item.hours_source_key).to eq("payroll_time")
      end
    end
  end

  # Sun Dec 27 - Sat Jan 2 spans the December 16-31 and January 1-15
  # payrolls. The weighted rate uses every hour of the workweek.
  context "with a mixed-rate workweek spanning two payrolls" do
    before { travel_to Time.find_zone!(guam).local(2027, 1, 5, 9) }

    it "pays December $1,231 and January $111, $1,342 for the workweek" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      lines = [
        [ Date.new(2026, 12, 27), "Flight Hours", "8" ], [ Date.new(2026, 12, 28), "Flight Hours", "6" ],
        [ Date.new(2026, 12, 28), "Admin Duties", "3" ], [ Date.new(2026, 12, 29), "Flight Hours", "8" ],
        [ Date.new(2026, 12, 30), "Flight Hours", "6" ], [ Date.new(2026, 12, 30), "Admin Duties", "3" ],
        [ Date.new(2026, 12, 31), "Flight Hours", "8" ], [ Date.new(2026, 12, 31), "Admin Duties", "3" ],
        [ Date.new(2027, 1, 1), "Admin Duties", "2" ], [ Date.new(2027, 1, 2), "Admin Duties", "3" ]
      ] # Dec 27-31: 36h Flight + 9h Admin (5h overtime); Jan 1-2: 5h Admin, all overtime
      category_shifts!(kai, lines)
      december = period!(Date.new(2026, 12, 16), Date.new(2026, 12, 31), Date.new(2026, 12, 31))
      january = native_pay_period!(company, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15),
        pay_date: Date.new(2027, 1, 20))

      # (36 x $30 + 14 x $10) / 50h = $24.40 regular rate.
      dec_item, dec_pay = paid!(december, kai)
      week = dec_pay["workweek_rate_calculations"].find { |calc| calc["workweek_started_on"] == "2026-12-27" }
      expect(week).to include("effective_regular_rate" => 24.4, "period_overtime_hours" => 5.0, "period_overtime_premium_pay" => 61.0)
      expect(dec_item.gross_pay.to_d).to eq(1231) # 1,170 straight time + 0.5 x $24.40 x 5

      # January: 5 Admin hours at $10 straight time + 0.5 x $24.40 x 5 = $111,
      # though the workweek's Flight Hours were all in December. The run pays
      # in 2027, whose withholding tables are not verified yet, so a full
      # calculation is refused; the calculator's gross step prices the
      # applied buckets on its own.
      jan_pay = preview_row(january, kai).fetch("pay_preview")
      apply_native_time!(january, admin)
      jan_item = TenantScope.with_company(company.id) do
        item = january.payroll_items.find_by!(employee_id: kai.id)
        HourlyPayrollCalculator.new(kai.reload, item).send(:calculate_gross_pay)
        item
      end
      expect(jan_pay["estimated_gross_pay"]).to eq(111.0)
      expect([ jan_item.hours_worked.to_d, jan_item.overtime_hours.to_d ]).to eq([ 0.to_d, 5.to_d ])
      expect(jan_item.gross_pay.to_d).to eq(111)
      expect(jan_item.wage_rate_hours.map { |entry| [ entry["label"], entry["overtime_hours"].to_d, entry["overtime_pay"].to_d ] })
        .to eq([ [ "Admin Duties", 5.to_d, 111.to_d ] ])
      expect(dec_item.gross_pay.to_d + jan_item.gross_pay.to_d).to eq(1342)
      expect(weighted_gross([ [ 30, 36 ], [ 10, 14 ] ], 10)).to eq(1342)
    end
  end

  context "with a spanning workweek whose cents round across the period boundary" do
    before { travel_to Time.find_zone!(guam).local(2027, 1, 5, 9) }

    # Dec 27-31: 36h Flight Hours + 9h01m Admin Duties; Jan 1-2: 5h07m Admin.
    it "never gives a cent back from a rate with no January time, so no earning is negative" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, spanning_lines(dec_admin_last: Rational(181, 60), jan_admin_second: Rational(187, 60)))
      period!(Date.new(2026, 12, 16), Date.new(2026, 12, 31), Date.new(2026, 12, 31))
      january = native_pay_period!(company, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15),
        pay_date: Date.new(2027, 1, 20))

      pay = preview_row(january, kai).fetch("pay_preview")
      apply_native_time!(january, admin)
      TenantScope.with_company(company.id) do
        item = gross_only!(january.payroll_items.find_by!(employee_id: kai.id), kai)
        expect(pay["estimated_gross_pay"]).to eq(113.48)
        expect(item.wage_rate_hours.map { |entry| entry.slice("label", "regular_pay", "overtime_pay") })
          .to eq([ { "label" => "Admin Duties", "regular_pay" => "0.0", "overtime_pay" => "113.48" } ])
        expect(item.gross_pay.to_d).to eq(BigDecimal("113.48"))
        earnings = item.payroll_item_earnings.map { |row| [ row.category, row.label, row.amount.to_d ] }
        expect(earnings).to eq([ [ "overtime", "Admin Duties OT", BigDecimal("113.48") ] ])
        expect(item.payroll_item_earnings.map(&:amount)).to all(be >= 0)
      end
    end
  end

  # A correction copy keeps Payroll time's exact cents only while every
  # bucket still matches the Payroll time paycheck it came from.
  context "when a Payroll time payroll is voided and redone" do
    let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    def committed_weighted_run!
      kai, twin = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, (0..4).map { |offset| [ d("11-22") + offset, "Flight Hours", "6" ] } +
        [ [ d("11-28"), "Admin Duties", "11" ] ]) # 30h Flight + 11h Admin, 1h overtime
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      native, = paid!(period, kai)
      expect(native.gross_pay.to_d).to eq(BigDecimal("1022.32"))
      TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).approve!
        native_lifecycle(period.reload, admin).commit!
        PayPeriodCorrectionService.void!(authorization: rollback, pay_period: period.reload, actor: admin,
          reason: "Void and replacement the rehearsal run", acknowledge_later_runs: true)
      end
      replacement = TenantScope.with_company(company.id) do
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: period.reload, actor: admin, reason: "Redo the run")
      end
      [ kai, twin, replacement ]
    end

    it "keeps the weighted overtime on an unchanged replacement" do
      kai, _twin, replacement = committed_weighted_run!
      calculate_native_period!(replacement, admin)

      copy = TenantScope.with_company(company.id) { replacement.payroll_items.find_by!(employee_id: kai.id) }
      expect(copy).to have_attributes(timekeeping_source: "correction_reference", hours_source_key: nil)
      expect(copy.gross_pay.to_d).to eq(BigDecimal("1022.32"))
    end

    it "holds a replacement whose hours changed but still carry Payroll time's cents" do
      kai, _twin, replacement = committed_weighted_run!
      TenantScope.with_company(company.id) do
        copy = replacement.payroll_items.find_by!(employee_id: kai.id)
        moved = copy.wage_rate_hours.map do |entry|
          entry["label"] == "Admin Duties" ? entry.merge("regular_hours" => entry["regular_hours"] - 1) : entry
        end
        copy.update_columns(custom_columns_data: copy.custom_columns_data.merge("wage_rate_hours" => moved))
        expect { copy.reload.calculate! }.to raise_error(StandardError, /weighted regular rate/)
      end
    end

    it "refuses a copy whose bucket lost both exact amounts, beside a complete one" do
      kai, _twin, replacement = committed_weighted_run!
      TenantScope.with_company(company.id) do
        copy = replacement.payroll_items.find_by!(employee_id: kai.id)
        expect(copy.wage_rate_hours.size).to eq(2)
        stripped = copy.wage_rate_hours.map do |entry|
          entry["label"] == "Admin Duties" ? entry.except("regular_pay", "overtime_pay", "exact_rate") : entry
        end
        copy.update_columns(custom_columns_data: copy.custom_columns_data.merge("wage_rate_hours" => stripped))
        expect { copy.reload.calculate! }.to raise_error(StandardError, /weighted regular rate/)
      end
    end

    it "holds a Payroll time paycheck whose buckets were all removed" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, [ [ d("11-23"), "Flight Hours", "6" ], [ d("11-24"), "Admin Duties", "4" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      apply_native_time!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        item.update_columns(custom_columns_data: item.custom_columns_data.except("wage_rate_hours"))
        expect { item.reload.calculate! }.to raise_error(StandardError, /pay rates are missing/)
      end
    end

    it "refuses a Payroll time paycheck whose bucket lost both exact amounts, beside a complete one" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, [ [ d("11-23"), "Flight Hours", "6" ], [ d("11-24"), "Admin Duties", "4" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      apply_native_time!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        stripped = item.wage_rate_hours.map do |entry|
          entry["label"] == "Admin Duties" ? entry.except("regular_pay", "overtime_pay") : entry
        end
        item.update_columns(custom_columns_data: item.custom_columns_data.merge("wage_rate_hours" => stripped))
        expect { item.reload.calculate! }.to raise_error(StandardError, /incomplete/)
      end
    end

    {
      "only Flight Hours" => ->(buckets) { buckets.reject { |entry| entry["label"] == "Admin Duties" } },
      "Flight Hours twice beside Admin Duties" => ->(buckets) { buckets + buckets.select { |entry| entry["label"] == "Flight Hours" } }
    }.each do |label, edit|
      it "holds a copy holding #{label}, which no longer matches its origin one to one" do
        kai, _twin, replacement = committed_weighted_run!
        TenantScope.with_company(company.id) do
          copy = replacement.payroll_items.find_by!(employee_id: kai.id)
          copy.update_columns(custom_columns_data: copy.custom_columns_data.merge("wage_rate_hours" => edit.call(copy.wage_rate_hours)))
          expect { copy.reload.calculate! }.to raise_error(StandardError, /weighted regular rate/)
        end
      end
    end

    it "holds a copy whose buckets were all removed, rather than paying its scalar hours at one rate" do
      kai, _twin, replacement = committed_weighted_run!
      TenantScope.with_company(company.id) do
        copy = replacement.payroll_items.find_by!(employee_id: kai.id)
        copy.update_columns(custom_columns_data: copy.custom_columns_data.except("wage_rate_hours"))
        expect(copy.reload.wage_rate_hours).to be_empty
        expect { copy.calculate! }.to raise_error(StandardError, /pay rates are missing/)
      end
    end

    it "never prices an ordinary entry from saved cents" do
      _kai, twin, replacement = committed_weighted_run!
      TenantScope.with_company(company.id) do
        rate = twin.wage_rates_on(nov_end).find { |row| row.label == "Flight Hours" }
        item = replacement.payroll_items.create!(company_id: company.id, employee: twin, employment_type: "hourly", pay_rate: 30)
        item.wage_rate_hours = [ { "employee_wage_rate_id" => rate.id, "label" => "Flight Hours", "rate" => 30, "regular_hours" => 2,
          "overtime_hours" => 0, "holiday_hours" => 0, "pto_hours" => 0, "regular_pay" => "999.00", "overtime_pay" => "0.00" } ]
        item.save!
        item.calculate!
        expect(item.reload.gross_pay.to_d).to eq(60)
      end
    end
  end

  context "with exact pay on a spanning January paycheck" do
    before { travel_to Time.find_zone!(guam).local(2027, 1, 5, 9) }

    def applied_january!
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, spanning_lines(dec_admin_last: "3", jan_admin_second: "3"))
      period!(Date.new(2026, 12, 16), Date.new(2026, 12, 31), Date.new(2026, 12, 31))
      january = native_pay_period!(company, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15),
        pay_date: Date.new(2027, 1, 20))
      apply_native_time!(january, admin)
      [ kai, january, TenantScope.with_company(company.id) { january.payroll_items.find_by!(employee_id: kai.id) } ]
    end

    def with_bucket!(item, changes)
      item.update_columns(custom_columns_data: item.custom_columns_data.merge(
        "wage_rate_hours" => item.wage_rate_hours.map { |entry| changes.call(entry.dup) }
      ))
      item.reload
    end

    it "fails freshness and the calculation when an exact amount goes missing, even a zero one" do
      kai, january, item = applied_january!
      TenantScope.with_company(company.id) do
        expect(PayrollSourceFreshness.new(january.reload).applied_time_problem).to be_nil
        expect(gross_only!(item, kai).gross_pay.to_d).to eq(111)

        with_bucket!(item, ->(entry) { entry.except("regular_pay") })
        expect(PayrollSourceFreshness.new(january.reload).applied_time_problem&.first).to eq("payroll_time_stale")
        expect { gross_only!(item, kai) }.to raise_error(ArgumentError, /incomplete/)
      end
    end

    it "refuses a bucket that lost both exact amounts instead of pricing it at hours x rate" do
      kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        with_bucket!(item, ->(entry) { entry.except("regular_pay", "overtime_pay") })
        expect { gross_only!(item, kai) }.to raise_error(ArgumentError, /incomplete/)
        expect(PayrollSourceFreshness.new(item.pay_period.reload).applied_time_problem&.first).to eq("payroll_time_stale")
      end
    end

    it "fails freshness when the exact cents change" do
      _kai, january, item = applied_january!
      TenantScope.with_company(company.id) do
        with_bucket!(item, ->(entry) { entry.merge("overtime_pay" => "110.99") })
        expect(PayrollSourceFreshness.new(january.reload).applied_time_problem&.first).to eq("payroll_time_stale")
      end
    end

    it "keeps exact pay when unchanged hours are saved again, and refuses changed ones" do
      _kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        resent = item.wage_rate_hours.map { |entry| entry.except("regular_pay", "overtime_pay", "exact_rate") }
        kept = PayrollWageRateInput.normalize(payroll_item: item, entries: resent)
        expect(kept.map { |entry| entry.values_at("regular_pay", "overtime_pay", "exact_rate") }).to eq([ [ "0.0", "111.0", "10.0" ] ])

        changed = resent.map { |entry| entry.merge("overtime_hours" => entry["overtime_hours"] - 1) }
        expect { PayrollWageRateInput.normalize(payroll_item: item, entries: changed) }
          .to raise_error(ArgumentError, /Apply Payroll time again/)
        expect(PayrollWageRateInput.scalar_leave_edit_problem(item, %w[holiday_hours], allocations: nil))
          .to include("against one of their rates")
        expect(PayrollWageRateInput.scalar_leave_edit_problem(item, %w[holiday_hours], allocations: resent,
          requested: { "holiday_hours" => 0 })).to be_nil
        # #1335: a scalar total that disagrees with the buckets sent beside it is refused.
        expect(PayrollWageRateInput.scalar_leave_edit_problem(item, %w[holiday_hours], allocations: resent,
          requested: { "holiday_hours" => 4 })).to include("don't match the hours entered against")
      end
    end

    # #1335: January paid Admin Duties only, so a Flight Hours holiday bucket
    # is leave at a rate Payroll time didn't price.
    def flight_holiday(item, hours)
      rate = item.employee.wage_rates_on(item.pay_period.end_date).find { |row| row.label == "Flight Hours" }
      { "employee_wage_rate_id" => rate.id, "label" => "Flight Hours", "rate" => 30, "regular_hours" => 0,
        "overtime_hours" => 0, "holiday_hours" => hours, "pto_hours" => 0 }
    end

    it "prices a leave-only bucket beside the exact buckets, and refuses one that carries cents" do
      kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        resent = item.wage_rate_hours.map { |entry| entry.except("regular_pay", "overtime_pay", "exact_rate") }
        kept = PayrollWageRateInput.normalize(payroll_item: item, entries: resent + [ flight_holiday(item, 8) ])
        expect(kept.map { |entry| entry.values_at("label", "regular_pay", "overtime_pay", "exact_rate") })
          .to contain_exactly([ "Admin Duties", "0.0", "111.0", "10.0" ], [ "Flight Hours", "0.0", "0.0", "30.0" ])

        item.wage_rate_hours = kept
        item.holiday_hours = 8
        item.save!
        expect(gross_only!(item.reload, kai).gross_pay.to_d).to eq(351) # $111 + 8h x $30

        # A zero-hour bucket that brings cents is worked pay the source never had.
        priced = flight_holiday(item, 8).merge("regular_pay" => "50.0", "overtime_pay" => "0.0")
        expect { PayrollWageRateInput.normalize(payroll_item: item, entries: resent + [ priced ]) }
          .to raise_error(ArgumentError, /Apply Payroll time again/)
      end
    end

    it "prices a leave-only bucket saved without cents, and holds one with unreadable cents" do
      kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        item.update_columns(holiday_hours: 8, custom_columns_data: item.custom_columns_data.merge(
          "wage_rate_hours" => item.wage_rate_hours + [ flight_holiday(item, 8) ]
        ))
        expect(Timekeeping::NativeExactPay.honored(item.reload)).to eq([ true, false ])
        expect(gross_only!(item, kai).gross_pay.to_d).to eq(351)

        item.update_columns(custom_columns_data: item.custom_columns_data.merge(
          "wage_rate_hours" => item.wage_rate_hours.map { |entry| entry["label"] == "Flight Hours" ? entry.merge("regular_pay" => "x") : entry }
        ))
        expect { gross_only!(item.reload, kai) }.to raise_error(ArgumentError, /incomplete/)
      end
    end

    it "applies again with a leave-only bucket and keeps it" do
      kai, january, item = applied_january!
      TenantScope.with_company(company.id) do
        item.update_columns(holiday_hours: 8, custom_columns_data: item.custom_columns_data.merge(
          "wage_rate_hours" => PayrollWageRateInput.normalize(payroll_item: item, entries: item.wage_rate_hours + [ flight_holiday(item, 8) ])
        ))
      end
      apply_native_time!(january, admin)
      TenantScope.with_company(company.id) do
        item.reload
        expect(item.wage_rate_hours.to_h { |entry| [ entry["label"], entry["holiday_hours"].to_d ] })
          .to eq("Admin Duties" => 0, "Flight Hours" => 8)
        expect(item.holiday_hours.to_d).to eq(8)
        expect(PayrollSourceFreshness.new(january.reload).applied_time_problem).to be_nil
        expect(gross_only!(item, kai).gross_pay.to_d).to eq(351)
      end
    end

    it "holds applying again when the paycheck's holiday total disagrees with its buckets, keeping both" do
      _kai, january, item = applied_january!
      TenantScope.with_company(company.id) { item.update_columns(holiday_hours: 8) }

      expect { apply_native_time!(january, admin) }.to raise_error(described_class::Error) { |error|
        expect(error.details["blockers"].map { |row| row["message"] }.join).to include("don't match the hours saved against")
      }
      TenantScope.with_company(company.id) do
        expect(item.reload.holiday_hours.to_d).to eq(8)
        expect(item.wage_rate_hours.sum { |entry| entry["holiday_hours"].to_d }).to eq(0)
      end
    end

    it "holds a Payroll time paycheck whose leave total was cleared beside bucket leave, keeping both" do
      _kai, january, item = applied_january!
      TenantScope.with_company(company.id) do
        item.update_columns(holiday_hours: 0, custom_columns_data: item.custom_columns_data.merge(
          "wage_rate_hours" => PayrollWageRateInput.normalize(payroll_item: item, entries: item.wage_rate_hours + [ flight_holiday(item, 8) ])
        ))
      end
      buckets = TenantScope.with_company(company.id) { item.reload.wage_rate_hours }

      expect { apply_native_time!(january, admin) }.to raise_error(described_class::Error) { |error|
        expect(error.details["blockers"].map { |row| row["message"] }.join).to include("don't match the hours saved against")
      }
      TenantScope.with_company(company.id) do
        expect(item.reload.holiday_hours.to_d).to eq(0)
        expect(item.wage_rate_hours).to eq(buckets)
      end
    end

    it "records a fresh application once after a leave edit, then replays it" do
      _kai, january, item = applied_january!
      TenantScope.with_company(company.id) do
        item.update_columns(holiday_hours: 8, custom_columns_data: item.custom_columns_data.merge(
          "wage_rate_hours" => PayrollWageRateInput.normalize(payroll_item: item, entries: item.wage_rate_hours + [ flight_holiday(item, 8) ])
        ))
      end
      counts = lambda do
        TenantScope.with_company(company.id) do
          [ NativeTimePayApplication.where(pay_period_id: january.id).count,
            AuditLog.where(record_type: "NativeTimePayApplication", action: "payroll_time.apply").count ]
        end
      end
      applications, audits = counts.call

      first = apply_native_time!(january, admin, key: "leave-edit-1")
      expect(first.replayed).to be(false)
      expect(counts.call).to eq([ applications + 1, audits + 1 ])

      again = apply_native_time!(january, admin, key: "leave-edit-2")
      expect([ again.replayed, again.application.id ]).to eq([ true, first.application.id ])
      expect(counts.call).to eq([ applications + 1, audits + 1 ])

      retry_first = apply_native_time!(january, admin, key: "leave-edit-1")
      expect([ retry_first.replayed, retry_first.application.id ]).to eq([ true, first.application.id ])
      expect(counts.call).to eq([ applications + 1, audits + 1 ])
    end

    it "refuses a leave bucket with no pay rate ID, even one labeled like a rate" do
      _kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        [ flight_holiday(item, 8).except("employee_wage_rate_id"), flight_holiday(item, 8).merge("employee_wage_rate_id" => "", "label" => "") ]
          .each do |bucket|
            expect { PayrollWageRateInput.normalize(payroll_item: item, entries: item.wage_rate_hours + [ bucket ]) }
              .to raise_error(ArgumentError, /against one of this worker's pay rates/)
          end
      end
    end

    it "holds exact pay whose bucket rate moved off the rate it was computed at" do
      kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        with_bucket!(item, ->(entry) { entry.merge("rate" => 12) })
        expect { gross_only!(item, kai) }.to raise_error(ArgumentError, /pay rate changed/)
        expect(PayrollSourceFreshness.new(item.pay_period.reload).applied_time_problem&.first).to eq("payroll_time_stale")
      end
    end

    def copy_of!(origin, period_start:, employee:)
      other = native_pay_period!(company, start_date: period_start, end_date: period_start + 14, pay_date: period_start + 19)
      other.payroll_items.create!(company_id: company.id, employee: employee, employment_type: "hourly",
        pay_rate: origin.pay_rate, hours_worked: origin.hours_worked, overtime_hours: origin.overtime_hours,
        wage_rate_hours: origin.wage_rate_hours, timekeeping_source: "correction_reference", financial_correction_origin_item: origin)
    end

    it "holds a copy whose Payroll time origin lost its exact cents, rather than pricing it at hours x rate" do
      kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        copy = copy_of!(item, period_start: Date.new(2027, 1, 16), employee: kai)
        with_bucket!(item, ->(entry) { entry.except("regular_pay", "overtime_pay") })
        expect { gross_only!(copy.reload, kai) }.to raise_error(ArgumentError, /weighted regular rate/)
      end
    end

    it "holds an empty copy whose Payroll time origin lost the buckets its application recorded" do
      kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        item.update_columns(custom_columns_data: item.custom_columns_data.except("wage_rate_hours"))
        copy = copy_of!(item.reload, period_start: Date.new(2027, 1, 16), employee: kai)
        expect([ item.wage_rate_hours, copy.wage_rate_hours ]).to eq([ [], [] ])
        expect { gross_only!(copy, kai) }.to raise_error(ArgumentError, /pay rates are missing/)
      end
    end

    it "holds a copy whose correction lineage runs out before reaching its source" do
      kai, _january, item = applied_january!
      TenantScope.with_company(company.id) do
        first = copy_of!(item, period_start: Date.new(2027, 1, 16), employee: kai)
        second = copy_of!(first, period_start: Date.new(2027, 2, 1), employee: kai)
        stub_const("Timekeeping::NativeExactPay::MAX_GENERATIONS", 1)
        expect { gross_only!(second, kai) }.to raise_error(ArgumentError, /can't be traced back/)
      end
    end

    it "prices an ordinary multi-rate paycheck, and its correction, at hours x rate" do
      _kai, january, _item = applied_january!
      TenantScope.with_company(company.id) do
        twin = Employee.find_by!(company_id: company.id, first_name: "KaiTwin")
        rate = twin.wage_rates_on(january.end_date).find { |row| row.label == "Admin Duties" }
        flight = twin.wage_rates_on(january.end_date).find { |row| row.label == "Flight Hours" }
        manual = january.payroll_items.create!(company_id: company.id, employee: twin, employment_type: "hourly", pay_rate: 30)
        manual.wage_rate_hours = [
          { "employee_wage_rate_id" => flight.id, "label" => "Flight Hours", "rate" => 30, "regular_hours" => 2, "overtime_hours" => 0 },
          { "employee_wage_rate_id" => rate.id, "label" => "Admin Duties", "rate" => 10, "regular_hours" => 0, "overtime_hours" => 1 }
        ]
        manual.save!
        expect(gross_only!(manual, twin).gross_pay.to_d).to eq(75) # 2 x $30 + 1 x $10 x 1.5
        copy = copy_of!(manual.reload, period_start: Date.new(2027, 1, 16), employee: twin)
        expect(Timekeeping::NativeExactPay.lineage(copy).first).to eq(:non_native)
        expect(gross_only!(copy, twin).gross_pay.to_d).to eq(75)
      end
    end

    it "keeps the January weighted overtime on an unchanged correction copy" do
      kai, january, item = applied_january!
      TenantScope.with_company(company.id) do
        other = native_pay_period!(company, start_date: Date.new(2027, 1, 16), end_date: Date.new(2027, 1, 31),
          pay_date: Date.new(2027, 2, 5))
        copy = other.payroll_items.create!(company_id: company.id, employee: kai, employment_type: "hourly",
          pay_rate: item.pay_rate, hours_worked: item.hours_worked, overtime_hours: item.overtime_hours,
          wage_rate_hours: item.wage_rate_hours, timekeeping_source: "correction_reference",
          financial_correction_origin_item: item)
        expect(gross_only!(copy, kai).gross_pay.to_d).to eq(111)
        expect(january.reload.payroll_items.count).to eq(1)
      end
    end
  end

  context "with work choice and category switch changes after approval" do
    before { travel_to Time.find_zone!(guam).local(2026, 12, 10, 9) }

    it "names both kinds of change in the status and in a late-correction plan" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, [ [ d("11-23"), "Flight Hours", "6" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      paid!(period, kai)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }

      switched_shift!(kai, d("11-25"), close: :open)
      TenantScope.with_company(company.id) do
        service = PayrollSourceFreshness.new(period.reload)
        status = service.status_payload
        labels = status.fetch("changes").map { |row| row["label"] }
        expect(labels).to include("Shift site and work category", "Work category change")

        service.record_disposition!(actor: admin, expected_source_digest: status.fetch("expected_source_digest"),
          paying_path: "next_regular_payroll", deliver_by: PayrollBusinessClock.today.iso8601,
          reason: "Pay the late shift on the next regular payroll")
        history = PayrollSourceFreshness.new(period.reload).status_payload.fetch("dispositions").first.fetch("changes")
        expect(history.map { |row| row["label"] }).to include("Shift site and work category", "Work category change")
      end
    end

    it "keeps a seal recorded before work choices were evidence fresh, and still catches real changes" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, [ [ d("11-23"), "Flight Hours", "6" ] ])
      period = period!(nov_start, nov_end, Date.new(2026, 12, 4))
      paid!(period, kai)
      TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).approve!
        service = PayrollSourceFreshness.new(period.reload)
        current = service.evidence
        expect(current.entries.map { |row| row["kind"] }).to include("work_choice")
        # A seal as the code before evidence version 2 wrote it.
        legacy = PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: "staff_approval",
          payable_revision_digest: current.payable_revision_digest, source_digest: current.version_1_source_digest,
          native_manifest_digest: current.native_manifest_digest, source_watermark_at: current.source_watermark_at,
          spanning_started_on: current.spanning_started_on, spanning_ended_on: current.spanning_ended_on,
          material_ended_on: current.material_ended_on, sealed_by: admin, sealed_at: Time.current,
          evidence: { "version" => 1, "entries" => current.entries.reject { |row| row["kind"].in?(%w[work_choice category_switch]) } })
        expect(legacy.source_digest).not_to eq(current.source_digest)
        expect(service.send(:verify_against!, legacy, stage: "staff_approval", allow_disposition: false)).to eq(legacy)

        new_seal = PayrollSourceSeal.where(pay_period_id: period.id, stage: "staff_approval").where.not(id: legacy.id).last
        expect(new_seal.evidence["version"]).to eq(PayrollSourceFreshness::EVIDENCE_VERSION)
      end

      category_shifts!(kai, [ [ d("11-26"), "Admin Duties", "2" ] ])
      TenantScope.with_company(company.id) do
        service = PayrollSourceFreshness.new(period.reload)
        seals = PayrollSourceSeal.where(pay_period_id: period.id, stage: "staff_approval").order(:id).to_a
        seals.each do |seal|
          expect { service.send(:verify_against!, seal, stage: "staff_approval", allow_disposition: false) }
            .to raise_error(PayrollSourceFreshness::StaleError)
        end
        changes = service.send(:uncovered_changes, seals.last, service.evidence).map { |row| row["kind"] }
        expect(changes).to include("shift", "work_choice")
      end
    end
  end
end
