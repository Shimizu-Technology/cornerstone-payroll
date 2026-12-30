# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261203220200_validate_check_reconciliation_event_inserts")

RSpec.describe "Unpaid payroll revisions and named repayments" do
  let(:company) { create(:company, auto_create_fit_check: true) }
  let(:department) { create(:department, company: company) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:employee) { create(:employee, company: company, department: department, pay_rate: 16, pay_frequency: "semimonthly", w4_form_version: 2020) }
  let(:period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 9, 1), end_date: Date.new(2026, 9, 15),
      pay_date: Date.new(2026, 10, 10), run_purpose: "adjustment", includes_base_salary: false, includes_recurring_items: false)
  end
  let(:item) { create(:payroll_item, company: company, pay_period: period, employee: employee, pay_rate: 16, hours_worked: 80.3, overtime_hours: 14) }
  let(:type) { DeductionType.create!(company: company, name: "Employee Loan", category: "post_tax", sub_category: "loan", active: true) }
  let(:loan) do
    EmployeeLoan.create!(company: company, employee: employee, name: "Employee Loan", deduction_type: type,
      original_amount: 3259.97, current_balance: 3259.97, payment_amount: 300,
        balance_as_of: period.pay_date, first_deduction_date: period.pay_date)
  end

  before do
    config = create(:annual_tax_config, tax_year: 2026, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES)
    data = AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.fetch("single")
    status = create(:filing_status_config, annual_tax_config: config, standard_deduction: data.fetch(:adjustment))
    data.fetch(:standard).each_with_index do |(minimum, maximum, rate), index|
      create(:tax_bracket, filing_status_config: status, bracket_order: index + 1, min_income: minimum, max_income: maximum, rate: rate)
    end
    EmployeeDeduction.create!(employee: employee, deduction_type: type, amount: 300, active: true)
    loan
  end

  def commit_original
    item.calculate!
    period.update!(status: "approved", approved_at: Time.current, approved_by_id: actor.id)
    PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!
    item.reload
  end

  it "applies a named loan on a special run exactly once and credits its ledger only at commit" do
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 300 } })
    item.calculate!
    expect(item).to have_attributes(gross_pay: 1620.80.to_d, withholding_tax: 103.66.to_d, net_pay: 1093.15.to_d)
    expect(item.payroll_item_deductions.map(&:employee_loan_id)).to eq([ loan.id ])
    expect(loan.reload.current_balance).to eq(3259.97.to_d)
    period.update!(status: "approved")
    PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!
    expect(loan.reload.current_balance).to eq(2959.97.to_d)
    expect(loan.loan_transactions.payments.count).to eq(1)
    expect { PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError)
    expect(loan.reload.current_balance).to eq(2959.97.to_d)
  end

  it "overrides rather than duplicates an enabled legacy default and restores that default" do
    period.update!(includes_recurring_items: true)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 250 } })
    item.calculate!
    expect(item.payroll_item_deductions.sum(&:amount)).to eq(250.to_d)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "default" } })
    item.calculate!
    expect(item.payroll_item_deductions.sum(&:amount)).to eq(300.to_d)
  end

  it "supports explicit zero, a balance cap, and insufficient available pay without changing principal during calculation" do
    period.update!(includes_recurring_items: true)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 0 } })
    item.calculate!
    expect(item.loan_payment).to eq(0)
    loan.update!(current_balance: 100)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 300 } })
    item.calculate!
    expect(item.loan_payment).to eq(100)
    item.hours_worked = 1
    item.overtime_hours = 0
    item.calculate!
    expect(item.net_pay).to eq(0)
    expect(item.loan_payment).to be < 16
    expect(loan.reload.current_balance).to eq(100)
  end

  it "rejects an anonymous amount during calculation when a named repayment is missing" do
    item.loan_deduction = 300
    expect { item.calculate! }.to raise_error(ArgumentError, /named deduction/)
    expect(loan.reload.loan_transactions.payments).to be_empty
  end

  it "rejects inactive, future, foreign, and malformed loan inputs" do
    [ nil, 300, "300", [] ].each do |bad|
      expect { NamedPayrollLoanInput.apply!(payroll_item: item, inputs: bad) }.to raise_error(ArgumentError)
    end
    expect { NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => 300 }) }.to raise_error(ArgumentError)
    expect { NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { "999999" => { mode: "override", amount: 300 } }) }.to raise_error(ArgumentError, /belong/)
    loan.update!(first_deduction_date: period.pay_date + 1.day)
    expect { NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 300 } }) }.to raise_error(ArgumentError, /not active/)
    loan.update!(first_deduction_date: period.pay_date, status: "suspended")
    expect { NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 300 } }) }.to raise_error(ArgumentError, /not active/)
  end

  it "handles a modern field schedule without a legacy deduction or configured payment amount" do
    employee.employee_deductions.destroy_all
    loan.update!(deduction_type: nil, payment_amount: nil)
    field = create(:payroll_field_definition, company: company, kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", default_amount: 300)
    EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: 300)
    period.update!(includes_recurring_items: true)
    expect(NamedPayrollLoanInput.options(period).find { |option| option[:loan_id] == loan.id }).to include(eligible: true, scheduled_amount: 300.0)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 250 } })
    item.calculate!
    expect(item.payroll_item_deductions.map(&:amount)).to eq([ 250.to_d ])
    expect(item.payroll_item_deductions.first.employee_loan_id).to eq(loan.id)
    expect(item.payroll_item_field_entries.first.amount).to eq(250.to_d)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "default" } })
    item.calculate!
    expect(item.payroll_item_deductions.map(&:amount)).to eq([ 300.to_d ])
  end

  it "allows an explicit skipped loan alongside a separate standalone deduction" do
    item.loan_deduction = 40
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 0 } })
    item.calculate!
    expect(item.loan_payment).to eq(40.to_d)
    expect(item.net_pay).to eq(1353.15.to_d)
    period.update!(status: "approved")
    PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!
    expect(loan.reload.current_balance).to eq(3259.97.to_d)
    expect(loan.loan_transactions.payments).to be_empty
  end

  [ :assignment, :definition ].each do |source|
    it "blocks a changed #{source} loan default before posting, then accepts recalculation" do
      employee.employee_deductions.destroy_all
      loan.update!(deduction_type: nil, payment_amount: nil)
      field = create(:payroll_field_definition, company: company, kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", default_amount: 300)
      assignment = EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: source == :assignment ? 300 : nil)
      period.update!(includes_recurring_items: true)
      item.calculate!
      expect(item.loan_payment).to eq(300.to_d)
      period.update!(status: "approved")
      source == :assignment ? assignment.update!(amount: 200) : field.update!(default_amount: 200)
      expect { PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit! }.to raise_error(ArgumentError, /repayment schedule changed/)
      expect(period.reload.status).to eq("approved")
      expect(loan.reload.current_balance).to eq(3259.97.to_d)
      expect(loan.loan_transactions.payments).to be_empty
      expect(period.non_employee_checks).to be_empty
      item.reload.calculate!
      expect(item.loan_payment).to eq(200.to_d)
      PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit!
      expect(loan.reload.current_balance).to eq(3059.97.to_d)
      expect(loan.loan_transactions.payments.count).to eq(1)
    end
  end

  it "requires recalculation of an older default snapshot without an authoritative ledger amount" do
    employee.employee_deductions.destroy_all
    loan.update!(deduction_type: nil, payment_amount: nil)
    field = create(:payroll_field_definition, company: company, kind: "deduction", tax_treatment: "post_tax_deduction", category: "loan", default_amount: 300)
    EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: 300)
    period.update!(includes_recurring_items: true)
    item.calculate!
    deduction = item.payroll_item_deductions.first
    deduction.update!(loan_schedule_snapshot: deduction.loan_schedule_snapshot.except("scheduled_request"))
    period.update!(status: "approved")
    expect { PayPeriodLifecycleService.new(pay_period: period, actor: actor).commit! }.to raise_error(ArgumentError, /repayment schedule changed/)
    expect(loan.reload.current_balance).to eq(3259.97.to_d)
    expect(loan.loan_transactions.payments).to be_empty
  end

  it "retires both checks and reverses accounting atomically, then reopens with fresh IDs and preserved scope" do
    commit_original
    original_check = period.non_employee_checks.first
    original_gross = item.gross_pay
    expect(original_check.amount).to eq(103.66.to_d)
    revision = PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Refresh the saved repayment", scope_attributes: { includes_recurring_items: true })
    expect(period.reload).to be_voided
    expect(item.reload).to be_voided
    expect(original_check.reload).to be_voided
    expect(item.check_events.where(event_type: "voided").count).to eq(1)
    expect(revision).to have_attributes(status: "draft", source_pay_period_id: period.id, includes_recurring_items: true, includes_base_salary: false)
    revised = revision.payroll_items.sole
    expect(revised.id).not_to eq(item.id)
    expect(revised).to have_attributes(hours_worked: 80.3.to_d, overtime_hours: 14.to_d, pay_rate: 16.to_d, check_number: nil)
    expect(EmployeeYtdTotal.find_by!(employee: employee, year: 2026).gross_pay).to eq(0)
    revised.calculate!
    expect(revised.net_pay).to eq(1093.15.to_d)
    revision.update!(status: "approved")
    PayPeriodLifecycleService.new(pay_period: revision, actor: actor).commit!
    expect(EmployeeYtdTotal.find_by!(employee: employee, year: 2026).gross_pay).to eq(original_gross)
    expect(loan.reload.current_balance).to eq(2959.97.to_d)
    expect(company.non_employee_checks.active.where(check_type: "tax_deposit").count).to eq(1)
    expect { PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Repeated correction") }.to raise_error(PayPeriodCorrectionService::CorrectionError)
    expect(loan.loan_transactions.payments.count).to eq(1)
  end

  it "skips previously voided checks while still reversing every earned payroll row" do
    commit_original
    item.void!(user: actor, reason: "Destroyed the original check")
    period.non_employee_checks.first.void!(reason: "Destroyed tax check")
    PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Reverse unissued payroll")
    expect(item.check_events.where(event_type: "voided").count).to eq(1)
    expect(EmployeeYtdTotal.find_by!(employee: employee, year: 2026).gross_pay).to eq(0)
  end

  it "rolls every retirement back if a later payment cannot be voided" do
    commit_original
    allow_any_instance_of(NonEmployeeCheck).to receive(:void!).and_raise(ArgumentError, "Concurrent payment evidence")
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Reverse unissued payroll") }.to raise_error(ArgumentError)
    expect(period.reload).not_to be_voided
    expect(item.reload).not_to be_voided
    expect(item.check_events.where(event_type: "voided")).to be_empty
    expect(EmployeeYtdTotal.find_by!(employee: employee, year: 2026).gross_pay).to eq(1620.8.to_d)
  end

  it "blocks issued employee checks, including evidence retained after an individual void" do
    commit_original
    item.check_events.create!(event_type: "delivered", check_number: item.check_number, user: actor, effective_on: period.pay_date, evidence_type: "hand_delivery", details: { attested: true })
    item.update!(voided: true, voided_at: Time.current, void_reason: "Individual void recorded")
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Unsafe reversal rejected") }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /issued/)
    expect(period.reload).not_to be_voided
  end

  it "blocks paid tax checks and recorded tax filings before any check or total changes" do
    commit_original
    check = period.non_employee_checks.sole
    check.update!(printed_at: Time.current, paid_at: Time.current, paid_by: actor, payment_date: period.pay_date)
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Unsafe reversal rejected") }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /payment/)
    expect(item.reload).not_to be_voided
    check.update!(paid_at: nil, paid_by: nil)
    Form500Filing.create!(company: company, pay_period: period, status: "filed", fields: { reference: "Paper return" })
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Unsafe reversal rejected") }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /filing/)
    expect(item.reload).not_to be_voided
  end

  it "blocks a liability payment that spans other periods" do
    commit_original
    other = create(:pay_period, :committed, company: company, pay_date: period.pay_date + 1.day)
    create(:payroll_item, pay_period: other, employee: employee, gross_pay: 100, withholding_tax: 10)
    other_posting = PayrollLiabilityPostingService.post!(pay_period: other, actor: actor)
    check = period.non_employee_checks.sole
    entry = other_posting.entries.where(authority: PayrollLiabilityPostingService::GUAM_DRT).first
    PayrollLiabilityCheckAllocation.create!(company: company, non_employee_check: check, payroll_liability_entry: entry, amount: 1)
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Unsafe reversal rejected") }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /another payroll/)
    expect(item.reload).not_to be_voided
  end

  it "blocks reopening when a later committed payroll depends on these employees" do
    commit_original
    later = create(:pay_period, :committed, company: company, pay_date: period.pay_date + 1.day)
    create(:payroll_item, pay_period: later, employee: employee, gross_pay: 100)
    expect { PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Unsafe reversal rejected") }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /later payroll/)
    expect(item.reload).not_to be_voided
  end
  it "preserves entered amounts, wage-rate hours, field overrides, and excluded employees in the revision" do
    excluded_employee = create(:employee, company: company)
    period.pay_period_excluded_employees.create!(employee: excluded_employee, reason: "Not paid in this run")
    field = create(:payroll_field_definition, company: company, kind: "deduction", tax_treatment: "post_tax_deduction")
    item.update!(salary_override: 1620.8, non_taxable_pay: 20, service_charge_wages: 30,
      custom_earnings: [ { "label" => "Entered earning", "amount" => 10 } ],
      custom_deductions: [ { "label" => "Entered deduction", "amount" => 15 } ],
      payroll_adjustments: [ { "label" => "Entered adjustment", "amount" => 25, "treatment" => "non_taxable_addition" } ],
      timekeeping_context_snapshot: { "source_reference" => "Retained timesheet" })
    item.mark_custom_earnings_overridden!
    item.mark_payroll_adjustments_overridden!
    item.save!
    entry = item.payroll_item_field_entries.create!(payroll_field_definition: field, label: field.name,
      kind: "deduction", tax_treatment: "post_tax_deduction", category: "other", amount: 12, source: "manual")
    commit_original
    revision = PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Refresh entered payroll setup")
    revised = revision.payroll_items.sole
    %w[salary_override non_taxable_pay service_charge_wages custom_earnings custom_deductions payroll_adjustments timekeeping_context_snapshot].each do |attribute|
      expect(revised.public_send(attribute)).to eq(item.public_send(attribute))
    end
    expect(revised.payroll_item_field_entries.sole.attributes.except("id", "payroll_item_id", "created_at", "updated_at"))
      .to eq(entry.reload.attributes.except("id", "payroll_item_id", "created_at", "updated_at"))
    expect(revision.pay_period_excluded_employees.pluck(:employee_id)).to eq([ excluded_employee.id ])
  end

  it "blocks cleared checks even if no delivery event has been recorded" do
    commit_original
    # Simulate legacy evidence written before the insert guard was added.
    migration = ValidateCheckReconciliationEventInserts.new
    migration.down
    item.check_reconciliation_events.create!(company: company, pay_period: period, recorded_by: actor, event_type: "cleared",
      check_number: item.check_number, effective_on: period.pay_date, amount: item.net_pay,
      evidence_type: "bank_statement", evidence_reference: "Retained bank evidence", idempotency_key: SecureRandom.uuid)
    migration.up
    expect { PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Unsafe reversal rejected") }
      .to raise_error(PayPeriodCorrectionService::InvalidStateError, /clearing evidence/)
    expect(period.reload).not_to be_voided
  end

  describe "a payroll paid by direct deposit" do
    include ActiveSupport::Testing::TimeHelpers

    let(:field) { create(:payroll_field_definition, company: company, kind: "addition", tax_treatment: "taxable_addition") }
    let(:sent_message) { /direct deposit is recorded as sent/ }

    # Noon in Guam, two days before the October 10 pay date.
    around { |example| travel_to(Time.utc(2026, 10, 8, 2)) { example.run } }

    def commit_direct_deposit
      item.update!(payment_delivery_method: "direct_deposit",
        payroll_adjustments: [ { "label" => "Bonus", "amount" => 927.91, "treatment" => "taxable_addition" } ])
      item.mark_payroll_adjustments_overridden!
      item.save!
      item.payroll_item_field_entries.create!(payroll_field_definition: field, label: field.name,
        kind: "addition", tax_treatment: "taxable_addition", category: "other", amount: 200, source: "manual")
      NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { mode: "override", amount: 300 } })
      commit_original
      expect(loan.reload.current_balance).to eq(2959.97.to_d)
      expect(item).to have_attributes(effective_payment_delivery_method: "direct_deposit", check_number: nil)
    end

    def reopen!
      PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: period, actor: actor, reason: "A bonus was wrong and nothing was sent")
    end

    def confirm_deposit!
      item.create_direct_deposit_payment_confirmation!(user: actor, settled_on: PayrollBusinessClock.today, bank_reference: "Bank batch 1")
    end

    def blockers(**options)
      PayrollRevisionPaymentPreflight.new(pay_period: period.reload, **options).call[:blockers].join(" ")
    end

    it "reopens before any deposit is sent, and the redo pays the changed bonus once" do
      commit_direct_deposit
      tax_check = period.non_employee_checks.sole
      original_net = item.net_pay

      revision = reopen!

      expect(period.reload).to be_voided
      expect(tax_check.reload).to be_voided
      expect(EmployeeYtdTotal.find_by!(employee: employee, year: 2026).gross_pay).to eq(0)
      expect(loan.reload.current_balance).to eq(3259.97.to_d)
      revised = revision.payroll_items.sole
      expect(revised).to have_attributes(payment_delivery_method: "direct_deposit", check_number: nil, hours_worked: 80.3.to_d)
      expect(revised.payroll_adjustments).to eq(item.reload.payroll_adjustments)
      expect(revised.payroll_item_field_entries.sole.amount).to eq(200)

      revised.calculate!
      expect(revised.net_pay).to eq(original_net)
      revised.update!(payroll_adjustments: [ { "label" => "Bonus", "amount" => 374.34, "treatment" => "taxable_addition" } ])
      revised.calculate!
      expect(item.gross_pay - revised.gross_pay).to eq(553.57.to_d)
      expect(revised.net_pay).to be < original_net

      revision.update!(status: "approved")
      PayPeriodLifecycleService.new(pay_period: revision, actor: actor).commit!
      expect(EmployeeYtdTotal.find_by!(employee: employee, year: 2026).gross_pay).to eq(revised.reload.gross_pay)
      expect(loan.reload.current_balance).to eq(2959.97.to_d)
      expect(company.non_employee_checks.active.where(check_type: "tax_deposit").sole.amount).to be < tax_check.amount
    end

    it "still works on the pay date and stops the day after" do
      commit_direct_deposit
      travel_to(Time.utc(2026, 10, 10, 13, 59))
      expect(blockers).to be_empty
      travel_to(Time.utc(2026, 10, 10, 14))
      expect(blockers).to match(/pay date has passed/)
      expect { reopen! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /pay date has passed/)
      expect(period.reload).not_to be_voided
    end

    it "doesn't question a payroll that was already voided, once its pay date passes" do
      commit_direct_deposit
      reopen!
      travel_to(Time.utc(2026, 10, 20))
      expect(PayrollRevisionPaymentPreflight.new(pay_period: period.reload).call[:blockers]).to eq([ "Only a committed, active payroll can be reversed" ])
    end

    it "uses the earliest pay date the payroll ever had, even when a correction is repeated" do
      commit_direct_deposit
      period.non_employee_checks.sole.void!(reason: "The pay date is changing")
      travel_to(Time.utc(2026, 10, 9, 2))
      [ 12, 10 ].each { |day| correct_pay_date(day) }
      expect(blockers).to be_empty
      travel_to(Time.utc(2026, 10, 11, 2))
      correct_pay_date(12)
      expect(blockers).to match(/pay date has passed/)
      expect { reopen! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /pay date has passed/)
    end

    def correct_pay_date(day)
      PayPeriodPayDateCorrectionService.call(pay_period: period.reload, new_pay_date: Date.new(2026, 10, day), reason: "Typed wrong", actor: actor)
    end

    it "keeps the original payment method however the profile changes, until staff change it on the redo" do
      commit_direct_deposit
      employee.update!(payment_delivery_method: "direct_deposit", readiness_gate_enforced: true)
      revision = reopen!
      revised = revision.payroll_items.sole
      employee.update!(payment_delivery_method: "paper_check")
      revised.reload.calculate!
      expect(revised.payment_delivery_method).to eq("direct_deposit")
      employee.update!(payment_delivery_method: "direct_deposit")
      revised.reload.calculate!
      employee.update!(payment_delivery_method: "paper_check")
      revised.reload.calculate!
      expect(revised.reload).to have_attributes(payment_delivery_method: "direct_deposit", check_number: nil)

      revision.update!(status: "calculated")
      PayrollPaymentMethodService.new(payroll_item: revised, method: "paper_check", actor: actor, reason: "Asked for a check").call
      revised.reload.calculate!
      expect(revised.payment_delivery_method).to eq("paper_check")
      employee.update!(payment_delivery_method: "direct_deposit")
      revised.reload.calculate!
      expect(revised.reload.payment_delivery_method).to eq("paper_check")
    end

    def switch_to_paper!
      PayrollPaymentMethodService.new(payroll_item: item.reload, method: "paper_check", actor: actor,
        reason: "The deposit bounced; pay by check", confirm_not_paid: true).call
    end

    let(:switched_late) { /was a direct deposit until it was changed to a paper check after the pay date had passed/ }

    def void_attempt!
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: period, actor: actor, reason: "Unsafe reversal rejected")
    end

    it "can't be undone after payday by switching the deposit to a paper check first" do
      commit_direct_deposit
      travel_to(Time.utc(2026, 10, 11, 2))
      expect(blockers).to match(/pay date has passed/)
      switch_to_paper!
      expect(item.reload).to have_attributes(payment_delivery_method: "paper_check", check_number: be_present)
      expect(blockers).to match(switched_late)
      expect { reopen! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, switched_late)
      expect { void_attempt! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, switched_late)
      expect(period.reload).not_to be_voided
    end

    it "still reopens a deposit switched to paper by the pay date, before or after payday, while its check isn't issued" do
      commit_direct_deposit
      travel_to(Time.utc(2026, 10, 10, 13, 59))
      switch_to_paper!
      expect(blockers).to be_empty
      travel_to(Time.utc(2026, 10, 11, 2))
      expect(blockers).to be_empty
      revision = reopen!
      expect(period.reload).to be_voided
      expect(revision.payroll_items.sole.payment_delivery_method).to eq("paper_check")
    end

    it "still stops an early switch once its paper check is issued" do
      commit_direct_deposit
      switch_to_paper!
      item.reload.check_events.create!(user: actor, event_type: "delivered", check_number: item.check_number,
        effective_on: PayrollBusinessClock.today, evidence_type: "hand_delivery")
      travel_to(Time.utc(2026, 10, 11, 2))
      expect(blockers).to match(/has issued or clearing evidence/)
      expect(blockers).not_to match(switched_late)
    end

    # Older switches marked nothing on the check; the audit entry the service
    # has always written with the switch (from, to, committed) dates it.
    def older_switch!
      item.update!(payment_delivery_method: "paper_check", check_number: company.next_check_number!)
      item.check_events.create!(user: actor, event_type: "assigned", check_number: item.check_number,
        reason: "Assigned after unissued direct deposit was changed to paper check: Older switch")
      AuditLog.record!(user: actor, company_id: company.id, action: "payroll_item#payment_delivery_method_changed",
        record_type: "PayrollItem", record_id: item.id,
        metadata: { pay_period_id: period.id, from: "direct_deposit", to: "paper_check", committed: true, reason: "Older switch" })
    end

    it "dates an older switch to paper by its audit entry" do
      commit_direct_deposit
      travel_to(Time.utc(2026, 10, 11, 2))
      older_switch!
      expect(item.check_events.where("details ->> 'payment_delivery_change' = 'true'")).to be_empty
      expect(blockers).to match(switched_late)
    end

    it "allows an older switch made by the pay date, and ignores a switch that was never committed" do
      commit_direct_deposit
      older_switch!
      AuditLog.record!(user: actor, company_id: company.id, action: "payroll_item#payment_delivery_method_changed",
        record_type: "PayrollItem", record_id: item.id, metadata: { from: "direct_deposit", to: "paper_check", committed: false })
      travel_to(Time.utc(2026, 10, 11, 2))
      expect(blockers).to be_empty
    end

    it "leaves out a paycheck that was already financially reversed" do
      commit_direct_deposit
      travel_to(Time.utc(2026, 10, 11, 2))
      expect(blockers).to match(/pay date has passed/)
      item.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: actor.id, payroll_reversal_reason: "Reversed earlier")
      expect(blockers).not_to match(/pay date has passed/)
    end

    # The switch and the void both lock this paycheck's row, so one always
    # sees the other's finished result. Pin both orders.
    it "refuses a void that a late switch to paper lands just before" do
      commit_direct_deposit
      travel_to(Time.utc(2026, 10, 11, 2))
      switched = false
      allow(PayrollRevisionPaymentPreflight).to receive(:new).and_wrap_original do |original, **options|
        if options[:lock] && !switched
          switched = true
          switch_to_paper!
        end
        original.call(**options)
      end
      expect { void_attempt! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, switched_late)
      expect(period.reload).not_to be_voided
    end

    it "refuses a void that a late switch to paper follows" do
      commit_direct_deposit
      travel_to(Time.utc(2026, 10, 11, 2))
      expect { void_attempt! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /pay date has passed/)
      switch_to_paper!
      expect { void_attempt! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, switched_late)
      expect(period.reload).not_to be_voided
    end

    it "keeps a legacy paper check that never recorded its method" do
      commit_original
      item.update_columns(payment_delivery_method: nil)
      employee.update!(payment_delivery_method: "direct_deposit", readiness_gate_enforced: true)
      revised = reopen!.payroll_items.sole
      revised.sync_payment_delivery_method_for_calculation!
      expect(revised.payment_delivery_method).to eq("paper_check")
    end

    it "stops reopening and voiding once a deposit is recorded as sent" do
      commit_direct_deposit
      confirm_deposit!
      expect(blockers).to match(sent_message)
      expect { reopen! }.to raise_error(PayPeriodCorrectionService::InvalidStateError, sent_message)
      expect {
        PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
          pay_period: period, actor: actor, reason: "Unsafe reversal rejected")
      }.to raise_error(PayPeriodCorrectionService::InvalidStateError, sent_message)
      expect(period.reload).not_to be_voided
      expect(EmployeeYtdTotal.find_by!(employee: employee, year: 2026).gross_pay).to eq(item.gross_pay)
    end

    it "keeps one paycheck, and hours linked to a time source, blocked" do
      commit_direct_deposit
      expect(blockers(payroll_item: item)).to match(/direct-deposit reversal is not supported/)
      allow(TimeTracking::FinancialCorrectionService).to receive(:links_for).and_return([ double("link") ])
      expect(blockers).to match(/direct-deposit reversal is not supported/)
    end
  end

  it "blocks submitted quarter or annual filings" do
    commit_original
    PayrollFilingRecord.create!(company: company, filing_type: "w1", tax_year: 2026, quarter: 4,
      status: "submitted", submitted_at: Time.current, confirmation_number: "Filed return", source_fingerprint: "a" * 64)
    expect(PayrollRevisionPaymentPreflight.new(pay_period: period).call[:blockers].join).to include("filing evidence")
  end

  it "blocks automatic reopening of finalized AIRE source imports without changing their records" do
    commit_original
    source = create(:time_tracking_source, company: company, source_type: "aire_services")
    create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source, status: "applied")
    expect { PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: period, actor: actor, reason: "Review source revision first") }
      .to raise_error(PayPeriodCorrectionService::InvalidStateError, /source processing evidence/)
    expect(period.reload).not_to be_voided
    expect(item.reload).not_to be_voided
  end
end
