# frozen_string_literal: true

# A real (not demo), active company running live payroll whose Phone clock went
# through the go-live gates, for the AP-8 Final pay rehearsal switch specs.
# Specs that use it also include NativeTimePayFixture.
module FinalPayRealCompanyHelpers
  FINAL_PAY_KEY = ModuleSwitch::FINAL_PAY_REHEARSAL_KEY

  def real_final_pay_company!(organization:, name: "Sample Client", **attributes)
    create(:company, organization: organization, name: name, payroll_environment: "live", demo: false,
      subdomain_slug: "final-pay-#{SecureRandom.hex(3)}", auto_create_fit_check: false, **attributes)
  end

  def turn_real_phone_clock_on!(company, actor)
    TenantScope.with_company(company.id) do
      settings = Timekeeping::PolicySettings.for(company)
      unless settings.kiosk_wording_approved?
        Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, note: "Client approved the wording",
          expected_version: settings.version, expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      end
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: actor, expected_id: latest_switch_id(company, ModuleSwitch::PHONE_CLOCK_KEY),
        checks: ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" },
        session_claims: { "sub" => actor.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
    end
  end

  def turn_module_on!(company, actor, key = FINAL_PAY_KEY)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: latest_switch_id(company, key))
    end
  end

  # Final pay rehearsal with its parent, cutoff notices. Phone clock must be on.
  def turn_final_pay_on!(company, actor)
    cutoff_on = TenantScope.with_company(company.id) { ModuleSwitch.on?(company, ModuleSwitch::CUTOFF_CONTROLS_KEY) }
    turn_module_on!(company, actor, ModuleSwitch::CUTOFF_CONTROLS_KEY) unless cutoff_on
    turn_module_on!(company, actor)
  end

  def turn_module_off!(company, actor, key = FINAL_PAY_KEY)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: ModuleSwitch.open_activation_id(company, key), reason: "Rehearsal finished")
    end
  end

  def latest_switch_id(company, key)
    CompanyModuleSwitch.where(company_id: company.id, key: key).order(id: :desc).pick(:id)
  end

  # Separated workers with approved native time, all on one calculated final
  # payroll. The company's Phone clock must already be on, and cutoff notices
  # too for a real company (Timekeeping::NativePayOwnership).
  def separated_workers_on_final_run!(company, admin, names)
    setup = native_pay_setup!(company, admin)
    authorize_native_pay!(company, admin)
    workers = names.map do |name|
      employee = native_pay_employee!(company, admin, setup[:group], first_name: name, pay_rate: 20)
      approved_native_shifts!(company: company, employee: employee, admin: admin, setup: setup,
        dates: (7..11).map { |day| Date.new(2026, 12, day) })
      TenantScope.with_company(company.id) do
        EmployeeStatusTransitionService.terminate!(employee: employee.reload, actor: admin,
          attributes: { effective_date: "2026-12-11", last_worked_on: "2026-12-11", reason_category: "involuntary" })
      end
      employee
    end
    run = native_pay_period!(company, run_purpose: "final")
    TenantScope.with_company(company.id) do
      workers.each do |worker|
        run.payroll_items.create!(company: company, employee: worker, employment_type: "hourly", pay_rate: 20,
          payment_delivery_method: "paper_check")
      end
    end
    apply_native_time!(run, admin)
    calculate_native_period!(run, admin)
    [ workers, run.reload ]
  end

  # A rehearsal row written straight to the table, so only the database guard
  # and constraints decide. The worker and run belong to the company.
  def raw_final_pay_rehearsal_attributes(company, admin, separated_on: Date.new(2026, 12, 11))
    worker, run = TenantScope.as_system(reason: "AP-8 raw rehearsal fixture") do
      [ create(:employee, :hourly, company: company, department: nil),
        create(:pay_period, company: company, run_purpose: "final", status: "calculated") ]
    end
    now = Time.current
    { company_id: company.id, employee_id: worker.id, pay_period_id: run.id, separation_kind: "discharge", separated_on: separated_on,
      rule_key: "discharge_next_business_day", ruleset_version: "spec", citation: "22 GCA § 3201(a)", deadline_on: separated_on + 3,
      deadline_at: (separated_on + 3).in_time_zone("Pacific/Guam").end_of_day, earned_gross_cents: 80_000, calculation: {},
      calculation_digest: "a" * 64, status: "calculated", created_by_id: admin.id, created_at: now, updated_at: now }
  end
end
