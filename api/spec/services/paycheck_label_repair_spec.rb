# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe PaycheckLabelRepair, :check_write_guard do
  include EnforcedRlsHelpers

  let(:connection) { ApplicationRecord.connection }
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 10, 5),
      end_date: Date.new(2026, 10, 18), pay_date: Date.new(2026, 10, 23))
  end
  let(:repair) { "employee_wages" }
  let(:employee) { create(:employee, company: company) }
  let(:audit) { AuditLog.where(action: described_class::ACTION, record_id: item.id) }
  let(:extras) { {} }
  let(:amounts) do
    { gross_pay: 1000, net_pay: 883.50, withholding_tax: 40, social_security_tax: 62, medicare_tax: 14.50,
      employer_social_security_tax: 62, employer_medicare_tax: 14.50, total_deductions: 116.50 }
  end
  let!(:item) do
    create(:payroll_item, company: company, employee: employee, pay_period: period, employment_type: "contractor",
      check_number: "104", payment_delivery_method: "paper_check", check_printed_at: Time.current, check_print_count: 1, **amounts)
  end

  before do
    create(:information_return_threshold, tax_year: 2026, threshold_amount: 2_000)
    config = create(:annual_tax_config, tax_year: 2026, ss_wage_base: 184_500)
    create(:filing_status_config, annual_tax_config: config)
    item.payroll_item_earnings.create!(category: "regular", label: "Regular", amount: amounts.fetch(:gross_pay))
  end

  def run_repair(changes = {})
    described_class.new(**{
      company_id: company.id, payroll_item_id: item.id, employee_id: employee.id, actor_id: actor.id, repair: repair,
      reason: "Synthetic label repair", expected: described_class::EXPECTED_FIELDS.index_with { |field| item[field].to_d.to_s("F") }
    }.merge(extras).merge(changes)).call
  end

  def stub_text
    pdf = PayStubGenerator.new(item.reload).generate
    PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join(" ").squish
  end

  def unchanged_payment
    before = item.reload.attributes.slice(*described_class::PAYMENT_FIELDS)
    yield
    expect(item.reload.attributes.slice(*described_class::PAYMENT_FIELDS)).to eq(before)
  end

  shared_examples "a guarded repair" do
    it "previews the same figures as apply without saving anything" do
      before = item.reload.attributes
      earnings = item.payroll_item_earnings.pluck(:id, :category, :label, :amount)
      fields = item.payroll_item_field_entries.pluck(:id, :tax_treatment, :active, :amount)
      preview = run_repair
      expect(preview.status).to eq(:dry_run)
      expect(item.reload.attributes).to eq(before)
      expect(item.payroll_item_earnings.pluck(:id, :category, :label, :amount)).to eq(earnings)
      expect(item.payroll_item_field_entries.pluck(:id, :tax_treatment, :active, :amount)).to eq(fields)
      expect(audit).to be_empty
      applied = run_repair(apply: true)
      expect(applied.before).to eq(preview.before)
      expect(applied.after).to eq(preview.after)
      expect(audit.sole.metadata).to include("reason" => "Synthetic label repair")
    end

    it "does nothing on an exact repeat and refuses stale expectations" do
      expected = described_class::EXPECTED_FIELDS.index_with { |field| item[field].to_d.to_s("F") }
      run_repair(apply: true, expected: expected)
      expect { expect(run_repair(apply: true, expected: expected).status).to eq(:already_applied) }
        .not_to change { item.reload.attributes }
      expect(audit.count).to eq(1)
      expect { run_repair(apply: true, expected: expected.merge("net_pay" => "0")) }
        .to raise_error(described_class::Error, /already has a repair/)
    end

    %w[gross_pay net_pay withholding_tax additional_withholding social_security_tax medicare_tax
      additional_medicare_tax employer_social_security_tax employer_medicare_tax].each do |field|
      it "refuses a mismatch in #{field}" do
        expected = described_class::EXPECTED_FIELDS.index_with { |name| item[name].to_d.to_s("F") }
        expect { run_repair(expected: expected.merge(field => "99.99"), apply: true) }
          .to raise_error(described_class::Error, /differs from the expected amount/)
        expect(audit).to be_empty
      end
    end

    it "refuses a voided paycheck" do
      item.update_columns(voided: true)
      expect { run_repair }.to raise_error(described_class::Error, /voided/)
    end

    it "refuses an open payroll" do
      period.update_columns(status: "calculated")
      expect { run_repair }.to raise_error(described_class::Error, /still open/)
    end

    it "refuses a paycheck with a correction" do
      later = create(:pay_period, :committed, company: company, pay_date: period.pay_date + 2.weeks)
      successor = create(:payroll_item, company: company, employee: employee, pay_period: later)
      successor.update_columns(correction_for_payroll_item_id: item.id)
      expect { run_repair }.to raise_error(described_class::Error, /has a correction/)
    end

    { "w2_gu_w3_ss" => "W-2GU / W-3SS", "form_1099_nec" => "1099-NEC / 1096" }.each do |type, name|
      it "always refuses a recorded #{type} filing" do
        PayrollFilingRecord.create!(company: company, filing_type: type,
          tax_year: 2026, status: "submitted", submitted_at: Time.current, confirmation_number: "SYNTHETIC",
          source_fingerprint: "a" * 64)
        expect { run_repair(filed_quarter_ack: "941 2026 Q4", apply: true) }
          .to raise_error(described_class::Error, /Recorded annual filing.*#{Regexp.escape(name)}.*2026/)
      end
    end

    { "federal_941" => "941", "swica" => "SWICA", "w1" => "W-1", "form_500_payment" => "Form 500" }.each do |type, name|
      it "asks for an explicit acknowledgement naming the recorded #{type} filing" do
        PayrollFilingRecord.create!(company: company, filing_type: type, quarter: 4,
          tax_year: 2026, status: "submitted", submitted_at: Time.current, confirmation_number: "SYNTHETIC",
          source_fingerprint: "a" * 64)
        expect { run_repair }.to raise_error(described_class::Error, /FILED_QUARTER_ACK='#{name} 2026 Q4'/)
      end
    end

    it "requires exactly all recorded quarterly filings and audits the acknowledgement" do
      %w[federal_941 swica].each do |type|
        PayrollFilingRecord.create!(company: company, filing_type: type, quarter: 4, tax_year: 2026,
          status: "submitted", submitted_at: Time.current, confirmation_number: "SYNTHETIC", source_fingerprint: "a" * 64)
      end
      message = /FILED_QUARTER_ACK='941 2026 Q4, SWICA 2026 Q4'/
      [ "941 2026 Q4", "941 2026 Q3, SWICA 2026 Q4", "941 2026 Q4, SWICA 2026 Q4, W-1 2026 Q4" ].each do |ack|
        expect { run_repair(filed_quarter_ack: ack, apply: true) }.to raise_error(described_class::Error, message)
      end
      expect(audit).to be_empty
      acknowledgement = "SWICA 2026 Q4, 941 2026 Q4"
      expect(run_repair(filed_quarter_ack: acknowledgement).notices).to include(/#{acknowledgement}/)
      expect(audit).to be_empty
      expect(run_repair(filed_quarter_ack: acknowledgement, apply: true).status).to eq(:applied)
      expect(audit.sole.metadata).to include("filed_quarter_ack" => acknowledgement, "employee_id" => employee.id)
    end

    it "refuses a filing recorded on the older quarterly checklist" do
      packet = QuarterlyCompliancePacket.create!(company: company, year: 2026, quarter: 4)
      packet.quarterly_compliance_tasks.create!(task_type: "swica", filed_at: Time.current)
      expect { run_repair }.to raise_error(described_class::Error, /FILED_QUARTER_ACK='SWICA 2026 Q4'/)
    end

    it "recognizes a recorded Form 500 payment on this payday" do
      Form500Filing.create!(company: company, pay_period: period, status: "paid", fields: { "synthetic" => true })
      expect { run_repair }.to raise_error(described_class::Error, /FILED_QUARTER_ACK='Form 500 2026 Q4'/)
    end

    it "refuses a different worker in the same company" do
      other_employee = create(:employee, company: company)
      expect { run_repair(employee_id: other_employee.id, apply: true) }.to raise_error(described_class::Error, /different worker/)
      expect(audit).to be_empty
    end

    it "lists only open payrolls that include the worker and leaves them untouched" do
      open_period = create(:pay_period, company: company, pay_date: period.pay_date + 2.weeks)
      unrelated = create(:pay_period, company: company, pay_date: period.pay_date + 4.weeks)
      open_item = create(:payroll_item, company: company, employee: employee, pay_period: open_period)
      expect { run_repair }.not_to change { open_item.reload.attributes }
      notices = run_repair.notices.join
      expect(notices).to include("Recalculate these before finishing them: #{open_period.pay_date} (payroll #{open_period.id}, draft)")
      expect(notices).not_to include("payroll #{unrelated.id},")
    end

    it "refuses another company's paycheck and an actor without payroll access" do
      other = create(:user)
      expect { run_repair(company_id: other.company_id) }.to raise_error(described_class::Error, /could not be found/)
      [ other.id, create(:user, company: company, role: "employee").id,
        create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "viewer").id ].each do |actor_id|
        expect { run_repair(actor_id: actor_id) }.to raise_error(described_class::Error, /active payroll staff user/)
      end
    end

    it "rolls back the repair when the saved net would not foot" do
      allow_any_instance_of(PayrollItem).to receive(:total_deductions).and_return(5.to_d)
      before = item.reload.attributes
      expect { run_repair(apply: true) }.to raise_error(described_class::Error, /does not add up/)
      expect(item.reload.attributes).to eq(before)
      expect(audit).to be_empty
    end
  end

  context "when employee wages were marked as contractor pay" do
    include_examples "a guarded repair"

    it "warns about annual forms filed outside the app when repairing a past year" do
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2027, 1, 10))
      [ run_repair, run_repair(apply: true) ].each do |result|
        expect(result.notices).to include("W-2s or 1099s for 2026 may already have been filed outside the app.")
      end
    end

    it "applies under the runtime role in company scope" do
      actor
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      enforce_as_runtime_role!
      expect(run_repair(apply: true).status).to eq(:applied)
      TenantScope.with_company(company.id) do
        expect(item.reload.employment_type).to eq("hourly")
        expect(audit.count).to eq(1)
      end
    end

    it "warns after the 941 due date and includes the before and after amendment figures" do
      due_date = QuarterlyFilingDeadline.weekday(QuarterlyFilingDeadline.nominal(2026, 4))
      allow(PayrollBusinessClock).to receive(:today).and_return(due_date)
      expect(run_repair.notices).to eq([ "W-2s or 1099s for 2026 may already have been filed outside the app." ])
      allow(PayrollBusinessClock).to receive(:today).and_return(due_date + 1.day)

      preview = run_repair
      applied = run_repair(apply: true)
      [ preview, applied ].each do |result|
        expect(result.notices).to include(/2026 Q4.*may already have been filed outside the app/,
          /941 lines 5a and 5c wages and tax, SWICA wages and withholding, and Form 500 and W-1 withholding/)
        expect(result.before.fetch("941 Q4")).to include(line5a_ss_wages: 0, line5a_ss_combined_tax: 0,
          line5c_medicare_wages: 0, line5c_medicare_combined_tax: 0)
        expect(result.after.fetch("941 Q4")).to include(line5a_ss_wages: 1000, line5a_ss_combined_tax: 124,
          line5c_medicare_wages: 1000, line5c_medicare_combined_tax: 29)
        expect(result.before.fetch("SWICA Q4")).to include(total_wages: 0, total_tax_withheld: 0)
        expect(result.after.fetch("SWICA Q4")).to include(total_wages: 1000, total_tax_withheld: 40)
        [ "Form 500 Q4", "W-1 Q4" ].each do |form|
          expect(result.before.fetch(form)).to eq(withholding: 0)
          expect(result.after.fetch(form)).to eq(withholding: 40)
        end
      end
    end

    it "moves the amounts to employee reports without changing the check or paid liability" do
      posting = PayrollLiabilityPosting.create!(company: company, pay_period: period, posting_type: "commit",
        liability_date: period.pay_date, posted_at: Time.current, idempotency_key: "label-repair-test")
      entry = posting.entries.create!(company: company, payroll_item: item, component_key: "social_security_employee",
        category: "social_security_employee", authority: "IRS", amount: 62)
      check = create(:non_employee_check, company: company, check_type: "tax_deposit", amount: 62,
        payment_method: "eftps", confirmation_number: "SYNTHETIC", paid_at: Time.current, paid_by: actor)
      allocation = PayrollLiabilityCheckAllocation.create!(company: company, payroll_liability_entry: entry,
        non_employee_check: check, amount: 62)
      liability = [ entry.attributes, check.attributes, allocation.attributes ]
      result = nil
      unchanged_payment { result = run_repair(apply: true) }
      expect([ entry.reload.attributes, check.reload.attributes, allocation.reload.attributes ]).to eq(liability)
      expect(result.before["1099"]).to include(total_compensation: 1000)
      expect(result.after["1099"]).to be_empty
      expect(result.after["W-2"]).to include(box1_wages_tips_other_comp: 1000, box2_federal_income_tax_withheld: 40,
        box3_social_security_wages: 1000, box4_social_security_tax_withheld: 62, box5_medicare_wages_tips: 1000, box6_medicare_tax_withheld: 14.50)
      expect(result.after["941 Q4"]).to include(line5a_ss_wages: 1000, line5c_medicare_wages: 1000)
      expect(result.after["SWICA Q4"]).to include(total_wages: 1000, total_tax_withheld: 40)
      expect(item.attributes).to include("employment_type" => "hourly", "fit_taxable_wages" => 1000,
        "social_security_taxable_wages" => 1000, "medicare_taxable_wages" => 1000)
      expect(stub_text).to include("$1,000.00", "$883.50", "$62.00", "$14.50")
    end

    %i[social_security_tax medicare_tax employer_social_security_tax employer_medicare_tax].each do |field|
      it "refuses employee wages when #{field} is wrong for the gross" do
        item.update_columns(field => 1)
        expect { run_repair }.to raise_error(described_class::Error, /do not match the employee rates/)
      end
    end
  end

  context "when contract pay was marked as non-taxable" do
    let(:employee) { create(:employee, :contractor, company: company, contractor_pay_type: "hourly") }
    let(:repair) { "contractor_pay" }
    let(:label) { "Uncategorized addition" }
    let(:extras) { { line_label: label, line_amount: "75" } }
    let(:amounts) { { gross_pay: 1000, net_pay: 1075, total_deductions: 0 } }

    before do
      item.update!(total_additions: 75, payroll_adjustments: [
        { "label" => label, "amount" => 75, "treatment" => "non_taxable_addition" }
      ])
      item.payroll_item_earnings.create!(category: "non_taxable", label: label, amount: 75)
    end

    include_examples "a guarded repair"

    it "warns only about prepared, unprinted checks whose records change and keeps their cancellation protection" do
      item.update_columns(check_printed_at: nil, check_print_count: 0, updated_at: 1.day.ago)
      item.mark_package_prepared!(user: actor)
      changed, stable, printed = [ 1, 2, 3 ].map do |offset|
        later = create(:pay_period, :committed, company: company, pay_date: period.pay_date + offset.weeks)
        check = create(:payroll_item, company: company, employee: employee, pay_period: later, employment_type: "contractor",
          check_number: "20#{offset}", payment_delivery_method: "paper_check", gross_pay: 200, net_pay: 200,
          ytd_gross: (offset == 2 ? 1075 : 1000) + offset * 200, ytd_net: 1075 + offset * 200,
          ytd_withholding_tax: 0, ytd_social_security_tax: 0, ytd_medicare_tax: 0, ytd_retirement: 0, ytd_roth_retirement: 0,
          check_printed_at: (Time.current if offset == 3), check_print_count: offset == 3 ? 1 : 0)
        if offset != 3
          # The package alone protects this check, even without a prepared event.
          check.update_columns(check_prepared_at: Time.current, check_prepared_source_updated_at: check.updated_at)
        end
        check
      end
      changed.pay_period.check_print_runs.create!(company: company, created_by: actor, status: "prepared",
        check_stock_type: company.check_stock_type, storage_key: "synthetic-prepared-package", filename: "checks.pdf",
        sha256: "a" * 64, starting_slot: 1, selected_count: 1, byte_size: 1, generated_at: Time.current,
        manifest: [ { "source_type" => "payroll_item", "source_id" => changed.id, "check_number" => changed.check_number } ])
      preview = run_repair
      expect([ item, changed, stable, printed ].map { |check| check.reload.check_prepared? }).to all(be(true))
      applied = run_repair(apply: true)
      expect(applied.notices).to eq(preview.notices)
      notices = applied.notices.join("\n")
      expect(notices).to include("These checks will show as not prepared because their pay stub's year-to-date changes.",
        "If they were already handed out, mark them printed first. Otherwise make a new check package.",
        "#{period.pay_date} (payroll #{period.id}, check #{item.check_number})",
        "#{changed.pay_period.pay_date} (payroll #{changed.pay_period_id}, check #{changed.check_number})")
      expect(notices).not_to include("check #{stable.check_number}", "check #{printed.check_number}")

      [ item, changed ].each do |check|
        expect(check.reload.check_prepared?).to eq(false)
        expect(PayrollPaymentMethodEligibility.new(check).call).to include(
          target_method: "direct_deposit", mode: "retire_check", requires_check_cancellation: true)
      end
      expect(stable.reload.check_prepared?).to eq(true)
      expect(printed.reload.check_printed_at).to be_present
      expect(printed.ytd_gross).to eq(1675)
    end

    it "updates only the existing gross totals so a normal payroll void restores their prior balances" do
      employee_total = EmployeeYtdTotal.create!(employee: employee, year: 2026, gross_pay: 200, net_pay: 150, withholding_tax: 20)
      company_total = CompanyYtdTotal.create!(company: company, year: 2026, gross_pay: 550, net_pay: 450, withholding_tax: 30)
      previous_totals = [ employee_total, company_total ].map { |total| total.attributes.except("updated_at") }
      [ employee_total, company_total ].each { |total| total.add_payroll_item!(item) }
      department_total = DepartmentYtdTotal.create!(department: employee.department, year: 2026, gross_pay: 300)
      before_repair = [ employee_total, company_total, department_total ].map { |total| total.reload.gross_pay }
      run_repair
      expect([ employee_total, company_total, department_total ].map { |total| total.reload.gross_pay }).to eq(before_repair)
      run_repair(apply: true)
      repaired_gross = [ employee_total, company_total, department_total ].map { |total| total.reload.gross_pay }

      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: period, actor: actor, reason: "Synthetic payroll void")
      expect(period.reload).to be_voided
      expect([ employee_total, company_total ].map { |total| total.reload.attributes.except("updated_at") }).to eq(previous_totals)
      expect(repaired_gross).to eq([ 1275, 1625, 300 ])
    end

    it "applies under the runtime role in company scope" do
      actor
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      enforce_as_runtime_role!
      expect(run_repair(apply: true).status).to eq(:applied)
      TenantScope.with_company(company.id) do
        expect(item.reload.gross_pay).to eq(1075)
        expect(item.payroll_item_earnings.find_by!(category: "other").amount).to eq(75)
        expect(audit.count).to eq(1)
        expect(EmployeeYtdTotal.exists?(employee_id: employee.id, year: 2026)).to eq(false)
        expect(CompanyYtdTotal.exists?(company_id: company.id, year: 2026)).to eq(false)
      end
    end

    context "on the repaired and following pay stubs" do
      let(:next_item) do
        next_period = create(:pay_period, :committed, company: company, start_date: period.start_date + 2.weeks,
          end_date: period.end_date + 2.weeks, pay_date: period.pay_date + 2.weeks)
        create(:payroll_item, company: company, employee: employee, pay_period: next_period,
          employment_type: "contractor", gross_pay: 200, net_pay: 200, ytd_gross: 1200).tap do |check|
          check.payroll_item_earnings.create!(category: "regular", label: "Regular", amount: 200)
        end
      end

      before do
        next_item
        run_repair(apply: true)
      end

      def earnings_section(check)
        pdf = PayStubGenerator.new(check.reload).generate
        PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")
          .split(/^\s*EARNINGS\s*$/).last.split("GROSS PAY").first
      end

      { item: "repaired", next_item: "following" }.each do |fixture, description|
        it "prints the repaired line exactly once on the #{description} stub" do
          expect(earnings_section(public_send(fixture)).scan("Pay for earlier work").size).to eq(1)
        end

        it "prints earnings that foot to current and YTD gross on the #{description} stub" do
          check = public_send(fixture)
          cells = earnings_section(check).lines.filter_map do |line|
            amounts = line.scan(/\$[\d,]+\.\d{2}|—/)
            amounts.last(2).map { |value| value.delete("$,").to_d } if amounts.any? { |value| value.start_with?("$") }
          end
          expect(cells.transpose.map(&:sum)).to eq([ check.gross_pay, check.ytd_gross ])
        end

        it "preserves attributable rows on the #{description} stub" do
          expect(PayrollEarningsYtdBreakdown.new(public_send(fixture).reload).attributable_rows).to be_present
        end
      end
    end

    it "raises 1099 compensation and the worker's yearly gross by the named line" do
      later = create(:pay_period, :committed, company: company, start_date: period.start_date + 2.weeks,
        end_date: period.end_date + 2.weeks, pay_date: period.pay_date + 2.weeks)
      later_item = create(:payroll_item, company: company, employee: employee, pay_period: later,
        employment_type: "contractor", gross_pay: 200, net_pay: 200, ytd_gross: 1200)

      result = nil
      unchanged_payment { result = run_repair(apply: true) }
      expect(result.before["1099"]).to include(total_compensation: 1200)
      expect(result.after["1099"]).to include(total_compensation: 1275)
      expect(result.after["Worker's year"]).to include(gross_pay: 1275, net_pay: 1275)
      expect(result.after.values_at("W-2", "941 Q4", "SWICA Q4")).to eq(result.before.values_at("W-2", "941 Q4", "SWICA Q4"))
      expect(item.ytd_gross).to eq(1075)
      expect(later_item.reload.ytd_gross).to eq(1275)
      expect(item.non_taxable_payroll_adjustments_total).to eq(0)
      expect(item.taxable_payroll_adjustments_total).to eq(75)
      expect(item.payroll_adjustments_overridden?).to eq(true)
      expect(stub_text).to include("Pay for earlier work", "$75.00", "$1,075.00")
      expect(stub_text).not_to include("NON-TAXABLE ADDITIONS")
    end

    it "clears a field entry and replaces it with taxable pay" do
      item.update!(payroll_adjustments: [])
      field = item.payroll_item_field_entries.create!(label: label, kind: "addition", category: "other",
        tax_treatment: "non_taxable_addition", amount: 75, source: "manual", active: true)
      run_repair(apply: true)
      expect(field.reload).not_to be_active
      expect(item.reload.custom_earnings.sole).to include("amount" => 75)
    end

    it "clears the legacy non-taxable amount when that is the named line" do
      item.update!(payroll_adjustments: [], non_taxable_pay: 75)
      item.payroll_item_earnings.find_by!(category: "non_taxable").update!(label: "Non-Taxable Pay", category: "reimbursement")
      run_repair(apply: true, line_label: "Non-Taxable Pay")
      expect(item.reload.non_taxable_pay).to eq(0)
      expect(item.custom_earnings.sole).to include("amount" => 75)
    end

    it "refuses two non-taxable earnings with the same name" do
      item.payroll_item_earnings.create!(category: "reimbursement", label: label, amount: 75)
      expect { run_repair }.to raise_error(described_class::Error, /line is missing, ambiguous/)
    end

    it "refuses to guess a missing line name or changed amount" do
      expect { run_repair(line_label: "Different line") }.to raise_error(described_class::Error, /line is missing/)
      expect { run_repair(line_amount: "76") }.to raise_error(described_class::Error, /differs from the expected amount/)
    end
  end
end
