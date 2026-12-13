# frozen_string_literal: true

# Native time on a live demo company, with a real calculate -> approve ->
# commit lifecycle, for the p2.10 source freshness specs.
module PayrollSourceFreshnessFixture
  PERIOD_START = Date.new(2026, 11, 4) # Wednesday; the workweek starts Sunday Nov 1.
  PERIOD_END = Date.new(2026, 11, 17)  # Tuesday; its workweek runs to Saturday Nov 21.
  PAY_DATE = Date.new(2026, 11, 20)

  def native_company!(organization:, **attributes)
    create(:company, organization: organization, name: "Native Freshness Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "native-freshness-#{SecureRandom.hex(3)}", auto_create_fit_check: false,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "native-freshness" },
      **attributes)
  end

  def native_employee!(company, first_name: "Kai", last_name: "Native")
    TenantScope.as_system(reason: "Native freshness fixture") do
      create(:employee, :hourly, company: company, department: nil, first_name: first_name, last_name: last_name,
        pay_rate: 20, payment_delivery_method: "paper_check", readiness_gate_enforced: false)
    end
  end

  def native_activation!(company, actor)
    TenantScope.with_company(company.id) do
      CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::ShiftReview::SWITCH_KEY) ||
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: actor, expected_id: nil)
    end
  end

  def clock_subject!(company, employee)
    TenantScope.with_company(company.id) do
      TimekeepingClockSubject.find_or_create_by!(company: company, employee: employee, subject_kind: "employee")
    end
  end

  def native_shift!(company:, subject:, activation:, work_date:, hours: 8, status: "completed")
    in_at = Time.find_zone!("Pacific/Guam").local(work_date.year, work_date.month, work_date.day, 8).utc
    out_at = in_at + hours.hours
    completed = status == "completed"
    TenantScope.with_company(company.id) do
      TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation, status: status, entry_source: "phone",
        clocked_in_at: in_at, clocked_out_at: (out_at if completed),
        clock_in_work_date: work_date, clock_out_work_date: (work_date if completed),
        workweek_started_on: work_date - work_date.wday.days, timezone: "Pacific/Guam",
        worked_seconds: (hours * 3600 if completed), paid_break_seconds: 0, unpaid_break_seconds: 0
      )
    end
  end

  def apply_shift_correction!(company:, shift:, activation:, actor:, worked_hours:)
    TenantScope.with_company(company.id) do
      group = TimekeepingReviewGroup.find_by(company_id: company.id, name: "Freshness Group") ||
        TimekeepingReviewGroup.create!(company: company, name: "Freshness Group", status: "active", created_by_user: actor)
      out_at = shift.clocked_in_at + worked_hours.hours
      TimekeepingShiftCorrection.create!(
        company: company, clock_subject: shift.clock_subject, shift: shift, module_switch: activation,
        review_group: group, actor_user: actor, revision_number: 1,
        corrected_clocked_in_at: shift.clocked_in_at, corrected_clocked_out_at: out_at,
        corrected_clock_in_work_date: shift.clock_in_work_date, corrected_clock_out_work_date: shift.clock_in_work_date,
        corrected_workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
        corrected_worked_seconds: worked_hours * 3600, reason: "Worker forgot to clock out on time",
        action_key: "correction-#{SecureRandom.hex(6)}", request_fingerprint: SecureRandom.hex(32), recorded_at: Time.current
      )
    end
  end

  def calculated_native_period!(company:, employee:, actor:, hours: 40)
    TenantScope.with_company(company.id) do
      period = create(:pay_period, company: company, start_date: PERIOD_START, end_date: PERIOD_END, pay_date: PAY_DATE,
        status: "draft")
      item = period.payroll_items.create!(company: company, employee: employee, employment_type: employee.employment_type,
        pay_rate: employee.pay_rate, hours_worked: hours, payment_delivery_method: "paper_check")
      item.calculate!
      period.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: actor.id)
      period
    end
  end

  def lifecycle(period, actor)
    PayPeriodLifecycleService.new(pay_period: period, actor: actor)
  end

  def recalculate!(period, actor)
    TenantScope.with_company(period.company_id) do
      period.reload.invalidate_calculation!(reason: "Native time changed")
      period.payroll_items.each(&:calculate!)
      period.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: actor.id)
      period
    end
  end
end
