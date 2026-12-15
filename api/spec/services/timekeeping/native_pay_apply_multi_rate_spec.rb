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

  # A worker with the given wage rates (label => dollars, first is primary),
  # assigned the site and every category, plus an identical twin with no time
  # whose paycheck carries the legacy import's buckets.
  def aire_worker!(first_name, rates, weighted: false)
    [ first_name, "#{first_name}Twin" ].map do |name|
      employee = native_pay_employee!(company, admin, setup[:group], first_name: name, pay_rate: rates.values.first,
        assigned_at: Time.find_zone!(guam).local(2026, 11, 1))
      TenantScope.with_company(company.id) do
        employee.employee_wage_rates.destroy_all
        rates.each_with_index do |(label, rate), index|
          EmployeeWageRate.create!(employee: employee, company_id: company.id, label: label, rate: rate, is_primary: index.zero?)
        end
        if weighted
          EmployeeWorkProfile.where(employee_id: employee.id).update_all(mixed_rate_pay_basis: "weighted_average_778_115")
        end
        assignment = TimekeepingWorkerAssignment.find_by!(company_id: company.id, employee_id: employee.id)
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site, is_primary: true)
        categories.each_value do |category|
          TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: category)
        end
      end
      employee.reload
    end
  end

  # One completed shift per [date, category, hours] line, back to back from
  # 6:00 AM with ten minutes between them, each carrying its site and
  # category the way a recovered shift records them. All are then approved.
  def category_shifts!(employee, lines)
    clock = Hash.new { |hash, date| hash[date] = Time.find_zone!(guam).local(date.year, date.month, date.day, 6).utc }
    shifts = TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      lines.map do |date, category, hours|
        seconds = (hours.to_d * 3600).to_i
        in_at = clock[date]
        clock[date] = in_at + seconds + 600
        shift = TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation],
          status: "completed", entry_source: "manual_recovery", timezone: guam, clocked_in_at: in_at,
          clocked_out_at: in_at + seconds, clock_in_work_date: date, clock_out_work_date: date,
          workweek_started_on: date - date.wday.days, paid_break_seconds: 0, unpaid_break_seconds: 0, worked_seconds: seconds)
        punch = TimekeepingPunch.create!(company: company, clock_subject: subject, employee: employee, shift: shift,
          module_switch: setup[:activation], actor_user: admin, punch_type: "clock_in", capture_channel: "manual_recovery",
          occurred_at: in_at, work_date: date, workweek_started_on: date - date.wday.days, timezone: guam,
          client_action_key: "lane-h-#{shift.id}-in", metadata: { "recovery_source" => "outage" })
        selection = Timekeeping::Assignments.validate_selection!(company: company, clock_subject: subject, site_id: site.id,
          work_category_id: categories.fetch(category).id)
        Timekeeping::Assignments.record_recovered_choice!(selection: selection, shift: shift, punch: punch,
          activation: setup[:activation])
        shift
      end
    end
    shifts.each do |shift|
      approve_native_shift!(company: company, shift: shift, admin: admin, group: setup[:group], activation: setup[:activation])
    end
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

  def preview_row(period, employee)
    project_native_time!(company, admin, period).fetch("employees").find { |row| row["employee_id"] == employee.id }
  end

  def d(date) = Date.parse("2026-#{date}")
  def guam = NativeTimePayFixture::GUAM
  def nov_start = Date.new(2026, 11, 16)
  def nov_end = Date.new(2026, 11, 30)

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
  it "pays an Other category as Flight Hours through the company's AIRE category mapping" do
    live = create(:company, organization: organization, payroll_environment: "live", auto_create_fit_check: false)
    employee = TenantScope.as_system(reason: "Lane H matcher spec") { create(:employee, :hourly, company: live, department: nil) }
    TenantScope.with_company(live.id) do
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

  # $30 Flight Hours and $10 Admin Duties in one workweek, some days both.
  # 29 CFR 778.115: regular rate = straight time / all hours; overtime
  # premium = half that rate per overtime hour.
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
      kai, twin = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      category_shifts!(kai, week_lines) # 36h Flight Hours + 9h Admin Duties = 45h, 5h overtime
      authorize_native_pay!(company, admin, starts_on: nov_start)
      period = native_pay_period!(company, start_date: nov_start, end_date: nov_end, pay_date: Date.new(2026, 12, 4))

      pay = preview_row(period, kai).fetch("pay_preview")
      expect(pay).to include("rate_profile_status" => "verified_mixed_rate_weighted",
        "calculation_method" => "weighted_average_29_cfr_778_115", "effective_regular_rate" => 26.0,
        "estimated_overtime_premium_pay" => 65.0, "estimated_gross_pay" => 1235.0)

      # Overtime shared 36:9 across the rates: the legacy-shaped twin holds the same buckets.
      twin_item = legacy_reference!(period, twin, { "Flight Hours" => [ "32", "4" ], "Admin Duties" => [ "8", "1" ] })
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)

      TenantScope.with_company(company.id) do
        native = period.payroll_items.find_by!(employee_id: kai.id)
        expect(native.hours_worked.to_d).to eq(40)
        expect(native.overtime_hours.to_d).to eq(5)
        expect(native.gross_pay.to_d).to eq(1235) # 1,170 straight time + 0.5 x $26 x 5
        expect(money(native)).to eq(money(twin_item.reload))
        expect(earnings(native)).to eq(earnings(twin_item))

        rows = native.wage_rate_hours.map do |entry|
          { hours: entry["regular_hours"].to_d + entry["overtime_hours"].to_d, rate: entry["rate"].to_d,
            ot: entry["overtime_hours"].to_d }
        end
        weighted, paid = Timekeeping::AireShadowComparator::Policy.premiums(rows)
        expect([ weighted, paid ]).to eq([ 65.to_d, 65.to_d ])
      end
    end

    it "holds mixed dollar rates for a worker not verified for the weighted average" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 })
      category_shifts!(kai, week_lines)
      authorize_native_pay!(company, admin, starts_on: nov_start)
      period = native_pay_period!(company, start_date: nov_start, end_date: nov_end, pay_date: Date.new(2026, 12, 4))

      expect(preview_row(period, kai).dig("pay_preview", "rate_profile_status")).to eq("unsupported_mixed_rate")
      expect { apply_native_time!(period, admin) }.to raise_error(described_class::Error) { |error|
        expect(error.details["blockers"].first["code"]).to eq("unsupported_mixed_rate")
      }
    end
  end

  # Sun Dec 27 - Sat Jan 2 spans the December 16-31 payroll. The weighted rate
  # uses every hour of the workweek, Jan 1-2 included.
  context "with a mixed-rate workweek spanning the period end" do
    before do
      travel_to Time.find_zone!(guam).local(2027, 1, 5, 9)
    end

    it "prices December's overtime at the whole workweek's weighted regular rate" do
      kai, twin = aire_worker!("Kai", { "Flight Hours" => 30, "Admin Duties" => 10 }, weighted: true)
      lines = [
        [ Date.new(2026, 12, 27), "Flight Hours", "8" ], [ Date.new(2026, 12, 28), "Flight Hours", "6" ],
        [ Date.new(2026, 12, 28), "Admin Duties", "3" ], [ Date.new(2026, 12, 29), "Flight Hours", "8" ],
        [ Date.new(2026, 12, 30), "Flight Hours", "6" ], [ Date.new(2026, 12, 30), "Admin Duties", "3" ],
        [ Date.new(2026, 12, 31), "Flight Hours", "8" ], [ Date.new(2026, 12, 31), "Admin Duties", "3" ],
        [ Date.new(2027, 1, 1), "Admin Duties", "2" ], [ Date.new(2027, 1, 2), "Admin Duties", "3" ]
      ] # Dec 27-31: 36h Flight + 9h Admin (5h overtime in December); Jan 1-2: 5h Admin
      category_shifts!(kai, lines)
      start = Date.new(2026, 12, 16)
      authorize_native_pay!(company, admin, starts_on: start)
      period = native_pay_period!(company, start_date: start, end_date: Date.new(2026, 12, 31), pay_date: Date.new(2026, 12, 31))

      pay = preview_row(period, kai).fetch("pay_preview")
      week = pay["workweek_rate_calculations"].find { |calc| calc["workweek_started_on"] == "2026-12-27" }
      # (36 x $30 + 14 x $10) / 50h = $24.40; December's 5 overtime hours earn 0.5 x $24.40 x 5 = $61.
      expect(week).to include("effective_regular_rate" => 24.4, "period_overtime_hours" => 5.0, "period_overtime_premium_pay" => 61.0)

      # Overtime shared by whole-week hours, 36:14: 3.6h Flight Hours, 1.4h Admin Duties.
      twin_item = legacy_reference!(period, twin, { "Flight Hours" => [ "32.4", "3.6" ], "Admin Duties" => [ "7.6", "1.4" ] })
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)

      TenantScope.with_company(company.id) do
        native = period.payroll_items.find_by!(employee_id: kai.id)
        expect([ native.hours_worked.to_d, native.overtime_hours.to_d ]).to eq([ 40.to_d, 5.to_d ])
        expect(native.gross_pay.to_d).to eq(1231) # 1,170 straight time + $61
        expect(native.gross_pay.to_d).to eq(pay["estimated_gross_pay"].to_d)
        expect(money(native)).to eq(money(twin_item.reload))
        expect(earnings(native)).to eq(earnings(twin_item))
      end
    end
  end
end
