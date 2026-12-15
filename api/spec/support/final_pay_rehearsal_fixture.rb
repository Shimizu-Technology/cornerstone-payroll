# frozen_string_literal: true

# A separated hourly worker with approved native time, a calculated final
# payroll and a final pay rehearsal, for the p3.11 migration and RLS specs.
# Specs that use it also include NativeTimePayFixture.
module FinalPayRehearsalFixture
  def final_pay_rehearsal!(company, admin, name: "Ana")
    setup = native_pay_setup!(company, admin)
    employee = native_pay_employee!(company, admin, setup[:group], first_name: name, pay_rate: 20)
    approved_native_shifts!(company: company, employee: employee, admin: admin, setup: setup,
      dates: (7..11).map { |day| Date.new(2026, 12, day) })
    authorize_native_pay!(company, admin)
    TenantScope.with_company(company.id) do
      EmployeeStatusTransitionService.terminate!(employee: employee.reload, actor: admin,
        attributes: { effective_date: "2026-12-11", last_worked_on: "2026-12-11", reason_category: "involuntary" })
    end
    final = native_pay_period!(company, run_purpose: "final")
    TenantScope.with_company(company.id) do
      final.payroll_items.create!(company: company, employee: employee, employment_type: "hourly", pay_rate: 20,
        payment_delivery_method: "paper_check")
    end
    apply_native_time!(final, admin)
    calculate_native_period!(final, admin)
    TenantScope.with_company(company.id) do
      Timekeeping::FinalPayRehearsal.new(company: company, actor: admin)
        .create!(employee_id: employee.id, pay_period_id: final.id, separation_kind: "discharge").rehearsal
    end
  end
end
