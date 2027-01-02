# frozen_string_literal: true

require "rails_helper"

# The one workweek a clock change splits (p4.12). AIRE's old clock keeps
# Sunday January 10 to Friday January 15 and Payroll takes Saturday January
# 16, so Saturday's overtime depends on hours the old payroll already paid.
# They count toward the week's 40 hours and its weighted average rate (29 CFR
# 778.115) and are never paid again.
RSpec.describe Timekeeping::NativePayApply do
  include NativeTimePayFixture
  include NativeMultiRateFixture
  include OldClockWeekFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { old_clock_company! }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_old_clock_admin") }
  let(:setup) { old_clock_setup! }
  let(:ana) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 18.37) }
  let(:saturday) { OldClockWeekFixture::JAN_16 }
  let(:site) do
    TenantScope.with_company(company.id) do
      TimekeepingSite.create!(company: company, name: "Main Hangar", timezone: guam, status: "active", created_by_user: admin)
    end
  end
  let(:categories) do
    TenantScope.with_company(company.id) do
      [ "Flight Hours", "Admin Duties" ].index_with do |name|
        TimekeepingWorkCategory.create!(company: company, name: name, status: "active", created_by_user: admin)
      end
    end
  end

  before do
    travel_to Time.find_zone!(guam).local(2027, 2, 2, 9)
    verified_2027_taxes!
    setup
  end

  def jan(day) = Date.new(2027, 1, day)

  # hours on each of Monday January 11 to Friday January 15.
  def weekdays(hours, rate = nil, label = nil) = (11..15).map { |day| [ jan(day), hours, rate, label ] }

  def new_run!(start_date: saturday, end_date: Date.new(2027, 1, 31), pay_date: Date.new(2027, 2, 12))
    authorize_native_pay!(company, admin, starts_on: start_date)
    native_pay_period!(company, start_date: start_date, end_date: end_date, pay_date: pay_date)
  end

  def shifts!(employee, days)
    shifts = days.map do |date, hours|
      native_pay_shift!(company: company, employee: employee, activation: setup[:activation], work_date: date, hours: hours)
    end
    shifts.each { |shift| approve_native_shift!(company: company, shift: shift, admin: admin, group: setup[:group], activation: setup[:activation]) }
  end

  def split_week(row) = row.fetch("workweeks").find { |week| week["old_clock"] }

  def apply_error(period)
    apply_native_time!(period, admin)
    raise "expected Payroll time to be refused"
  rescue described_class::Error => e
    e
  end

  def hours(item) = [ item.hours_worked.to_d, item.overtime_hours.to_d ]

  describe "one rate" do
    before { clock_changes_on!(saturday) }

    it "pays Saturday as regular hours while the week stays under 40" do
      old_clock_payroll!({ ana => weekdays(4) })
      shifts!(ana, [ [ saturday, 8 ] ])
      period = new_run!

      expect(split_week(preview_row(period, ana))["old_clock"]).to include("hours" => "20.00", "from" => "2027-01-10",
        "to" => "2027-01-15", "message" => "Includes 20.00 hours from the old clock, January 10–15, for overtime only.")
      item, = paid!(period, ana)
      expect(hours(item)).to eq([ 8, 0 ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("146.96")) # 8 x 18.37
    end

    it "pays the 4 hours past 40 as overtime when the week crosses on Saturday" do
      old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      shifts!(ana, [ [ saturday, 8 ], [ jan(18), 4 ] ])
      period = new_run!

      row = preview_row(period, ana)
      expect(split_week(row)).to include("worked_hours" => 44.0, "regular_hours" => 40.0, "overtime_hours" => 4.0)
      expect(split_week(row).dig("old_clock", "message")).to eq("Includes 36.00 hours from the old clock, January 10–15, for overtime only.")
      expect(row["days"].map { |day| day["work_date"] }).to eq(%w[2027-01-16 2027-01-18])
      item, pay = paid!(period, ana)
      expect(hours(item)).to eq([ 8, 4 ])
      # 4 x 18.37 + 4 x 27.555 on Saturday, 4 x 18.37 on Monday.
      expect(item.gross_pay.to_d).to eq(BigDecimal("257.18"))
      expect(pay["estimated_gross_pay"]).to eq(257.18)
    end

    it "pays all of Saturday as overtime when the week was over 40 before it" do
      old_clock_payroll!({ ana => weekdays(BigDecimal("8.8")) })
      shifts!(ana, [ [ saturday, 8 ] ])
      item, = paid!(new_run!, ana)

      expect(hours(item)).to eq([ 0, 8 ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("220.44")) # 8 x 27.555
    end

    it "counts Saturday without its unpaid lunch" do
      old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      shift = TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id)
        in_at = Time.find_zone!(guam).local(2027, 1, 16, 8).utc
        shift = TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation], status: "completed",
          entry_source: "phone", timezone: guam, clocked_in_at: in_at, clocked_out_at: in_at + 8.5.hours, clock_in_work_date: saturday,
          clock_out_work_date: saturday, workweek_started_on: jan(10), paid_break_seconds: 0, unpaid_break_seconds: 1_200,
          worked_seconds: (8.5 * 3600).to_i - 1_200)
        TimekeepingBreak.create!(company: company, clock_subject: subject, employee: ana, shift: shift, module_switch: setup[:activation],
          break_type: "unpaid_meal", capture_channel: "manual_recovery", actor_user: admin, status: "completed", started_at: in_at + 4.hours,
          ended_at: in_at + 4.hours + 20.minutes, start_work_date: saturday, end_work_date: saturday, workweek_started_on: jan(10),
          timezone: guam, paid: false, qualifying_unpaid_meal: true, fully_relieved: true,
          minimum_unpaid_meal_seconds: 0, meal_relief_source: "company_policy", duration_seconds: 1_200, start_action_key: "lunch-in", end_action_key: "lunch-out")
        shift
      end
      approve_native_shift!(company: company, shift: shift, admin: admin, group: setup[:group], activation: setup[:activation])
      item, = paid!(new_run!, ana)

      # 8.5 hours less a 20 minute lunch is 8.17: 4 regular, 4.17 overtime.
      expect(hours(item)).to eq([ 4, BigDecimal("4.17") ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("188.38")) # 4 x 18.37 + 4.17 x 27.555
    end

    it "counts someone new as 0 hours once the old payroll is final" do
      ben = native_pay_employee!(company, admin, setup[:group], first_name: "Ben", pay_rate: 21.15)
      old_clock_payroll!({ ana => weekdays(8) })
      shifts!(ben, [ [ saturday, 8 ] ])
      period = new_run!

      expect(split_week(preview_row(period, ben)).dig("old_clock", "message")).to eq("No hours from the old clock, January 10–15.")
      item, = paid!(period, ben)
      expect(hours(item)).to eq([ 8, 0 ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("169.20"))
    end

    it "never counts converted copies of the old clock's shifts beside the old payroll" do
      old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      shifts!(ana, [ [ jan(14), BigDecimal("7.2") ], [ saturday, 8 ] ])
      item, = paid!(new_run!, ana)

      expect(hours(item)).to eq([ 4, 4 ])
    end

    it "leaves the payroll after the split week alone" do
      old_clock_payroll!({ ana => weekdays(8) })
      shifts!(ana, [ [ Date.new(2027, 2, 1), 8 ] ])
      authorize_native_pay!(company, admin, starts_on: saturday)
      later = native_pay_period!(company, start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 15), pay_date: Date.new(2027, 2, 26))

      expect(project_native_time!(company, admin, later)).not_to have_key("old_clock_hours")
      expect(split_week(preview_row(later, ana))).to be_nil
    end
  end

  describe "two rates" do
    before { clock_changes_on!(saturday) }

    it "uses the old clock's hours and rates in the week's weighted average rate" do
      pilot, = aire_worker!("Pia", { "Flight Hours" => 35.5, "Admin Duties" => 20 }, weighted: true)
      old_clock_payroll!({ pilot => weekdays(6, 20, "Admin Duties") + [ [ jan(13), 6, 35.5, "Flight Hours" ] ] })
      category_shifts!(pilot, [ [ saturday, "Flight Hours", "4" ], [ saturday, "Admin Duties", "4" ] ])
      item, pay = paid!(new_run!, pilot)

      # 34 x 20 + 10 x 35.50 = 1,035.00 over 44 hours is 23.5227 an hour.
      # Saturday: 222.00 straight time + half of 23.5227 x 4 hours = 47.05.
      expect(pay["effective_regular_rate"]).to eq(23.5227)
      expect(pay["estimated_overtime_premium_pay"]).to eq(47.05)
      expect(pay["estimated_straight_time_pay"]).to eq(222.0)
      expect(hours(item)).to eq([ 4, 4 ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("269.05"))
    end

    it "averages in a raise that starts with the new clock" do
      worker, = aire_worker!("Rae", { "Admin Duties" => 18 }, weighted: true)
      old_clock_payroll!({ worker => weekdays(BigDecimal("7.2"), 16, "Admin Duties") })
      category_shifts!(worker, [ [ saturday, "Admin Duties", "8" ] ])
      item, = paid!(new_run!, worker)

      # 36 x 16 + 8 x 18 = 720.00 over 44 hours; 144.00 + 720.00 / 44 / 2 x 4 = 32.73.
      expect(hours(item)).to eq([ 4, 4 ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("176.73"))
    end

    it "refuses a changed rate when the worker has no rate saved in Payroll to price it from" do
      worker = ana
      TenantScope.with_company(company.id) do
        EmployeeWorkProfile.where(employee_id: worker.id).update_all(mixed_rate_pay_basis: "weighted_average_778_115")
      end
      old_clock_payroll!({ ana => weekdays(BigDecimal("7.2"), 16, "Regular") })
      shifts!(ana, [ [ saturday, 8 ] ])
      period = new_run!
      project_native_time!(company, admin, period)

      expect(apply_error(period).details["blockers"]).to contain_exactly(include("employee_id" => ana.id, "code" => "unsupported_mixed_rate"))
    end
  end

  describe "workers with no overtime" do
    before { clock_changes_on!(saturday) }

    it "doesn't need the old clock's hours for a contractor or a salaried person" do
      contractor = native_pay_employee!(company, admin, setup[:group], first_name: "Cai", pay_rate: 25)
      salaried = native_pay_employee!(company, admin, setup[:group], first_name: "Sol", pay_rate: 52_000)
      TenantScope.as_system(reason: "Old clock week fixture") do
        contractor.update_columns(employment_type: "contractor", contractor_type: "individual", contractor_pay_type: "hourly")
        EmployeeWorkProfile.where(employee_id: contractor.id).update_all(pay_basis: "contractor")
        EmployeeWorkProfile.where(employee_id: salaried.id).update_all(pay_basis: "salary", overtime_status: "exempt")
      end
      # The old payroll isn't final, which would hold anyone with overtime.
      [ contractor, salaried ].each { |person| shifts!(person, [ [ saturday, 9 ] ]) }
      period = new_run!

      manifest = project_native_time!(company, admin, period)
      expect(manifest).not_to have_key("old_clock_hours")
      expect(manifest["employees"].size).to eq(2)
      expect(manifest["employees"].filter_map { |row| split_week(row) }).to be_empty
      row = manifest["employees"].find { |entry| entry["employee_id"] == contractor.id }
      expect(row["compensable_hours"]).to include("regular_hours" => 9.0, "overtime_hours" => 0.0)
    end
  end

  describe "other start dates" do
    it "counts only Sunday for a February 1 start" do
      travel_to Time.find_zone!(guam).local(2027, 2, 16, 9)
      clock_changes_on!(Date.new(2027, 2, 1))
      old_clock_payroll!({ ana => [ [ Date.new(2027, 1, 31), 8 ] ] }, start_date: jan(16), end_date: jan(31))
      shifts!(ana, (1..5).map { |day| [ Date.new(2027, 2, day), 8 ] })
      period = new_run!(start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 15), pay_date: Date.new(2027, 2, 26))

      expect(split_week(preview_row(period, ana)).dig("old_clock", "message"))
        .to eq("Includes 8.00 hours from the old clock, January 31, for overtime only.")
      item, = paid!(period, ana)
      expect(hours(item)).to eq([ 32, 8 ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("808.28")) # 32 x 18.37 + 8 x 27.555
    end

    it "needs nothing from the old clock when the change is on a Sunday" do
      clock_changes_on!(jan(17))
      shifts!(ana, (18..22).map { |day| [ jan(day), 8 ] })
      period = new_run!(start_date: jan(17))

      expect(project_native_time!(company, admin, period)).not_to have_key("old_clock_hours")
      item, = paid!(period, ana)
      expect(hours(item)).to eq([ 40, 0 ])
    end

    it "changes nothing for a company with no clock change" do
      shifts!(ana, [ [ saturday, 8 ] ])
      period = new_run!

      expect(project_native_time!(company, admin, period)).not_to have_key("old_clock_hours")
      item, = paid!(period, ana)
      expect(hours(item)).to eq([ 8, 0 ])
    end
  end

  describe "when the old clock's hours aren't settled" do
    before do
      clock_changes_on!(saturday)
      shifts!(ana, [ [ saturday, 8 ] ])
    end

    def expect_whole_run_refused(reason, message)
      period = new_run!
      manifest = project_native_time!(company, admin, period)
      expect(manifest["old_clock_hours"]).to include("status" => "not_final", "reason" => reason, "message" => a_string_including(message))
      row = manifest["employees"].sole
      expect(row["pay_preview"]).to include("supported" => false, "estimated_gross_pay" => nil, "suppression_reason" => a_string_including(message))
      expect(row["compensable_hours"]).to include("allocation_complete" => false, "overtime_hours" => nil)

      error = apply_error(period)
      expect([ error.code, error.status ]).to eq([ "old_clock_hours_not_final", :conflict ])
      expect(error.message).to include(message)
      TenantScope.with_company(company.id) { expect(period.payroll_items).to be_empty }
    end

    it "refuses the preview and the apply while the old payroll hasn't come in" do
      expect_whole_run_refused("no_finalized_regular_legacy_batch_covering_span", "Commit the payroll that pays those days")
    end

    it "lets a final paycheck go when only other workers need the old clock's hours" do
      ben = native_pay_employee!(company, admin, setup[:group], first_name: "Ben", pay_rate: 21.15)
      shifts!(ben, [ [ jan(18), 8 ] ])
      authorize_native_pay!(company, admin, starts_on: saturday)
      final = native_pay_period!(company, start_date: saturday, end_date: Date.new(2027, 1, 31), pay_date: Date.new(2027, 2, 12), run_purpose: "final")
      TenantScope.with_company(company.id) do
        final.payroll_items.create!(company: company, employee: ben, employment_type: "hourly", pay_rate: 21.15, payment_delivery_method: "paper_check")
      end
      apply_native_time!(final, admin)
      TenantScope.with_company(company.id) { expect(hours(final.payroll_items.reload.sole)).to eq([ 8, 0 ]) }
    end

    it "refuses while the old payroll is approved but not committed" do
      old_clock_payroll!({ ana => weekdays(8) }, status: "approved")
      expect_whole_run_refused("no_finalized_regular_legacy_batch_covering_span", "final hours from the old clock for January 10–15")
    end

    it "refuses after the old payroll is voided" do
      old = old_clock_payroll!({ ana => weekdays(8) })
      old.update_columns(correction_status: "voided", voided_at: Time.current)
      expect_whole_run_refused("legacy_batch_voided", "was voided")
    end

    it "refuses after the old batch is reopened" do
      old_clock_payroll!({ ana => weekdays(8) })
      allow(AirePayrollCalendarPeriod).to receive(:superseded_batch?).and_return(true)
      expect_whole_run_refused("legacy_batch_reopened", "were reopened")
    end

    it "refuses when the old batch covers only part of the week" do
      old_clock_payroll!({ ana => [ [ jan(11), 8 ] ] }, end_date: jan(14))
      expect_whole_run_refused("no_finalized_regular_legacy_batch_covering_span", "final hours from the old clock")
    end

    it "refuses when the old batch has time for someone who isn't matched" do
      old_clock_payroll!({ ana => weekdays(8) }, holds: [ [ nil, jan(13), 5, "pending_approval" ] ])
      expect_whole_run_refused("legacy_batch_does_not_add_up", "isn't matched to a worker")
    end

    # One worker's hours in doubt: only that worker waits.
    def expect_worker_refused(message)
      period = new_run!
      manifest = project_native_time!(company, admin, period)
      expect(manifest.dig("old_clock_hours", "status")).to eq("final")
      expect(manifest["employees"].sole.dig("pay_preview", "suppression_reason")).to include(message)
      error = apply_error(period)
      expect(error.code).to eq("apply_blocked")
      expect(error.details["blockers"]).to contain_exactly(include("employee_id" => ana.id, "code" => "old_clock_hours_unsettled",
        "message" => a_string_including(message)))
    end

    it "holds a worker whose old shift is still waiting" do
      old_clock_payroll!({ ana => weekdays(7) }, holds: [ [ ana, jan(14), 5, "pending_approval" ] ])
      expect_worker_refused("still holding their time from January 14")
    end

    it "counts a shift the old managers denied as not worked" do
      old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) }, holds: [ [ ana, jan(14), 5, "denied_approval" ] ])
      item, = paid!(new_run!, ana)
      expect(hours(item)).to eq([ 4, 4 ])
    end

    it "holds a worker whose old paycheck has hours typed in by hand" do
      old = old_clock_payroll!({ ana => weekdays(7) })
      TenantScope.with_company(company.id) { old.payroll_items.sole.update_columns(hours_worked: 43) }
      expect_worker_refused("typed in or changed by hand")
    end

    # Ana's 4 missed hours on January 14, typed on an extra payroll for the same days.
    def extra_payroll!(old, status:)
      TenantScope.with_company(company.id) do
        extra = create(:pay_period, company: company, start_date: jan(1), end_date: jan(15), pay_date: jan(29), status: "draft",
          cycle: "supplemental", run_purpose: "adjustment", corrects_pay_period: old)
        extra.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: ana.pay_rate, hours_worked: 4,
          payment_delivery_method: "paper_check").calculate!
        extra.update_columns(status: status, committed_at: (Time.current if status == "committed"))
        extra
      end
    end

    it "holds a worker whose missed old hours were typed on an extra payroll" do
      old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      extra_payroll!(old, status: "committed")
      expect_worker_refused("typed in or changed by hand")
    end

    it "holds a worker with hours on an extra payroll that isn't committed yet, until they're taken off it" do
      old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      extra = extra_payroll!(old, status: "calculated")
      expect_worker_refused("isn't committed yet")

      TenantScope.with_company(company.id) { extra.payroll_items.sole.update_columns(hours_worked: 0) }
      item, = paid!(PayPeriod.find_by!(company_id: company.id, start_date: saturday), ana)
      expect(hours(item)).to eq([ 4, 4 ])
    end

    def recorded_by_hand!(period, date, entry_id, item: period.payroll_items.sole)
      TenantScope.with_company(company.id) do
        TimeTrackingManualAllocation.create!(company: company, time_tracking_source: old_clock_source, pay_period: period,
          payroll_item: item, employee: ana, created_by: admin, source_user_uuid: SecureRandom.uuid,
          source_time_entry_id: entry_id, source_time_entry_version: 1, original_work_date: date, regular_hours: 4, overtime_hours: 0,
          reconciliation_note: "Made-up hours for this example", status: "committed")
      end
    end

    it "counts hours recorded by hand against an extra payroll, once" do
      old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      extra = extra_payroll!(old, status: "committed")
      recorded_by_hand!(extra, jan(14), "9001")
      item, = paid!(new_run!, ana)
      expect(hours(item)).to eq([ 0, 8 ])
      expect(item.gross_pay.to_d).to eq(BigDecimal("220.44"))
    end

    it "still counts everyone's old hours when a later payroll also pays a missed old shift" do
      ben = native_pay_employee!(company, admin, setup[:group], first_name: "Ben", pay_rate: 21.15)
      old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")), ben => weekdays(8) })
      TenantScope.with_company(company.id) do
        later = create(:pay_period, company: company, start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 15),
          pay_date: Date.new(2027, 2, 28), status: "draft")
        [ [ ana, 84 ], [ ben, 80 ] ].each do |employee, worked|
          later.payroll_items.create!(company: company, employee: employee, employment_type: "hourly", pay_rate: employee.pay_rate,
            hours_worked: worked, payment_delivery_method: "paper_check").calculate!
        end
        later.update_columns(status: "committed", committed_at: Time.current)
        recorded_by_hand!(later, jan(14), "9001", item: later.payroll_items.find_by!(employee_id: ana.id))

        span = Timekeeping::Cutover::SpanningWorkweekEvidence.span_for(company_id: company.id, native_effective_on: saturday)
        evidence = Timekeeping::Cutover::SpanningWorkweekEvidence.new(company_id: company.id, span: span).call
        expect(evidence[:employees].transform_values { |entry| entry.values_at(:total_hours, :problem) })
          .to eq(ana.id => [ 40, nil ], ben.id => [ 40, nil ])
      end
    end

    it "doesn't wait for an open payroll whose hours are all dated before the split week" do
      old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      recorded_by_hand!(extra_payroll!(old, status: "calculated"), jan(5), "9001")
      item, = paid!(new_run!, ana)
      expect(hours(item)).to eq([ 4, 4 ])
    end

    it "holds a worker whose old entry was recorded by hand on two payrolls" do
      old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      2.times { recorded_by_hand!(extra_payroll!(old, status: "committed"), jan(14), "9001") }
      expect_worker_refused("paid more than once")
    end

    it "holds a worker whose hand-recorded hours are on a day Payroll's clock covers" do
      old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
      recorded_by_hand!(extra_payroll!(old, status: "committed"), saturday, "9001")
      expect_worker_refused("a day Payroll's own clock now covers")
    end

    it "holds a worker whose old paycheck was reversed" do
      old = old_clock_payroll!({ ana => weekdays(7) })
      TenantScope.with_company(company.id) { old.payroll_items.sole.update_columns(payroll_reversed_at: Time.current,
        payroll_reversed_by_id: admin.id, payroll_reversal_reason: "Wrong hours") }
      expect_worker_refused("was reversed")
    end
  end

  it "goes stale when the old payroll is corrected after the run was calculated" do
    clock_changes_on!(saturday)
    old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
    shifts!(ana, [ [ saturday, 8 ] ])
    period = new_run!
    paid!(period, ana)
    freshness = -> { TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).applied_time_problem } }
    expect(freshness.call).to be_nil

    TenantScope.with_company(company.id) do
      rows = [ old_clock_line(ana, jan(12), 2, nil, "late") ]
      import = old_clock_import!(old, { "purpose" => "regular", "employees" => [ { "source_user_id" => old_clock_user(ana),
        "adjustments" => rows } ], "exclusions" => [] })
      old_clock_paycheck!(old, import, ana, rows)
    end

    expect(freshness.call&.first).to eq("payroll_time_stale")
    TenantScope.with_company(company.id) do
      expect { native_lifecycle(period.reload, admin).approve! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError)
    end
    apply_native_time!(period, admin)
    calculate_native_period!(period, admin)
    expect(freshness.call).to be_nil
    TenantScope.with_company(company.id) { expect(hours(period.payroll_items.reload.sole)).to eq([ 2, 6 ]) }
  end

  it "refuses when the old payroll changes while the hours are being applied" do
    clock_changes_on!(saturday)
    old = old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")) })
    shifts!(ana, [ [ saturday, 8 ] ])
    period = new_run!
    late = lambda do
      rows = [ old_clock_line(ana, jan(12), 2, nil, "late") ]
      import = old_clock_import!(old, { "purpose" => "regular", "employees" => [ { "source_user_id" => old_clock_user(ana),
        "adjustments" => rows } ], "exclusions" => [] })
      old_clock_paycheck!(old, import, ana, rows)
    end
    # After the preview has read the old hours, before the run is sealed.
    allow_any_instance_of(described_class).to receive(:remove_stale_payroll_time!).and_wrap_original do |original, *args|
      late.call
      original.call(*args)
    end

    expect(apply_error(period)).to have_attributes(code: "stale_manifest", message: /old clock's hours changed/)
    TenantScope.with_company(company.id) { expect(NativeTimePayApplication.where(pay_period_id: period.id)).to be_empty }
  end

  it "passes the first close check on the payroll it applied" do
    clock_changes_on!(saturday)
    pilot, = aire_worker!("Pia", { "Flight Hours" => 35.5, "Admin Duties" => 20 }, weighted: true)
    old_clock_payroll!({ ana => weekdays(BigDecimal("7.2")), pilot => weekdays(6, 20, "Admin Duties") + [ [ jan(13), 6, 35.5, "Flight Hours" ] ] })
    shifts!(ana, [ [ saturday, 8 ] ])
    category_shifts!(pilot, [ [ saturday, "Flight Hours", "4" ], [ saturday, "Admin Duties", "4" ] ])
    ben = native_pay_employee!(company, admin, setup[:group], first_name: "Ben", pay_rate: 21.15)
    shifts!(ben, [ [ saturday, 8 ] ])
    period = new_run!
    result = apply_native_time!(period, admin)
    calculate_native_period!(period, admin)
    expect(result.application.evidence["old_clock_hours"].map { |row| row.values_at("employee_id", "hours") })
      .to contain_exactly([ ana.id, "36.00" ], [ pilot.id, "36.00" ], [ ben.id, "0.00" ])

    TenantScope.with_company(company.id) do
      native_lifecycle(period.reload, admin).approve!
      native_lifecycle(period.reload, admin).commit!
      report = Timekeeping::Cutover::FirstNativeCloseVerifier.call(company: company, pay_period: period.reload, native_effective_on: saturday)
      expect(report.dig("checks", "spanning_workweek", "evidence_source")).to eq("db_finalized_legacy_batch")
      rows = report.dig("checks", "spanning_workweek", "employees").index_by { |row| row["employee_id"] }
      expect(rows.transform_values { |row| row["overtime_hours_variance"] }).to eq(ana.id => "0.00", pilot.id => "0.00", ben.id => "0.00")
      expect(report.dig("summary", "blocker_codes").grep(/spanning|hours|wage|gross|cents|exact_pay|net_pay|stale/)).to eq([])
    end
  end
end
