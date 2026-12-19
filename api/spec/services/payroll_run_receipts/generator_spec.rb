# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollRunReceipts::Generator, :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, demo: false, auto_create_fit_check: false, client_payroll_approval_required: false) }
  let(:calc_staff) { create(:user, role: "accountant", company: company, name: "Calc Staff Member") }
  let(:approve_staff) { create(:user, role: "manager", company: company, name: "Approve Staff Member") }
  let(:commit_staff) { create(:user, role: "org_admin", company: company, name: "Commit Staff Member") }
  let(:employee_check) do
    create(:employee, company: company, pay_rate: 25, pay_frequency: "biweekly", allowances: 0, payment_delivery_method: "paper_check")
  end
  let(:employee_dd) do
    create(:employee, company: company, pay_rate: 30, pay_frequency: "biweekly", allowances: 0, payment_delivery_method: "direct_deposit")
  end

  def enable_filing_corrections_switch!(target_company = company)
    ModuleSwitch.turn_on!(
      target_company,
      ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      actor: commit_staff,
      expected_id: nil,
      checks: {}
    )
  end

  def build_calculated_period(target_company: company, run_purpose: "regular", start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 1, 14), pay_date: Date.new(2024, 1, 19), employees: [ employee_check, employee_dd ])
    period = create(
      :pay_period,
      :calculated,
      company: target_company,
      run_purpose: run_purpose,
      start_date: start_date,
      end_date: end_date,
      pay_date: pay_date,
      calculated_by_id: calc_staff.id,
      calculated_at: Time.current - 1.hour
    )
    employees.each do |emp|
      item = period.payroll_items.build(employee: emp, employment_type: "hourly", pay_rate: emp.pay_rate, hours_worked: 40)
      PayrollCalculator.for(emp, item).calculate
      item.save!
    end
    period
  end

  before do
    create(:tax_table)
  end

  describe "atomic commit receipt creation across run kinds" do
    it "creates reconciled immutable receipts for regular and off-cycle runs when switch is ON, and none when OFF" do
      travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
        # Switch OFF: zero receipts and zero receipt notifications
        off_period = build_calculated_period
        PayPeriodLifecycleService.new(pay_period: off_period, actor: approve_staff).approve!
        PayPeriodLifecycleService.new(pay_period: off_period, actor: commit_staff).commit!
        expect(off_period.reload).to be_committed
        expect(PayrollRunReceipt.where(pay_period: off_period)).to be_empty
        expect(PortalNotificationEvent.where(event_type: "payroll_commit_receipt")).to be_empty

        # Turn switch ON
        enable_filing_corrections_switch!

        regular_period = build_calculated_period(
          start_date: Date.new(2024, 1, 15),
          end_date: Date.new(2024, 1, 28),
          pay_date: Date.new(2024, 2, 2)
        )
        PayPeriodLifecycleService.new(pay_period: regular_period, actor: approve_staff).approve!
        PayPeriodLifecycleService.new(pay_period: regular_period, actor: commit_staff).commit!

        receipt = regular_period.reload.payroll_run_receipt
        expect(receipt).to be_present
        expect(receipt.receipt_number).to eq("RCP-2024-0001")
        expect(receipt.run_kind).to eq("regular")
        expect(receipt.title).to eq("Commit & Approval Receipt")

        final_record = PayrollFinalRecordService.new(pay_period: regular_period).call
        totals = receipt.snapshot.fetch("totals")
        expect(totals.fetch("paycheck_count")).to eq(2)
        expect(BigDecimal(totals.fetch("gross_pay"))).to eq(BigDecimal(final_record.dig(:official_payroll, :gross_pay)))
        expect(BigDecimal(totals.fetch("non_taxable_pay"))).to eq(BigDecimal(final_record.dig(:official_payroll, :non_taxable_pay)))
        expect(BigDecimal(totals.fetch("net_pay"))).to eq(BigDecimal(final_record.dig(:official_payroll, :net_pay)))
        expect(BigDecimal(totals.fetch("employer_taxes"))).to eq(BigDecimal(final_record.dig(:official_payroll, :employer_taxes)))
        expect(BigDecimal(totals.fetch("employer_contributions"))).to eq(BigDecimal(final_record.dig(:official_payroll, :employer_contributions)))
        expect(BigDecimal(totals.fetch("total_payroll_cost"))).to eq(BigDecimal(final_record.dig(:official_payroll, :total_payroll_cost)))
        expect(totals.fetch("check_count")).to eq(1)
        expect(totals.fetch("direct_deposit_count")).to eq(1)
        expect(totals.fetch("non_disbursed_adjustment")).to eq("0.00")
        expect(
          BigDecimal(totals.fetch("check_disbursement_total")) +
          BigDecimal(totals.fetch("direct_deposit_disbursement_total")) +
          BigDecimal(totals.fetch("non_disbursed_adjustment"))
        ).to eq(BigDecimal(totals.fetch("net_pay")))

        lifecycle = receipt.snapshot.fetch("lifecycle")
        expect(lifecycle.dig("calculated", "actor_name")).to eq("Calc Staff Member")
        expect(lifecycle.dig("staff_approved", "actor_name")).to eq("Approve Staff Member")
        expect(lifecycle.dig("committed", "actor_name")).to eq("Commit Staff Member")
        expect(lifecycle.dig("client_approved", "approval_method")).to eq("not_required")
        expect(lifecycle.dig("committed", "at_chst")).to include("ChST")

        # Off-cycle run allocates RCP-2024-0002
        off_cycle = build_calculated_period(
          run_purpose: "bonus",
          start_date: Date.new(2024, 2, 1),
          end_date: Date.new(2024, 2, 14),
          pay_date: Date.new(2024, 2, 16),
          employees: [ employee_check ]
        )
        PayPeriodLifecycleService.new(pay_period: off_cycle, actor: approve_staff).approve!
        PayPeriodLifecycleService.new(pay_period: off_cycle, actor: commit_staff).commit!

        off_cycle_receipt = off_cycle.reload.payroll_run_receipt
        expect(off_cycle_receipt.receipt_number).to eq("RCP-2024-0002")
        expect(off_cycle_receipt.run_kind).to eq("off_cycle")

        # Immutability at both AR and SQL level
        expect { receipt.update!(run_kind: "off_cycle") }.to raise_error(ActiveRecord::ReadOnlyRecord)
        expect { receipt.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(
              "UPDATE payroll_run_receipts SET receipt_number = 'RCP-2024-9999' WHERE id = #{receipt.id}"
            )
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /payroll_run_receipts are append-only/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute("DELETE FROM payroll_run_receipts WHERE id = #{receipt.id}")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /payroll_run_receipts are append-only/)
      end
    end

    it "creates a Corrective Paycheck Receipt for positive and negative corrective clawbacks reconciling non_disbursed_adjustment" do
      travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
        enable_filing_corrections_switch!
        original = build_calculated_period(employees: [ employee_check ])
        PayPeriodLifecycleService.new(pay_period: original, actor: approve_staff).approve!
        PayPeriodLifecycleService.new(pay_period: original, actor: commit_staff).commit!

        # Positive corrective paycheck (+10 hours)
        positive_supp, _pos_item = IssueCorrectivePaycheckService.issue!(
          original_pay_period: original,
          employee: employee_check,
          corrected_inputs: { hours_worked: 50 },
          pay_date: Date.new(2024, 1, 25),
          reason: "Missed 10 hours on original run",
          actor: commit_staff
        )
        pos_receipt = positive_supp.reload.payroll_run_receipt
        expect(pos_receipt).to be_present
        expect(pos_receipt.run_kind).to eq("corrective_paycheck")
        expect(pos_receipt.title).to eq("Corrective Paycheck Receipt")
        pos_totals = pos_receipt.snapshot.fetch("totals")
        expect(BigDecimal(pos_totals.fetch("net_pay"))).to be > 0
        expect(pos_totals.fetch("check_count")).to eq(1)
        expect(pos_totals.fetch("non_disbursed_adjustment")).to eq("0.00")

        # Negative corrective clawback (reduce back down to 30 hours -> negative net delta)
        negative_supp, _neg_item = IssueCorrectivePaycheckService.issue!(
          original_pay_period: original,
          employee: employee_check,
          corrected_inputs: { hours_worked: 30 },
          pay_date: Date.new(2024, 1, 26),
          reason: "Overpayment recovery clawback",
          actor: commit_staff
        )
        neg_receipt = negative_supp.reload.payroll_run_receipt
        expect(neg_receipt).to be_present
        expect(neg_receipt.run_kind).to eq("corrective_paycheck")
        expect(neg_receipt.title).to eq("Corrective Paycheck Receipt")
        neg_totals = neg_receipt.snapshot.fetch("totals")
        expect(BigDecimal(neg_totals.fetch("net_pay"))).to be < 0
        expect(neg_totals.fetch("check_count")).to eq(0)
        expect(neg_totals.fetch("check_disbursement_total")).to eq("0.00")
        expect(neg_totals.fetch("direct_deposit_count")).to eq(0)
        expect(neg_totals.fetch("direct_deposit_disbursement_total")).to eq("0.00")
        expect(neg_totals.fetch("non_disbursed_adjustment")).to eq(neg_totals.fetch("net_pay"))
      end
    end

    it "captures client_portal, email_attestation, and cornerstone_override approval evidence" do
      travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
        company.update!(client_payroll_approval_required: true)
        enable_filing_corrections_switch!
        client_manager = create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "manager", name: "Client Approver")

        # 1. client_portal
        p1 = build_calculated_period(employees: [ employee_check ])
        PayPeriodLifecycleService.new(pay_period: p1, actor: approve_staff).approve!
        pkg1 = p1.payroll_review_packages.current.first
        PayrollReview::RevisionService.new(pay_period: p1, actor: client_manager).approve!(
          approver: client_manager, recorded_by: client_manager, method: "client_portal",
          acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: pkg1.id, notes: "Looks good"
        )
        PayPeriodLifecycleService.new(pay_period: p1, actor: commit_staff).commit!
        r1 = p1.reload.payroll_run_receipt
        expect(r1.review_revision).to eq(pkg1.revision)
        expect(r1.review_calculation_checksum).to eq(pkg1.calculation_checksum)
        expect(r1.snapshot.dig("lifecycle", "client_approved", "approval_method")).to eq("client_portal")
        expect(r1.snapshot.dig("lifecycle", "client_approved", "approved_by_name")).to eq("Client Approver")
        expect(r1.snapshot.dig("lifecycle", "client_approved", "approval_notes")).to eq("Looks good")

        # 2. email_attestation
        p2 = build_calculated_period(start_date: Date.new(2024, 1, 15), end_date: Date.new(2024, 1, 28), pay_date: Date.new(2024, 2, 2), employees: [ employee_check ])
        PayPeriodLifecycleService.new(pay_period: p2, actor: approve_staff).approve!
        pkg2 = p2.payroll_review_packages.current.first
        PayrollReview::RevisionService.new(pay_period: p2, actor: commit_staff).approve!(
          approver: client_manager, recorded_by: commit_staff, method: "email_attestation",
          acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: pkg2.id,
          evidence_reference: "Email thread #441"
        )
        PayPeriodLifecycleService.new(pay_period: p2, actor: commit_staff).commit!
        r2 = p2.reload.payroll_run_receipt
        expect(r2.snapshot.dig("lifecycle", "client_approved", "approval_method")).to eq("email_attestation")
        expect(r2.snapshot.dig("lifecycle", "client_approved", "approval_evidence_reference")).to eq("Email thread #441")
        expect(r2.snapshot.dig("lifecycle", "client_approved", "approval_recorded_by_name")).to eq("Commit Staff Member")

        # 3. cornerstone_override
        p3 = build_calculated_period(start_date: Date.new(2024, 1, 29), end_date: Date.new(2024, 2, 11), pay_date: Date.new(2024, 2, 16), employees: [ employee_check ])
        PayPeriodLifecycleService.new(pay_period: p3, actor: approve_staff).approve!
        pkg3 = p3.payroll_review_packages.current.first
        PayrollReview::RevisionService.new(pay_period: p3, actor: commit_staff).override!(
          revision_id: pkg3.id,
          acknowledgement: PayrollReviewPackage::OVERRIDE_ACKNOWLEDGEMENT,
          override_reason: "Client owner called in emergency verbal approval before cutoff."
        )
        PayPeriodLifecycleService.new(pay_period: p3, actor: commit_staff).commit!
        r3 = p3.reload.payroll_run_receipt
        expect(r3.snapshot.dig("lifecycle", "client_approved", "approval_method")).to eq("cornerstone_override")
        expect(r3.snapshot.dig("lifecycle", "client_approved", "override_reason")).to eq("Client owner called in emergency verbal approval before cutoff.")
      end
    end

    it "reconciles employer_contributions and total_payroll_cost via PayrollEmployerContributions.total when both itemized non-mirror contributions and scalar retirement match exist" do
      travel_to(Time.find_zone!("Pacific/Guam").local(2024, 2, 15, 10, 30, 0)) do
        period = create(
          :pay_period,
          :committed,
          company: company,
          start_date: Date.new(2024, 2, 1),
          end_date: Date.new(2024, 2, 14),
          pay_date: Date.new(2024, 2, 16),
          committed_at: Time.current,
          committed_by_id: commit_staff.id
        )
        deduction_type = DeductionType.create!(
          company: company,
          name: "Employer Health Stipend",
          category: "employer_contribution",
          sub_category: "benefit"
        )
        item = create(
          :payroll_item,
          company: company,
          pay_period: period,
          employee: employee_check,
          gross_pay: 1000.00,
          non_taxable_pay: 0.00,
          withholding_tax: 100.00,
          social_security_tax: 62.00,
          medicare_tax: 14.50,
          total_deductions: 176.50,
          net_pay: 823.50,
          employer_social_security_tax: 62.00,
          employer_medicare_tax: 14.50,
          employer_retirement_match: 40.00,
          employer_roth_retirement_match: 15.00
        )
        PayrollItemDeduction.create!(
          payroll_item: item,
          deduction_type: deduction_type,
          category: "employer_contribution",
          label: "Employer Health Stipend",
          amount: 125.00
        )

        expected_er_contrib = PayrollEmployerContributions.total(item.reload)
        expect(expected_er_contrib).to eq(BigDecimal("180.00"))

        receipt = described_class.create!(
          pay_period: period,
          run_kind: "corrective_paycheck",
          issued_at: Time.current,
          lock_company: true
        )
        totals = receipt.snapshot.fetch("totals")
        expect(BigDecimal(totals.fetch("employer_contributions"))).to eq(expected_er_contrib)
        expect(BigDecimal(totals.fetch("total_payroll_cost"))).to eq(
          BigDecimal("1000.00") + BigDecimal("76.50") + expected_er_contrib
        )
      end
    end
  end

  describe PayrollRunReceipts::PdfGenerator do
    it "renders staff PDF with all actors, VOIDED banner when voided, and DEMO watermark, while omitting internal staff names on client PDF" do
      travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
        company.update!(client_payroll_approval_required: true)
        enable_filing_corrections_switch!
        client_manager = create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "manager", name: "Client Approver")

        period = build_calculated_period(employees: [ employee_check ])
        PayPeriodLifecycleService.new(pay_period: period, actor: approve_staff).approve!
        pkg = period.payroll_review_packages.current.first
        PayrollReview::RevisionService.new(pay_period: period, actor: client_manager).approve!(
          approver: client_manager, recorded_by: client_manager, method: "client_portal",
          acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: pkg.id
        )
        PayPeriodLifecycleService.new(pay_period: period, actor: commit_staff).commit!
        receipt = period.reload.payroll_run_receipt

        client_pdf = described_class.new(receipt: receipt, audience: :client).generate
        client_text = PDF::Reader.new(StringIO.new(client_pdf)).pages.map(&:text).join("\n")
        expect(client_text).to include(receipt.receipt_number, "Cornerstone Payroll", "Client Approver")
        expect(client_text).not_to include("Calc Staff Member", "Commit Staff Member")

        # Mark voided and verify staff PDF shows VOIDED banner & all lifecycle actors
        period.update_columns(correction_status: "voided", voided_at: Time.current)
        staff_pdf = described_class.new(receipt: receipt.reload, audience: :staff).generate
        staff_text = PDF::Reader.new(StringIO.new(staff_pdf)).pages.map(&:text).join("\n")
        expect(staff_text).to include(receipt.receipt_number, "VOIDED on", "Calc Staff Member", "Approve Staff Member", "Commit Staff Member")

        # Demo company PDF includes DEMO watermark and demo footer
        demo_company = create(:company, demo: true, organization: company.organization, auto_create_fit_check: false)
        demo_admin = create(:user, role: "org_admin", organization: company.organization, company: demo_company)
        demo_emp = create(:employee, company: demo_company, pay_rate: 25, pay_frequency: "biweekly", allowances: 0)
        ModuleSwitch.turn_on_for_demo!(demo_company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: demo_admin, expected_id: nil, checks: {})
        demo_period = build_calculated_period(target_company: demo_company, employees: [ demo_emp ])
        PayPeriodLifecycleService.new(pay_period: demo_period, actor: demo_admin).approve!
        PayPeriodLifecycleService.new(pay_period: demo_period, actor: demo_admin).commit!
        demo_pdf = described_class.new(receipt: demo_period.reload.payroll_run_receipt, audience: :staff).generate
        demo_text = PDF::Reader.new(StringIO.new(demo_pdf)).pages.map(&:text).join("\n")
        expect(demo_text).to include("DEMO", DemoPdfFooter::TEXT)
      end
    end

    it "renders long multiline approval_notes and override_reason across pages without clipping in both staff and client PDFs" do
      travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 10, 30, 0)) do
        company.update!(client_payroll_approval_required: true)
        enable_filing_corrections_switch!

        period = build_calculated_period(employees: [ employee_check ])
        PayPeriodLifecycleService.new(pay_period: period, actor: approve_staff).approve!
        pkg = period.payroll_review_packages.current.first

        override_sentinel = "OVERRIDE-SENTINEL-FINAL-LINE-908"
        notes_sentinel = "APPROVAL-NOTES-SENTINEL-FINAL-LINE-908"
        long_override = (1..5).map { |i| "Override detail line #{i}: verified written authorization before cutoff." }.join("\n") + "\n#{override_sentinel}"
        long_notes = (1..30).map { |i| "Approval note line #{i}: reconciled overtime hours, bonus schedules, and department cost allocations." }.join("\n") + "\n#{notes_sentinel}"
        expect(long_notes.length).to be > 1500

        PayrollReview::RevisionService.new(pay_period: period, actor: commit_staff).override!(
          revision_id: pkg.id,
          acknowledgement: PayrollReviewPackage::OVERRIDE_ACKNOWLEDGEMENT,
          override_reason: long_override
        )
        pkg.reload.update_columns(approval_notes: long_notes)
        PayPeriodLifecycleService.new(pay_period: period, actor: commit_staff).commit!
        receipt = period.reload.payroll_run_receipt

        staff_pdf = described_class.new(receipt: receipt, audience: :staff).generate
        staff_text = PDF::Reader.new(StringIO.new(staff_pdf)).pages.map(&:text).join("\n")
        expect(staff_text).to include(override_sentinel, notes_sentinel)

        client_pdf = described_class.new(receipt: receipt, audience: :client).generate
        client_text = PDF::Reader.new(StringIO.new(client_pdf)).pages.map(&:text).join("\n")
        expect(client_text).to include(override_sentinel, notes_sentinel)
      end
    end
  end
end
