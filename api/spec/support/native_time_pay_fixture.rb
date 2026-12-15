# frozen_string_literal: true

# A demo company with the phone clock on, approved native shifts and a real
# calculate -> approve -> commit lifecycle, for the p2.11 Payroll time specs.
module NativeTimePayFixture
  PERIOD_START = Date.new(2026, 12, 6) # Sunday; workweeks start Sunday.
  PERIOD_END = Date.new(2026, 12, 19)  # Saturday.
  PAY_DATE = Date.new(2026, 12, 24)
  GUAM = "Pacific/Guam"

  def native_pay_company!(organization:, name: "Harbor Finch Kitchen Rehearsal", **attributes)
    create(:company, organization: organization, name: name, payroll_environment: "live", demo: true,
      subdomain_slug: "native-pay-#{SecureRandom.hex(3)}", auto_create_fit_check: false,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "native-pay" },
      **attributes)
  end

  # Phone clock, confirmed Sunday workweek and one review group the admin reviews.
  def native_pay_setup!(company, admin)
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::ShiftReview::SWITCH_KEY) ||
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin, expected_id: nil)
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: GUAM,
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek")
      group = TimekeepingReviewGroup.create!(company: company, name: "Kitchen Managers", code: "KITCHEN",
        status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: admin,
        assigned_by_user: admin, assigned_at: Time.current, status: "active")
      { activation: activation, group: group }
    end
  end

  def native_pay_employee!(company, admin, group, first_name:, last_name: "Cook", pay_rate: 20,
    assigned_at: Time.find_zone!(GUAM).local(2026, 12, 1))
    employee = TenantScope.as_system(reason: "Native pay fixture") do
      create(:employee, :hourly, company: company, department: nil, first_name: first_name, last_name: last_name,
        pay_rate: pay_rate, payment_delivery_method: "paper_check", readiness_gate_enforced: false)
    end
    TenantScope.with_company(company.id) do
      EmployeeWorkProfile.create!(company: company, employee: employee, effective_on: Date.new(2026, 1, 1),
        pay_basis: "hourly", overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current)
      subject = TimekeepingClockSubject.create!(company: company, employee: employee)
      TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: employee,
        review_group: group, version: 1, assigned_at: assigned_at,
        assigned_by_user: admin, status: "active")
    end
    employee
  end

  def native_pay_shift!(company:, employee:, activation:, work_date:, hours: 8)
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      in_at = Time.find_zone!(GUAM).local(work_date.year, work_date.month, work_date.day, 8).utc
      TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: activation, status: "completed",
        entry_source: "phone", timezone: GUAM, clocked_in_at: in_at, clocked_out_at: in_at + hours.hours,
        clock_in_work_date: work_date, clock_out_work_date: work_date,
        workweek_started_on: work_date - work_date.wday.days, paid_break_seconds: 0, unpaid_break_seconds: 0,
        worked_seconds: (hours * 3600).to_i)
    end
  end

  def approve_native_shift!(company:, shift:, admin:, group:, activation:)
    TenantScope.with_company(company.id) do
      snapshot = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
      number = TimekeepingShiftReviewDecision.where(shift_id: shift.id).maximum(:decision_number).to_i + 1
      TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject,
        employee_id: shift.clock_subject.employee_id, shift: shift, module_switch: activation, review_group: group,
        actor_user: admin, decision_number: number, target_source_revision: 0, review_status: "approved",
        overtime_authorization_status: "not_applicable", compensable_worked_seconds: shift.worked_seconds,
        reason: "Approved for Payroll time rehearsal", action_key: "native-pay-#{shift.id}-#{SecureRandom.hex(4)}",
        request_fingerprint: Digest::SHA256.hexdigest("native-pay-#{shift.id}-#{number}"), decided_at: Time.current,
        metadata: { "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint] })
    end
  end

  # Records every shift first, then approves them: an approval covers the
  # shift's workweek context, so a later shift in the same week makes it stale.
  def approved_native_shifts!(company:, employee:, admin:, setup:, dates:, hours: 8)
    shifts = dates.map do |date|
      native_pay_shift!(company: company, employee: employee, activation: setup[:activation], work_date: date, hours: hours)
    end
    shifts.each do |shift|
      approve_native_shift!(company: company, shift: shift, admin: admin, group: setup[:group], activation: setup[:activation])
    end
    shifts
  end

  def native_pay_period!(company, run_purpose: "regular", start_date: PERIOD_START, end_date: PERIOD_END, pay_date: PAY_DATE)
    TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: pay_date,
        status: "draft", run_purpose: run_purpose)
    end
  end

  def authorize_native_pay!(company, admin, starts_on: PERIOD_START, ends_on: nil)
    TenantScope.with_company(company.id) do
      Timekeeping::NativePayOwnership.new(actor: admin).authorize!(company: company,
        expected_company_name: company.name, starts_on: starts_on.iso8601, ends_on: ends_on&.iso8601,
        reason: "Rehearse Payroll time paying the demo kitchen")
    end
  end

  # Projects approved days onto the worksheet, like Refresh preview.
  def project_native_time!(company, admin, period)
    TenantScope.with_company(company.id) do
      Timekeeping::NativeHoursWorksheetPreview.new.preview(company: company, actor: admin, pay_period_id: period.id,
        persist: true, request_method: "POST", action_name: "create")
    end
  end

  def apply_native_time!(period, admin, digest: nil, key: "apply-#{SecureRandom.hex(8)}", choices: {})
    TenantScope.with_company(period.company_id) do
      digest ||= project_native_time!(period.company, admin, period).dig("manifest", "manifest_digest")
      Timekeeping::NativePayApply.new(pay_period: period.reload, actor: admin,
        hours_write: HoursSources::Write.new(actor: admin, choices: choices, operation: "native-pay-spec"))
        .apply!(idempotency_key: key, expected_manifest_digest: digest)
    end
  end

  def calculate_native_period!(period, actor)
    TenantScope.with_company(period.company_id) do
      period.reload.payroll_items.each(&:calculate!)
      period.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: actor.id)
      period
    end
  end

  def native_lifecycle(period, actor)
    PayPeriodLifecycleService.new(pay_period: period, actor: actor)
  end
end
