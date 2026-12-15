# frozen_string_literal: true

# Multi-rate Payroll time fixtures (#1324) on top of NativeTimePayFixture:
# workers with several wage rates and shifts that carry their site and work
# category. The including spec defines company, admin, setup (from
# native_pay_setup!), site and categories (name => TimekeepingWorkCategory).
module NativeMultiRateFixture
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
        seconds = (hours.to_r * 3600).round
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

  def preview_row(period, employee)
    project_native_time!(company, admin, period).fetch("employees").find { |row| row["employee_id"] == employee.id }
  end

  def d(date) = Date.parse("2026-#{date}")

  def guam = NativeTimePayFixture::GUAM

  def nov_start = Date.new(2026, 11, 16)

  def nov_end = Date.new(2026, 11, 30)

  def period!(start_date, end_date, pay_date)
    authorize_native_pay!(company, admin, starts_on: Date.new(2026, 11, 16)) unless
      TenantScope.with_company(company.id) { NativeTimePayAuthorization.where(company_id: company.id).exists? }
    native_pay_period!(company, start_date: start_date, end_date: end_date, pay_date: pay_date)
  end

  # Applies and calculates, then returns the worker's paycheck and the preview
  # pay estimate it was applied from.
  def paid!(period, employee)
    pay = preview_row(period, employee).fetch("pay_preview")
    apply_native_time!(period, admin)
    calculate_native_period!(period, admin)
    item = TenantScope.with_company(company.id) { period.payroll_items.find_by!(employee_id: employee.id) }
    [ item, pay ]
  end

  def spanning_lines(dec_admin_last:, jan_admin_second:)
    [
      [ Date.new(2026, 12, 27), "Flight Hours", "8" ], [ Date.new(2026, 12, 28), "Flight Hours", "6" ],
      [ Date.new(2026, 12, 28), "Admin Duties", "3" ], [ Date.new(2026, 12, 29), "Flight Hours", "8" ],
      [ Date.new(2026, 12, 30), "Flight Hours", "6" ], [ Date.new(2026, 12, 30), "Admin Duties", "3" ],
      [ Date.new(2026, 12, 31), "Flight Hours", "8" ], [ Date.new(2026, 12, 31), "Admin Duties", dec_admin_last ],
      [ Date.new(2027, 1, 1), "Admin Duties", "2" ], [ Date.new(2027, 1, 2), "Admin Duties", jan_admin_second ]
    ]
  end

  # Prices a paycheck's applied buckets with the calculator's gross step
  # only: a 2027 payroll can't run a full calculation until 2027 withholding
  # is verified.
  def gross_only!(item, employee)
    calculator = HourlyPayrollCalculator.new(employee.reload, item)
    calculator.send(:calculate_gross_pay)
    calculator.send(:record_earnings_breakdown)
    item
  end
end
