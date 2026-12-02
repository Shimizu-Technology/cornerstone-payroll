# frozen_string_literal: true

require "rails_helper"

# Digital W-4 plan, section 4.4: approval and commit catch a stale W-4 for
# every W-2 employee, an exemption paid after its renewal deadline, and a
# nonresident-alien item without the hand-figured withholding.
RSpec.describe EmployeeDocumentReadiness, "W-4 approval guards" do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:employee) { create(:employee, company: company, first_name: "Sage", last_name: "Synthetic", hire_date: Date.new(2026, 1, 5)) }
  let(:period) do
    create(:pay_period, :calculated, company: company, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19))
  end
  let(:stale_message) { "Recalculate payroll after confirming or changing withholding setup for: Sage Synthetic." }

  def elect!(effective_on: Date.new(2026, 1, 5), **attributes)
    employee.employee_w4_elections.create!({ company: company, effective_on: effective_on, filing_status: "single", w4_form_version: 2026,
      w4_signed_on: effective_on, source: "staff", reason: "Synthetic W-4", created_by: actor }.merge(attributes))
  end

  def item!(w4: nil, **attributes)
    create(:payroll_item, company: company, employee: employee, pay_period: period,
      tax_rule_snapshot: w4.nil? ? {} : { "w4" => w4 }, **attributes)
  end

  def check!
    described_class.require_payroll_ready!(period)
  end

  let(:original_period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 5, 18), end_date: Date.new(2026, 5, 31),
      pay_date: Date.new(2026, 6, 5))
  end
  let(:context) { { "version" => 1, "employee" => { "filing_status" => "single", "w4_form_version" => 2026 } } }

  def original_item!(election)
    create(:payroll_item, company: company, employee: employee, pay_period: original_period, calculation_context_snapshot: context,
      tax_rule_snapshot: { "w4" => { "election_id" => election.id, "election_source" => election.source }.merge(election.engine_flags) })
  end

  # A corrective paycheck recomputed from the original's frozen context.
  def replayed_correction!(original, w4: { "election_id" => nil, "election_source" => nil })
    item!(w4: w4.merge(original.tax_rule_snapshot["w4"].slice("nonresident_alien")), correction_for_payroll_item: original,
      calculation_context_snapshot: original.calculation_context_snapshot)
  end

  # A void-and-redo recalculated under the live election.
  def redo!(original, election)
    item!(w4: { "election_id" => election.id, "election_source" => election.source }.merge(election.engine_flags),
      financial_correction_origin_item: original)
  end

  describe "stale election" do
    it "blocks an employee who is neither readiness-gated nor an intake exception when the governing election changed" do
      first = elect!
      item!(w4: { "election_id" => first.id })
      expect(employee.readiness_gate_enforced?).to be(false)
      expect(employee.intake_exception).to be_blank
      expect { check! }.not_to raise_error

      elect!(effective_on: Date.new(2026, 6, 15))
      expect { check! }.to raise_error(described_class::BlockedError, stale_message)
    end

    it "blocks a first W-4 that arrived after a default-withholding calculation" do
      item!(w4: { "election_id" => nil })
      expect { check! }.not_to raise_error

      elect!(effective_on: Date.new(2026, 6, 15))
      expect { check! }.to raise_error(described_class::BlockedError, stale_message)
    end

    it "skips items without a recorded election id, which predate W-4 snapshots" do
      elect!
      [ nil, "legacy", { "form_version" => 2020 } ].each do |w4|
        PayrollItem.where(pay_period: period).delete_all
        item!(w4: w4)
        expect { check! }.not_to raise_error
      end
    end

    it "keeps blocking an intake exception whose item recorded no election" do
      elect!
      employee.update_columns(intake_exception: { "reason" => "Synthetic exception" })
      item!

      expect { check! }.to raise_error(described_class::BlockedError, stale_message)
    end

    it "skips contractors" do
      contractor = create(:employee, :contractor, company: company)
      create(:payroll_item, company: company, employee: contractor, pay_period: period, employment_type: "contractor",
        tax_rule_snapshot: { "w4" => { "election_id" => 123 } })

      expect { check! }.not_to raise_error
    end

    it "skips a verified correction paycheck that replays the original's W-4" do
      original = original_item!(elect!)
      replayed_correction!(original)
      elect!(effective_on: Date.new(2026, 6, 15))
      allow(PayrollReadinessPolicy).to receive(:verified_correction_paycheck?).and_return(true)

      expect { check! }.not_to raise_error
    end

    it "checks a verified void-and-redo, which recalculates under the live election" do
      first = elect!
      redo!(original_item!(first), first)
      allow(PayrollReadinessPolicy).to receive(:verified_correction_paycheck?).and_return(true)
      expect { check! }.not_to raise_error

      elect!(effective_on: Date.new(2026, 6, 15))
      expect { check! }.to raise_error(described_class::BlockedError, stale_message)
    end

    it "checks a correction whose tax inputs differ from the original's" do
      original = original_item!(elect!)
      item!(w4: { "election_id" => nil, "election_source" => nil }, correction_for_payroll_item: original,
        calculation_context_snapshot: context.deep_merge("employee" => { "filing_status" => "married" }))
      elect!(effective_on: Date.new(2026, 6, 15))
      allow(PayrollReadinessPolicy).to receive(:verified_correction_paycheck?).and_return(true)

      expect { check! }.to raise_error(described_class::BlockedError, stale_message)
    end

    it "leaves runs calculated before the W-4 slice approvable when nothing changed" do
      first = elect!
      item!(w4: { "election_id" => first.id })
      fingerprinted = create(:employee, company: company)
      create(:payroll_item, company: company, employee: fingerprinted, pay_period: period, tax_rule_snapshot: { "w4" => { "election_id" => nil } })

      expect { check! }.not_to raise_error
      expect(PayrollReadinessPolicy.stale_calculation_employees_for(period)).to eq([])
    end
  end

  describe "expired exemption" do
    it "refuses a pay date after the 2026 edition's Feb 16, 2027 deadline while the exemption still governs" do
      exempt = elect!(withholding_exempt: true, exempt_tax_year: 2026)
      on_deadline = create(:pay_period, :calculated, company: company, start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14),
        pay_date: Date.new(2027, 2, 16))
      create(:payroll_item, company: company, employee: employee, pay_period: on_deadline, tax_rule_snapshot: { "w4" => { "election_id" => exempt.id } })
      after_deadline = create(:pay_period, :calculated, company: company, start_date: Date.new(2027, 2, 15), end_date: Date.new(2027, 2, 28),
        pay_date: Date.new(2027, 3, 5))
      create(:payroll_item, company: company, employee: employee, pay_period: after_deadline, tax_rule_snapshot: { "w4" => { "election_id" => exempt.id } })

      expect { described_class.require_payroll_ready!(on_deadline) }.not_to raise_error
      expect { described_class.require_payroll_ready!(after_deadline) }
        .to raise_error(described_class::BlockedError, /Exempt withholding ended after the renewal deadline for: Sage Synthetic/)
    end

    it "keys on the election governing the pay date, so a lapse row ends the block once payroll is recalculated" do
      elect!(withholding_exempt: true, exempt_tax_year: 2026)
      lapse = employee.employee_w4_elections.create!(company: company, effective_on: Date.new(2027, 2, 17), filing_status: "single",
        w4_form_version: 2026, source: "system_exempt_lapse", receipt_method: "system", reason: "Exemption lapsed")
      run = create(:pay_period, :calculated, company: company, start_date: Date.new(2027, 2, 15), end_date: Date.new(2027, 2, 28),
        pay_date: Date.new(2027, 3, 5))
      create(:payroll_item, company: company, employee: employee, pay_period: run, tax_rule_snapshot: { "w4" => { "election_id" => lapse.id } })

      expect { described_class.require_payroll_ready!(run) }.not_to raise_error
    end

    it "allows a verified replay of a pre-deadline exempt paycheck after the deadline, while still blocking a live correction" do
      exempt = elect!(withholding_exempt: true, exempt_tax_year: 2026)
      pre_deadline_original = create(:payroll_item, company: company, employee: employee, pay_period: original_period,
        calculation_context_snapshot: context.deep_merge("employee" => { "withholding_exempt" => true }),
        tax_rule_snapshot: { "w4" => { "election_id" => exempt.id, "election_source" => exempt.source, "withholding_exempt" => true } })
      after_deadline = create(:pay_period, :calculated, company: company, start_date: Date.new(2027, 2, 15), end_date: Date.new(2027, 2, 28),
        pay_date: Date.new(2027, 3, 5), run_purpose: "correction", run_purpose_source: "system_correction",
        source_pay_period_id: original_period.id, corrects_pay_period_id: original_period.id, correction_status: "correction")
      create(:payroll_item, company: company, employee: employee, pay_period: after_deadline,
        correction_for_payroll_item: pre_deadline_original,
        calculation_context_snapshot: pre_deadline_original.calculation_context_snapshot,
        tax_rule_snapshot: { "w4" => { "election_id" => nil, "election_source" => nil, "withholding_exempt" => true } })

      expect(PayrollReadinessPolicy.verified_correction_paycheck?(pay_period: after_deadline, employee: employee)).to be(true)
      expect { described_class.require_payroll_ready!(after_deadline) }.not_to raise_error

      second_original_period = create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
      second_original_item = create(:payroll_item, company: company, employee: employee, pay_period: second_original_period,
        calculation_context_snapshot: context.deep_merge("employee" => { "withholding_exempt" => true }),
        tax_rule_snapshot: { "w4" => { "election_id" => exempt.id, "election_source" => exempt.source, "withholding_exempt" => true } })
      live_correction_run = create(:pay_period, :calculated, company: company, start_date: Date.new(2027, 2, 15), end_date: Date.new(2027, 2, 28),
        pay_date: Date.new(2027, 3, 12), run_purpose: "correction", run_purpose_source: "system_correction",
        source_pay_period_id: second_original_period.id, correction_status: "correction")
      create(:payroll_item, company: company, employee: employee, pay_period: live_correction_run,
        financial_correction_origin_item: second_original_item,
        tax_rule_snapshot: { "w4" => { "election_id" => exempt.id, "election_source" => exempt.source, "withholding_exempt" => true } })

      expect(PayrollReadinessPolicy.verified_correction_paycheck?(pay_period: live_correction_run, employee: employee)).to be(true)
      expect { described_class.require_payroll_ready!(live_correction_run) }
        .to raise_error(described_class::BlockedError, /Exempt withholding ended after the renewal deadline for: Sage Synthetic/)
    end

    it "approves and commits a real IssueCorrectivePaycheckService correction across the exemption deadline" do
      edition_2025 = W4FormEdition::Edition.new(
        year: 2025,
        available_on: Date.new(2025, 1, 1),
        exempt_renewal_deadline: Date.new(2026, 2, 17),
        step3_child_amount: BigDecimal("2000"),
        page_count: 4,
        source_url: "https://www.irs.gov/pub/irs-prior/fw4--2025.pdf"
      )
      allow(W4FormEdition).to receive(:for).and_call_original
      allow(W4FormEdition).to receive(:for).with(2025).and_return(edition_2025)

      config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
      single = create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
      AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.fetch("single").fetch(:standard).each_with_index do |(min, max, rate), index|
        create(:tax_bracket, filing_status_config: single, bracket_order: index + 1, min_income: min, max_income: max, rate: rate)
      end

      company.update!(auto_create_fit_check: false)
      hourly_emp = create(:employee, company: company, first_name: "River", last_name: "Exempt",
        employment_type: "hourly", pay_rate: 30, pay_frequency: "biweekly", hire_date: Date.new(2025, 1, 6))
      hourly_emp.employee_w4_elections.create!(
        company: company, effective_on: Date.new(2025, 1, 6), filing_status: "single", w4_form_version: 2025,
        w4_signed_on: Date.new(2025, 1, 6), source: "staff", reason: "Synthetic 2025 exempt W-4", created_by: actor,
        withholding_exempt: true, exempt_tax_year: 2025
      )

      # Pre-deadline 2026 paycheck (2025 exemption expires after Feb 17, 2026) corrected in the same tax year after the deadline.
      origin = create(:pay_period, company: company, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 14),
        pay_date: Date.new(2026, 1, 16), status: "draft")
      origin_item = origin.payroll_items.build(company: company, employee: hourly_emp, employment_type: "hourly", pay_rate: 30, hours_worked: 80)
      PayrollCalculator.for(hourly_emp, origin_item).calculate
      origin_item.save!
      origin.update!(status: "calculated", calculated_at: Time.current)
      PayPeriodLifecycleService.new(pay_period: origin, actor: actor).approve!
      PayPeriodLifecycleService.new(pay_period: origin, actor: actor).commit!
      expect(origin_item.reload.withholding_tax).to eq(0)

      supplemental_period, corrective_item = IssueCorrectivePaycheckService.new(
        original_pay_period: origin,
        employee: hourly_emp,
        corrected_inputs: { hours_worked: 84 },
        pay_date: Date.new(2026, 3, 5),
        reason: "Missed 4 regular hours on Jan 2026 exempt paycheck",
        actor: actor
      ).issue!

      expect(supplemental_period.reload.status).to eq("committed")
      expect(supplemental_period.pay_date).to eq(Date.new(2026, 3, 5))
      expect(corrective_item.withholding_tax).to eq(0)
      expect(corrective_item.social_security_tax).to be_positive
    end
  end

  describe "nonresident alien" do
    it "holds the item until staff enter the hand-figured withholding, without blocking the other items' calculation" do
      nonresident = elect!(nonresident_alien: true)
      item = item!(w4: { "election_id" => nonresident.id, "nonresident_alien" => true })
      other = create(:employee, company: company)
      create(:payroll_item, company: company, employee: other, pay_period: period, tax_rule_snapshot: { "w4" => { "election_id" => nil } })

      expect { check! }.to raise_error(described_class::BlockedError,
        "Enter the income tax withholding figured by hand (nonresident alien, Pub 15-T) as the withholding override for: Sage Synthetic.")

      item.update!(withholding_tax_override: 61.25)
      expect { check! }.not_to raise_error
    end

    it "lets a verified correction paycheck replay the original's hand-figured withholding" do
      original = original_item!(elect!(nonresident_alien: true))
      original.update!(withholding_tax_override: 61.25)
      replayed_correction!(original)
      allow(PayrollReadinessPolicy).to receive(:verified_correction_paycheck?).and_return(true)

      expect { check! }.not_to raise_error
    end

    it "holds a verified void-and-redo calculated under a nonresident-alien election" do
      plain = elect!
      nonresident = elect!(effective_on: Date.new(2026, 6, 10), nonresident_alien: true)
      redo!(original_item!(plain), nonresident)
      allow(PayrollReadinessPolicy).to receive(:verified_correction_paycheck?).and_return(true)

      expect { check! }.to raise_error(described_class::BlockedError, /nonresident alien, Pub 15-T\) as the withholding override for: Sage Synthetic/)
    end

    it "clears nonresident_alien and removes the manual-override hold when replaced by a resident W-4" do
      nra = elect!(effective_on: Date.new(2026, 2, 1), nonresident_alien: true)
      item = item!(w4: { "election_id" => nra.id, "nonresident_alien" => true })
      expect { check! }.to raise_error(described_class::BlockedError, /nonresident alien, Pub 15-T/)

      replacement = EmployeeW4ElectionChangeService.new(
        employee: employee,
        attributes: {
          filing_status: "married",
          w4_form_version: 2026,
          w4_effective_on: "2026-06-15",
          w4_signed_on: "2026-06-12"
        },
        actor: actor,
        source: "client_direct",
        reason: "Employee became resident and filed Married W-4"
      ).call!
      expect(replacement).to have_attributes(filing_status: "married", nonresident_alien: false)
      expect(employee.w4_election_on(period.pay_date)).to eq(replacement)

      item.update!(tax_rule_snapshot: { "w4" => { "election_id" => replacement.id }.merge(replacement.engine_flags) })
      expect { check! }.not_to raise_error
    end
  end
end
