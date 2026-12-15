# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payroll with the module switches off", :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, demo: demo_company, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company) }
  let(:employee) { create(:employee, company: company, pay_rate: 25, pay_frequency: "biweekly", allowances: 0) }
  let(:period) { create(:pay_period, :calculated, company: company) }

  def run_payroll
    payroll = PayPeriod.find(period.id)
    item = payroll.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 25, hours_worked: 60)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    lifecycle = PayPeriodLifecycleService.new(pay_period: payroll, actor: actor)
    lifecycle.approve!
    expect(payroll.reload).to be_approved
    lifecycle.commit!
    expect(payroll.reload).to be_committed

    packet = QuarterlyCompliancePacketBuilder.new(company, 2024, 1).generate
    final_record = PayrollFinalRecordService.new(pay_period: payroll).call
    {
      pay: item.reload.attributes.slice("gross_pay", "net_pay", "withholding_tax", "social_security_tax", "medicare_tax", "check_number"),
      company_features: CompanyFeatures.for(company.reload, on: payroll.pay_date).profile.attributes,
      liability_postings: PayrollLiabilityEntry.joins(:payroll_liability_posting)
        .where(payroll_liability_postings: { pay_period_id: payroll.id }).order(:component_key)
        .pluck(:component_key, :amount),
      final_record: final_record.slice(:journal, :ytd_reconciliation),
      form_941: Form941GuAggregator.new(company, 2024, 1, include_historical: false).generate.fetch(:lines),
      w1: packet.fetch(:w1).slice(:daily_liabilities, :monthly_liabilities, :total_guam_withholding),
      w2gu: W2GuAggregator.new(company, 2024, include_historical: false).generate.fetch(:employees),
      form_1099: Form1099NecAggregator.new(company, 2024).generate.slice(:all_contractors, :totals),
      legacy_notifications: PortalNotificationEvent.where(company: company, subject: payroll).order(:event_type, :category)
        .pluck(:event_type, :category, :recipient_status, :module_switch_id)
    }
  end

  [ false, true ].each do |demo|
    context "with demo mode #{demo}" do
      let(:demo_company) { demo }

      it "preserves calculation, approval, commit, postings, filings and notification ledger with closed history (demo=#{demo})" do
        travel_to(Time.utc(2024, 1, 20, 2)) do
          create(:tax_table)
          create(:information_return_threshold, tax_year: 2024)
          create(:non_employee_check, company: company, check_type: "contractor", payable_to: "Example Vendor",
            payment_date: Date.new(2024, 1, 10), amount: 900, printed_at: Time.current)
          period
          employee
          actor
          create(:user, :with_client_assignment, company: company, role: "client") unless demo

          baseline = nil
          with_portal_email do
            CompanyModuleSwitch.transaction(requires_new: true) do
              baseline = run_payroll
              raise ActiveRecord::Rollback
            end

            schedule = create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: Date.new(2023, 1, 1))
            cred_type = EmployeeCredentials::Manager.create_type!(
              company: company, actor: actor, attrs: { name: "Example Health Certificate" }
            )
            # Phone clock is generally available, so a real company needs the client's wording approval first.
            Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, note: "Client approved the wording",
              expected_version: Timekeeping::PolicySettings.for(company).version,
              expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
            deferred_keys = [ "hr.pto_handoff", "hr.w4_assisted_signing" ]
            deferred_keys += ModuleSwitch::DEMO_ONLY_KEYS unless demo
            activations = ModuleSwitch::KEYS.excluding(*deferred_keys).map do |key|
              checks = ModuleSwitch::CHECKS.fetch(key, {}).transform_values { "Verified fixture" }
              if key == "payroll.remittance_estimates"
                checks.merge!("pay_schedule" => schedule.id, "earlier_terms" => {})
              end
              ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: nil, checks: checks,
                session_claims: { "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
            end
            # Include historical rows for future features in the off-state comparison.
            deferred_keys.each do |key|
              activations << CompanyModuleSwitch.create!(company: company, key: key, turned_on_at: Time.current, turned_on_by: actor)
            end
            checklists = activations.find { |switch| switch.key == "hr.checklists" }
            task = HrTaskWriter.seed!(employee: employee, task_key: "onboarding_paperwork", module_switch_id: checklists.id,
              source_type: "employee_created", source_id: employee.id)
            policy, version = CompanyPolicies::Manager.create_with_initial_version!(
              company: company, actor: actor,
              policy_attrs: { title: "Example Safety Policy" },
              version_attrs: { version_label: "v1", effective_on: Date.new(2024, 1, 1), summary: "Baseline policy", master_copy_location: "Office binder" }
            )
            policy_ack_task = EmployeeHrTask.find_by!(company: company, employee: employee, task_key: "policy_ack", source_id: version.id)
            expired_cred = EmployeeCredentials::Manager.record!(
              employee: employee, actor: actor,
              attrs: { company_credential_type_id: cred_type.id, issued_on: Date.new(2023, 1, 1), expires_on: Date.new(2024, 1, 1) }
            )
            EmployeeCredentials::ReminderRunner.run_for_company!(company.id, today: Date.new(2024, 1, 20))
            expect(task).to be_open
            compliance = activations.select { |switch| HrComplianceTasks::KEYS.include?(switch.key) }
            compliance_tasks = compliance.flat_map do |switch|
              span = HrEmploymentSpan.new(employee)
              if switch.key == HrComplianceTasks::I9_KEY
                PaperI9Tracking.seed(span, switch)
                EmployeeHrTask.where(company: company, module_switch: switch).to_a
              else
                [ NewHireReportTracking.seed(span, switch) ]
              end
            end
            expect(compliance_tasks.map(&:task_key)).to match_array(%w[i9_section_1 i9_section_2 csed_new_hire_report])
            expect(compliance_tasks).to all(be_open)
            expect(policy_ack_task).to be_open
            expect(expired_cred.derived_status(as_of: Date.new(2024, 1, 20))).to eq("expired")
            expected_on_keys = ModuleSwitch::KEYS.excluding("hr.w4_assisted_signing")
            expected_on_keys -= ModuleSwitch::DEMO_ONLY_KEYS unless demo
            expect(expected_on_keys.all? { |key| ModuleSwitch.on?(company, key) }).to be(true)
            unless demo
              expect(ModuleSwitch::DEMO_ONLY_KEYS.none? { |key| ModuleSwitch.on?(company, key) }).to be(true)
            end
            expect(W4GoLiveGates.for(company).ready?(W4GoLiveGates::ASSISTED)).to be(false)
            CompanyModuleSwitch.transaction(requires_new: true) do
              expect(run_payroll).to eq(baseline)
              raise ActiveRecord::Rollback
            end

            report = compliance_tasks.find { |row| row.task_key == "csed_new_hire_report" }
            NewHireReportTracking.submit!(report, {
              first_work_day: "2024-01-03", first_compensated_on: "2024-01-02", submitted_on: "2024-01-04",
              channel: "mail", submitted_by_name: "Sample Reviewer", reference: "Sample postmark"
            }, actor, staff: true)

            activations.reverse_each do |switch|
              ModuleSwitch.turn_off!(company, switch.key, actor: actor, expected_id: switch.id, reason: "Pause rollout")
            end

            expect(CompanyModuleSwitch.where(company: company).count).to eq(ModuleSwitch::KEYS.size)
            expect(ModuleSwitch::KEYS.none? { |key| ModuleSwitch.on?(company, key) }).to be(true)
            expect(baseline.fetch(:liability_postings)).not_to be_empty
            expect(baseline.fetch(:legacy_notifications)).not_to be_empty
            expect(baseline.dig(:form_1099, :all_contractors)).not_to be_empty
            expect(task.reload).to be_open
            expect(NewHireReportSubmission.where(company: company).count).to eq(1)
            expect(EmployeeI9Record.where(company: company).count).to eq(1)
            expect(policy.reload).to be_active
            expect(expired_cred.reload).to be_active
            expect(run_payroll).to eq(baseline)
          end
        end
      end
    end
  end

  it "keeps switch logic outside the protected payroll and filing math services" do
    models = %w[pay_period payroll_item annual_tax_config filing_status_config tax_bracket]
    # PayPeriodLifecycleService and IssueCorrectivePaycheckService acquire the
    # canonical read-only ModuleSwitch.with_open_locks chain at transaction entry
    # (M4.5 p1.01) without altering financial calculation, posting, or filing math.
    services = %w[
      payroll_calculator hourly_payroll_calculator salary_payroll_calculator contractor_payroll_calculator
      guam_tax_calculator guam_tax_calculator_v2 check_generator
      payroll_liability_posting_service employee_year_fica_context
      payroll_final_record_service form_941_gu_aggregator quarterly_compliance_packet_builder
      w2_gu_aggregator form_1099_nec_aggregator
    ]
    { models: models, services: services }.each do |folder, names|
      names.each do |name|
        path = Rails.root.join("app", folder.to_s, "#{name}.rb")
        expect(path.read).not_to match(/ModuleSwitch|company_module_switches|module_switch_id/), path.to_s
      end
    end
  end
end
