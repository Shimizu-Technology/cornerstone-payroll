# frozen_string_literal: true

require "rails_helper"

RSpec.describe "YearEndBox12Classification & W-2GU Box 12 TP/TT integration" do
  let(:company) do
    create(:company,
      name: "Harbor Bistro LLC",
      ein: "66-1234567",
      establishment_number: "A001",
      filing_contact_name: "Payroll Manager",
      phone: "6715554321",
      email: "payroll@example.com",
      address_line1: "123 Marine Corps Dr",
      city: "Tamuning",
      state: "GU",
      zip: "96913")
  end
  let(:department) { create(:department, company: company) }
  let(:employee) do
    create(:employee,
      company: company,
      department: department,
      first_name: "Jordan",
      last_name: "Cruz",
      ssn_encrypted: "123-45-6789",
      address_line1: "456 Chalan San Antonio",
      city: "Tamuning",
      state: "GU",
      zip: "96913")
  end
  let(:reviewer) { create(:user, company: company, organization: company.organization, role: "accountant", name: "Alex Reviewer", email: "alex@example.com") }

  def commit_item(pay_date: Date.new(2026, 9, 18), worker: employee, **attrs)
    period = create(:pay_period, :committed,
      company: company,
      start_date: pay_date - 17.days,
      end_date: pay_date - 4.days,
      pay_date: pay_date)
    create(:payroll_item,
      company: company,
      pay_period: period,
      employee: worker,
      gross_pay: 1_200.0,
      net_pay: 950.0,
      withholding_tax: 100.0,
      social_security_tax: 74.40,
      employer_social_security_tax: 74.40,
      medicare_tax: 17.40,
      employer_medicare_tax: 17.40,
      fit_taxable_wages: 1_200.0,
      social_security_taxable_wages: 1_200.0,
      social_security_taxable_tips: 0.0,
      medicare_taxable_wages: 1_200.0,
      **attrs)
  end

  def record_classification(worker: employee, **attrs)
    YearEndBox12Classification.create!(
      company: company,
      employee: worker,
      tax_year: 2026,
      classification_method: "pos_tender_reconciliation",
      evidence_reference: "POS tender summary 2026-Q3 tied to payroll register",
      reviewed_by: reviewer,
      reviewed_by_name: reviewer.name,
      reviewed_by_email: reviewer.email,
      reviewed_by_role: reviewer.role,
      reviewed_at: Time.current,
      **attrs
    )
  end

  def box12_amount(row, code)
    Array(row[:box12]).find { |entry| entry[:code] == code }&.fetch(:amount)
  end

  describe "W2GuAggregator precedence and null vs zero handling" do
    it "leaves existing 2026 W-2 previews unchanged where no classification exists" do
      commit_item(
        reported_tips: 200.0,
        cash_tips_reported: nil,
        overtime_hours: 4.0,
        qualified_overtime_compensation: nil,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0
      )

      report = W2GuAggregator.new(company, 2026).generate
      row = report[:employees].sole

      expect(box12_amount(row, "TP")).to eq(200.0)
      expect(box12_amount(row, "TT")).to be_nil
      expect(row[:missing_tip_classification]).to be(true)
      expect(row[:missing_qualified_overtime]).to be(true)
      expect(row[:unresolved_tip_preview]).to be(true)
    end

    it "uses authoritative native values first even when a reviewed classification exists for that item" do
      item = commit_item(
        reported_tips: 200.0,
        cash_tips_reported: 180.0,
        overtime_hours: 5.0,
        qualified_overtime_compensation: 45.0,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0
      )
      record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 999.0,
        qualified_overtime_compensation: 888.0
      )

      row = W2GuAggregator.new(company, 2026).generate[:employees].sole

      expect(box12_amount(row, "TP")).to eq(180.0)
      expect(box12_amount(row, "TT")).to eq(45.0)
      expect(row[:missing_tip_classification]).to be(false)
      expect(row[:missing_qualified_overtime]).to be(false)
    end

    it "fills missing native TP and TT fields from reviewed classifications without mutating committed items" do
      item = commit_item(
        reported_tips: 200.0,
        cash_tips_reported: nil,
        overtime_hours: 6.0,
        qualified_overtime_compensation: nil,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0
      )
      before_item_attrs = item.reload.attributes.slice("gross_pay", "reported_tips", "cash_tips_reported", "overtime_hours", "qualified_overtime_compensation", "updated_at")

      record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 165.50,
        qualified_overtime_compensation: 52.25,
        classification_method: "flsa_workweek_recalculation",
        evidence_reference: "Weekly hours sheet + POS cash/card tip reconciliation"
      )

      row = W2GuAggregator.new(company, 2026).generate[:employees].sole

      expect(box12_amount(row, "TP")).to eq(165.5)
      expect(box12_amount(row, "TT")).to eq(52.25)
      expect(row[:missing_tip_classification]).to be(false)
      expect(row[:missing_qualified_overtime]).to be(false)
      expect(row[:unresolved_tip_preview]).to be(false)
      expect(item.reload.attributes.slice("gross_pay", "reported_tips", "cash_tips_reported", "overtime_hours", "qualified_overtime_compensation", "updated_at")).to eq(before_item_attrs)
      expect(PayPeriod.where(company: company, cycle: "supplemental").count).to eq(0)
    end

    it "preserves NULL (unresolved) versus reviewed zero (0.00 replacing fallback and clearing gate when Box 7 tips are $0)" do
      item = commit_item(
        reported_tips: 200.0,
        cash_tips_reported: nil,
        overtime_hours: 4.0,
        qualified_overtime_compensation: nil,
        social_security_taxable_wages: 1_200.0,
        social_security_taxable_tips: 0.0
      )

      # Review ONLY TP as $0.00 (non-cash tip award already excluded from Box 7); leave TT as NULL.
      classification = record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 0.0,
        qualified_overtime_compensation: nil,
        classification_method: "verified_nonqualifying_zero",
        evidence_reference: "Confirmed non-cash merchandise tip excluded from Box 7 and cash tips"
      )

      expect(classification.cash_tips_reported).to eq(0.to_d)
      expect(classification.qualified_overtime_compensation).to be_nil

      row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(box12_amount(row, "TP")).to be_nil
      expect(row[:box7_social_security_tips]).to eq(0.0)
      expect(row[:missing_tip_classification]).to be(false)
      expect(row[:tip_wage_misclassification]).to be(false)
      expect(row[:unresolved_tip_preview]).to be(false)
      expect(row[:missing_qualified_overtime]).to be(true)

      # Now also review TT as $0.00 (non-FLSA contractual daily OT).
      classification.update!(qualified_overtime_compensation: 0.0)
      row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(box12_amount(row, "TT")).to be_nil
      expect(row[:missing_qualified_overtime]).to be(false)
    end

    it "blocks close-out with wage vs tip correction needed when reviewed $0 TP or service charge review would leave $200 in Box 7" do
      item = commit_item(
        reported_tips: 200.0,
        cash_tips_reported: nil,
        overtime_hours: 0.0,
        qualified_overtime_compensation: 0.0,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0
      )

      # Even when staff record $0.00 TP because the $200 was a mandatory service charge,
      # reporting-only review must NOT silently leave $200 in Box 7.
      classification = record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 0.0,
        classification_method: "service_charge_wage_reclassification",
        evidence_reference: "Confirmed 18% mandatory banquet service charge; regular wages, not tips"
      )

      report = W2GuAggregator.new(company, 2026).generate
      row = report[:employees].sole
      expect(row[:box7_social_security_tips]).to eq(200.0)
      expect(box12_amount(row, "TP")).to be_nil
      expect(row[:tip_wage_misclassification]).to be(true)
      expect(report[:compliance_issues]).to include(a_string_matching(/wage vs tip correction needed/i))

      warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: report).call.index_by { |w| w[:code] }
      expect(warnings).to have_key("tip_wage_misclassification")
      expect(warnings.fetch("tip_wage_misclassification")).to include(
        kind: "blocker",
        status: "blocked",
        title: "Wage vs tip correction needed"
      )
      expect do
        YearEnd::AcknowledgementRecorder.new(
          company: company, actor: reviewer, tax_year: 2026,
          warning_code: "tip_wage_misclassification",
          warning_digest: warnings.fetch("tip_wage_misclassification")[:digest],
          note: "Attempting to acknowledge instead of correcting Box 7"
        ).call
      end.to raise_error(ReportValidationError, /must be fixed, not acknowledged/)

      # Using verified_nonqualifying_zero with $0.00 TP while $200 stays in Box 7 is ALSO blocked!
      classification.update!(classification_method: "verified_nonqualifying_zero")
      zero_report = W2GuAggregator.new(company, 2026).generate
      expect(zero_report[:employees].sole[:tip_wage_misclassification]).to be(true)
      expect(zero_report[:employees].sole[:box7_social_security_tips]).to eq(200.0)

      # Once a corrective supplemental reclassifies the $200 from tips to service_charge_wages (Box 7 -> $0),
      # and the lineage is re-reviewed, the blocker clears.
      supp_period = create(:pay_period, :committed,
        company: company,
        cycle: "supplemental",
        run_purpose: "correction",
        corrects_pay_period_id: item.pay_period_id,
        start_date: item.pay_period.start_date,
        end_date: item.pay_period.end_date,
        pay_date: Date.new(2026, 9, 25))
      create(:payroll_item,
        company: company,
        pay_period: supp_period,
        employee: employee,
        correction_for_payroll_item_id: item.id,
        gross_pay: 0.0,
        reported_tips: -200.0,
        cash_tips_reported: -200.0,
        service_charge_wages: 200.0,
        fit_taxable_wages: 0.0,
        social_security_taxable_wages: 200.0,
        social_security_taxable_tips: -200.0,
        medicare_taxable_wages: 0.0,
        qualified_overtime_compensation: 0.0,
        calculation_context_snapshot: { "corrective_paycheck" => { "version" => 1, "input_adjustments" => { "reported_tips" => { "mode" => "delta", "value" => "-200.0" }, "service_charge_wages" => { "mode" => "delta", "value" => "200.0" } } } })
      classification.destroy!

      reconciled = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(reconciled[:box7_social_security_tips]).to eq(0.0)
      expect(reconciled[:box3_social_security_wages]).to eq(1_200.0)
      expect(reconciled[:tip_wage_misclassification]).to be(false)
      expect(reconciled[:missing_tip_classification]).to be(false)
    end

    it "raises the non-acknowledgeable wage vs tip correction blocker for an explicit service-charge finding even when native TP exists" do
      create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(2026, 1, 1))
      item = commit_item(
        reported_tips: 200.0,
        cash_tips_reported: 200.0,
        overtime_hours: 0.0,
        qualified_overtime_compensation: 0.0,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0
      )

      record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 0.0,
        classification_method: "service_charge_wage_reclassification",
        evidence_reference: "Audit confirmed $200 booked as native TP/Box 7 was an 18% mandatory banquet service charge"
      )

      report = W2GuAggregator.new(company, 2026).generate
      row = report[:employees].sole
      expect(row[:box7_social_security_tips]).to eq(200.0)
      expect(row[:tip_wage_misclassification]).to be(true)
      expect(report[:compliance_issues]).to include(a_string_matching(/wage vs tip correction needed/i))

      warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: report).call.index_by { |w| w[:code] }
      expect(warnings).to have_key("tip_wage_misclassification")
      expect(warnings.fetch("tip_wage_misclassification")).to include(
        kind: "blocker",
        status: "blocked",
        title: "Wage vs tip correction needed"
      )
      expect do
        YearEnd::AcknowledgementRecorder.new(
          company: company, actor: reviewer, tax_year: 2026,
          warning_code: "tip_wage_misclassification",
          warning_digest: warnings.fetch("tip_wage_misclassification")[:digest],
          note: "Attempting to acknowledge despite service-charge finding"
        ).call
      end.to raise_error(ReportValidationError, /must be fixed, not acknowledged/)

      workspace = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2026, user: reviewer).call
      emp_entry = workspace[:employees].sole
      expect(emp_entry[:tip_wage_misclassification]).to be(true)
      expect(emp_entry[:sources].sole[:tip_wage_misclassification]).to be(true)
      expect(emp_entry[:sources].sole[:status]).to eq("unresolved")

      # Once a corrective supplemental reduces Box 7 tips to $0 and reclassifies to service charge wages, blocker clears.
      supp_period = create(:pay_period, :committed,
        company: company,
        cycle: "supplemental",
        run_purpose: "correction",
        corrects_pay_period_id: item.pay_period_id,
        start_date: item.pay_period.start_date,
        end_date: item.pay_period.end_date,
        pay_date: Date.new(2026, 9, 25))
      create(:payroll_item,
        company: company,
        pay_period: supp_period,
        employee: employee,
        correction_for_payroll_item_id: item.id,
        gross_pay: 0.0,
        reported_tips: -200.0,
        cash_tips_reported: -200.0,
        service_charge_wages: 200.0,
        fit_taxable_wages: 0.0,
        social_security_taxable_wages: 200.0,
        social_security_taxable_tips: -200.0,
        medicare_taxable_wages: 0.0,
        qualified_overtime_compensation: 0.0)

      cleared = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(cleared[:box7_social_security_tips]).to eq(0.0)
      expect(cleared[:tip_wage_misclassification]).to be(false)
    end
  end

  describe "disjoint historical classifications and OT label matching" do
    it "matches standalone QuickBooks OT, double-time aliases, normalized variants, and premium labels without false positives" do
      [
        "OT", "Overtime", "Over Time", "Over-Time", "Over_Time", "Over  Time 2",
        "Double Time", "Double-Time", "Doubletime", "DT", "D/T", "D.T.", "D-T",
        "2x", "2.0x", "1.5", "1.5x", "1.5 x", "Regular (1.5)",
        "Overtime 2", "OT2", "O/T", "O.T.", "O-T",
        "Time and a Half", "Time & a Half", "Time and 1/2", "Time & 1/2", "Time-and-1/2", "Half-Time",
        "Shift Premium", "Holiday Premium", "Weekend Premium", "Holiday Worked", "Call Back", "Call-Back",
        "Gross pay - OT", "Gross pay - DT"
      ].each do |label|
        expect(YearEnd::Box12SourceEvidence.overtime_label?(label)).to be(true), "expected #{label.inspect} to match"
      end
      [
        "Other", "Total", "Subtotal", "PTO", "Regular", "Regular Pay", "Regular 2", "Tier 2",
        "Salary", "Hourly", "Audit", "Credit", "Width", "Draft", "PayTip", "Reported Tips",
        "Health Premium", "Health-Premium", "Health  Premium", "Insurance Premium",
        "Medical Premium", "Dental Premium", "Vision Premium", "401k 1.5%"
      ].each do |label|
        expect(YearEnd::Box12SourceEvidence.overtime_label?(label)).to be(false), "expected #{label.inspect} not to match"
      end
    end

    it "carries constituent check OT hours under Regular earnings into whole-bridge review (never resolves to $0 TT without explicit entry)" do
      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 6, 18),
        gross_pay: 2_400,
        federal_income_tax: 200,
        social_security_tax: 148.80,
        medicare_tax: 34.80,
        employer_social_security_tax: 148.80,
        employer_medicare_tax: 34.80,
        reported_tips: 100
      )
      # Earnings booked strictly under Regular + PayTip, while OT hours are recorded in hours_breakdown.
      fixture[:paycheck].update_columns(
        earnings_breakdown: [
          { "label" => "Regular", "amount" => "2300.00" },
          { "label" => "PayTip", "amount" => "100.00" }
        ],
        hours_breakdown: [
          { "label" => "Regular", "hours" => "80.0" },
          { "label" => "Over Time", "hours" => "6.0" }
        ]
      )
      fixture[:balance].update_columns(
        source_breakdown: {
          "earnings_breakdown" => { "Regular" => "2300.00", "PayTip" => "100.00" }
        }
      )

      # Unrelated Regular-pay adjustment forces whole-bridge review with still no OT label in bridge earnings_breakdown.
      HistoricalPaycheckAdjustment.create!(
        company: company,
        historical_paycheck: fixture[:paycheck],
        created_by: reviewer,
        kind: "correction",
        effective_pay_date: fixture[:paycheck].pay_date,
        filing_year: 2026,
        filing_quarter: 2,
        reason: "Unrelated $50 regular pay correction",
        idempotency_key: "unrel-reg-adj-#{fixture[:paycheck].id}",
        gross_pay: 50.0,
        adjusted_gross: 50.0,
        employee_taxes: 3.83,
        federal_income_tax: 0.0,
        social_security_tax: 3.10,
        medicare_tax: 0.73,
        net_pay: 46.17,
        employer_taxes: 3.83,
        total_payroll_cost: 53.83,
        earnings_breakdown: [ { "label" => "Regular", "amount" => "50.00" } ],
        employee_tax_breakdown: [ { "label" => "SS", "amount" => "3.10" }, { "label" => "Med", "amount" => "0.73" } ],
        employer_tax_breakdown: [ { "label" => "Social Security Employer", "amount" => "3.10" }, { "label" => "Medicare Employer", "amount" => "0.73" } ]
      )
      ledger = HistoricalPayroll::Ledger.new(batch: fixture[:batch])
      bridge2 = HistoricalYtdBridge.create!(
        company: company,
        historical_import_batch: fixture[:batch],
        historical_client_bootstrap: fixture[:bridge].historical_client_bootstrap,
        supersedes_historical_ytd_bridge: fixture[:bridge],
        revision: 2,
        status: "applied",
        plan_digest: Digest::SHA256.hexdigest("ot-hours-bridge2-#{fixture[:batch].id}"),
        preview_summary: {
          "through_period_end" => fixture[:period].end_date.iso8601,
          "through_pay_date" => fixture[:paycheck].pay_date.iso8601,
          "adjustment_digest" => ledger.adjustment_digest
        },
        reconciliation_summary: { "passed" => true },
        applied_at: 1.minute.from_now,
        applied_by: reviewer,
        apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
      )
      balance2 = HistoricalEmployeeYtdBalance.create!(
        historical_ytd_bridge: bridge2,
        company: company,
        employee: employee,
        tax_year: 2026,
        through_period_end: fixture[:period].end_date,
        through_pay_date: fixture[:paycheck].pay_date,
        gross_pay: 2_450,
        net_pay: fixture[:balance].net_pay + 46.17,
        federal_income_tax: 200,
        social_security_tax: 151.90,
        medicare_tax: 35.53,
        employee_taxes: fixture[:balance].employee_taxes + 3.83,
        pretax_deductions: 0,
        after_tax_deductions: 0,
        non_taxable_pay: 0,
        reported_tips: 100,
        tips_paid_out: 100,
        retirement: 0,
        roth_retirement: 0,
        fit_taxable_wages: 2_450,
        social_security_taxable_wages: 2_350,
        social_security_taxable_tips: 100,
        medicare_taxable_wages: 2_450,
        employer_social_security_tax: 151.90,
        employer_medicare_tax: 35.53,
        employer_taxes: fixture[:balance].employer_taxes + 3.83,
        source_breakdown: { "earnings_breakdown" => { "Regular" => "2350.00", "PayTip" => "100.00" } }
      )

      # Even with whole-bridge review forced and NO OT earnings labels on balance2,
      # the constituent check's OT hours MUST keep TT unresolved!
      before_review = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(before_review[:missing_qualified_overtime]).to be(true)

      workspace = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2026, user: reviewer).call
      bal_source = workspace[:employees].sole[:sources].sole
      expect(bal_source[:needs_overtime_review]).to be(true)
      expect(bal_source[:historical_overtime_labels]).to eq([ "Over Time" ])
      expect(bal_source[:historical_overtime_hours]).to eq(6.0)
      expect(bal_source[:status]).to eq("unresolved")

      # Reviewing ONLY tips on balance2 (leaving TT nil) MUST NOT resolve TT to $0!
      bal_cls = record_classification(
        source_scope: "historical_balance",
        historical_employee_ytd_balance: balance2,
        cash_tips_reported: 100.0,
        qualified_overtime_compensation: nil,
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "Reviewed tips only; OT not reviewed yet"
      )
      partial_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(partial_row[:missing_tip_classification]).to be(false)
      expect(partial_row[:missing_qualified_overtime]).to be(true)

      # Only an explicit TT entry (including explicit reviewed $0.00) clears the TT blocker.
      bal_cls.update!(qualified_overtime_compensation: 0.0, classification_method: "verified_nonqualifying_zero")
      explicit_zero_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(explicit_zero_row[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(explicit_zero_row, "TT")).to be_nil
    end

    it "puts QuickBooks Double Time lines in the review queue without computing TT from the label and blocks filing until reviewed" do
      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 6, 18),
        gross_pay: 2_400,
        federal_income_tax: 200,
        social_security_tax: 148.80,
        medicare_tax: 34.80,
        employer_social_security_tax: 148.80,
        employer_medicare_tax: 34.80,
        reported_tips: 0
      )
      fixture[:balance].update_columns(
        source_breakdown: {
          "earnings_breakdown" => { "Regular" => "2000.00", "Double Time" => "400.00" }
        }
      )
      fixture[:paycheck].update_columns(
        earnings_breakdown: [
          { "label" => "Regular", "amount" => "2000.00" },
          { "label" => "Double Time", "amount" => "400.00" }
        ],
        hours_breakdown: [ { "label" => "Double Time", "hours" => "10.0" } ]
      )

      report = W2GuAggregator.new(company, 2026).generate
      row = report[:employees].sole
      expect(row[:missing_qualified_overtime]).to be(true)
      # Never auto-computes TT from label/multiplier alone.
      expect(box12_amount(row, "TT")).to be_nil

      workspace = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2026, user: reviewer).call
      emp_entry = workspace[:employees].sole
      expect(emp_entry[:missing_qualified_overtime]).to be(true)
      expect(emp_entry[:sources].sole[:historical_overtime_labels]).to eq([ "Double Time" ])
      expect(emp_entry[:sources].sole[:effective_qualified_overtime_compensation]).to eq(0.0)

      warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: report).call
      expect(warnings.map { |w| w[:code] }).to include("qualified_overtime_unreviewed")

      # Once reviewed with FLSA workweek evidence, filing clears.
      record_classification(
        source_scope: "historical_balance",
        historical_employee_ytd_balance: fixture[:balance],
        qualified_overtime_compensation: 100.0,
        classification_method: "flsa_workweek_recalculation",
        evidence_reference: "Verified weekly hours >40 from timecards; FLSA 0.5x half-time premium = $100.00"
      )
      reviewed_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(reviewed_row[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(reviewed_row, "TT")).to eq(100.0)
    end

    it "requires complete effective-ledger coverage when a $200 August ledger adjustment updates the applied bridge (files $1,600, never $1,400)" do
      create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(2026, 1, 1))
      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 8, 14),
        gross_pay: 5_000,
        federal_income_tax: 400,
        social_security_tax: 310,
        medicare_tax: 72.50,
        employer_social_security_tax: 310,
        employer_medicare_tax: 72.50,
        reported_tips: 1_000
      )
      fixture[:balance].update_columns(
        source_breakdown: { "earnings_breakdown" => { "Regular" => "4000.00", "PayTip" => "1000.00" } }
      )
      fixture[:paycheck].update_columns(
        earnings_breakdown: [
          { "label" => "Regular", "amount" => "4000.00" },
          { "label" => "PayTip", "amount" => "1000.00" }
        ]
      )

      # Cornerstone Sep-Dec tips = $400 (native authoritative)
      commit_item(
        pay_date: Date.new(2026, 9, 18),
        reported_tips: 400.0,
        cash_tips_reported: 400.0,
        social_security_taxable_wages: 800.0,
        social_security_taxable_tips: 400.0,
        qualified_overtime_compensation: 0.0
      )

      # Reviewer reviews the Jan-Aug QB raw paycheck for $1,000 TP (before any adjustment).
      check_cls = record_classification(
        source_scope: "historical_paycheck",
        historical_paycheck: fixture[:paycheck],
        cash_tips_reported: 1_000.0,
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "Jan-Aug QuickBooks check reconciled to POS tender"
      )
      before_adj = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(before_adj[:missing_tip_classification]).to be(false)
      expect(box12_amount(before_adj, "TP")).to eq(1_400.0)

      # Now add a $200 August ledger adjustment (PayTip +$200) and apply a new YTD bridge ($1,200 tips).
      adjustment = HistoricalPaycheckAdjustment.create!(
        company: company,
        historical_paycheck: fixture[:paycheck],
        created_by: reviewer,
        kind: "correction",
        effective_pay_date: fixture[:paycheck].pay_date,
        filing_year: 2026,
        filing_quarter: 3,
        reason: "Unrecorded August tip pool payout",
        idempotency_key: "aug-tip-adj-#{fixture[:paycheck].id}",
        gross_pay: 200.0,
        adjusted_gross: 200.0,
        employee_taxes: 15.30,
        federal_income_tax: 0.0,
        social_security_tax: 12.40,
        medicare_tax: 2.90,
        net_pay: 184.70,
        employer_taxes: 15.30,
        total_payroll_cost: 215.30,
        earnings_breakdown: [ { "label" => "PayTip", "amount" => "200.00" } ],
        employee_tax_breakdown: [
          { "label" => "SS", "amount" => "12.40" },
          { "label" => "Med", "amount" => "2.90" }
        ],
        employer_tax_breakdown: [
          { "label" => "Social Security Employer", "amount" => "12.40" },
          { "label" => "Medicare Employer", "amount" => "2.90" }
        ]
      )
      ledger = HistoricalPayroll::Ledger.new(batch: fixture[:batch])
      bridge2 = HistoricalYtdBridge.create!(
        company: company,
        historical_import_batch: fixture[:batch],
        historical_client_bootstrap: fixture[:bridge].historical_client_bootstrap,
        supersedes_historical_ytd_bridge: fixture[:bridge],
        revision: 2,
        status: "applied",
        plan_digest: Digest::SHA256.hexdigest("filing-bridge2-#{fixture[:batch].id}"),
        preview_summary: {
          "through_period_end" => fixture[:period].end_date.iso8601,
          "through_pay_date" => fixture[:paycheck].pay_date.iso8601,
          "adjustment_digest" => ledger.adjustment_digest
        },
        reconciliation_summary: { "passed" => true },
        applied_at: 1.minute.from_now,
        applied_by: reviewer,
        apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
      )
      balance2 = HistoricalEmployeeYtdBalance.create!(
        historical_ytd_bridge: bridge2,
        company: company,
        employee: employee,
        tax_year: 2026,
        through_period_end: fixture[:period].end_date,
        through_pay_date: fixture[:paycheck].pay_date,
        gross_pay: 5_200,
        net_pay: fixture[:balance].net_pay + adjustment.net_pay,
        federal_income_tax: 400,
        social_security_tax: 322.40,
        medicare_tax: 75.40,
        employee_taxes: fixture[:balance].employee_taxes + adjustment.employee_taxes,
        pretax_deductions: 0,
        after_tax_deductions: 0,
        non_taxable_pay: 0,
        reported_tips: 1_200,
        tips_paid_out: 1_200,
        retirement: 0,
        roth_retirement: 0,
        fit_taxable_wages: 5_200,
        social_security_taxable_wages: 4_000,
        social_security_taxable_tips: 1_200,
        medicare_taxable_wages: 5_200,
        employer_social_security_tax: 322.40,
        employer_medicare_tax: 75.40,
        employer_taxes: fixture[:balance].employer_taxes + adjustment.employer_taxes,
        source_breakdown: { "earnings_breakdown" => { "Regular" => "4000.00", "PayTip" => "1200.00" } }
      )

      # Bridge change MUST invalidate the raw-check review and block filing — NEVER file $1,400!
      expect(check_cls.reload.stale?).to be(true)
      after_adj = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(after_adj[:missing_tip_classification]).to be(true)
      expect(box12_amount(after_adj, "TP")).to eq(400.0) # Only native Cornerstone $400, not partial $1,400!

      # Workspace and CSV share the exact same coverage result.
      workspace = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2026, user: reviewer).call
      bal_source = workspace[:employees].sole[:sources].find { |s| s[:source_scope] == "historical_balance" }
      expect(bal_source[:requires_balance_review]).to be(true)
      expect(bal_source[:status]).to eq("stale")
      expect(bal_source[:coverage_note]).to include("ledger adjustment")
      csv = YearEnd::Box12Classifications::CsvPreviewExporter.new(company: company, year: 2026, rows: workspace[:csv_preview_rows]).generate
      expect(csv).to include("Stale — re-review required", "ledger adjustment")

      # Recorder refuses new raw-check classifications while bridge includes ledger adjustments.
      recorder = YearEnd::Box12Classifications::Recorder.new(company: company, actor: reviewer, tax_year: 2026)
      expect do
        recorder.upsert!(params: {
          employee_id: employee.id,
          source_scope: "historical_paycheck",
          historical_paycheck_id: fixture[:paycheck].id,
          cash_tips_reported: "1000.00",
          classification_method: "pos_tender_reconciliation",
          evidence_reference: "Attempting raw check review despite adjustment"
        }, expected_source_digest: YearEnd::Box12SourceEvidence.for_historical_paycheck(fixture[:paycheck]))
      end.to raise_error(ArgumentError, /ledger adjustment/i)

      # Explicitly removing the invalidated raw-check review and reviewing the full current bridge balance ($1,200)
      # resolves the gate and files $1,200 + $400 = $1,600.
      recorder.destroy!(classification_id: check_cls.id)
      recorder.upsert!(
        params: {
          employee_id: employee.id,
          source_scope: "historical_balance",
          historical_employee_ytd_balance_id: balance2.id,
          cash_tips_reported: "1200.00",
          classification_method: "pos_tender_reconciliation",
          evidence_reference: "Reviewed full Jan-Aug bridge balance including $200 August adjustment"
        },
        expected_source_digest: bal_source[:current_source_digest]
      )

      expect(YearEndBox12Classification.exists?(check_cls.id)).to be(false)

      final_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(final_row[:missing_tip_classification]).to be(false)
      expect(box12_amount(final_row, "TP")).to eq(1_600.0)
    end

    it "rejects a whole-bridge balance review submitted against a superseded bridge revision" do
      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 8, 14),
        gross_pay: 5_000,
        federal_income_tax: 400,
        social_security_tax: 310.0,
        medicare_tax: 72.5,
        employer_social_security_tax: 310.0,
        employer_medicare_tax: 72.5,
        reported_tips: 1_000
      )
      fixture[:paycheck].update_columns(
        earnings_breakdown: [
          { "label" => "Regular", "amount" => "4000.00" },
          { "label" => "PayTip", "amount" => "1000.00" }
        ]
      )
      stale_balance_digest = YearEnd::Box12SourceEvidence.for_historical_balance(fixture[:balance])

      ledger = HistoricalPayroll::Ledger.new(batch: fixture[:batch])
      bridge2 = HistoricalYtdBridge.create!(
        company: company,
        historical_import_batch: fixture[:batch],
        historical_client_bootstrap: fixture[:bridge].historical_client_bootstrap,
        supersedes_historical_ytd_bridge: fixture[:bridge],
        revision: 2,
        status: "applied",
        plan_digest: Digest::SHA256.hexdigest("filing-bridge2-rev-guard-#{fixture[:batch].id}"),
        preview_summary: {
          "through_period_end" => fixture[:period].end_date.iso8601,
          "through_pay_date" => fixture[:paycheck].pay_date.iso8601,
          "adjustment_digest" => ledger.adjustment_digest
        },
        reconciliation_summary: { "passed" => true },
        applied_at: 1.minute.from_now,
        applied_by: reviewer,
        apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
      )
      balance2 = HistoricalEmployeeYtdBalance.create!(
        historical_ytd_bridge: bridge2,
        company: company,
        employee: employee,
        tax_year: 2026,
        through_period_end: fixture[:period].end_date,
        through_pay_date: fixture[:paycheck].pay_date,
        gross_pay: 5_000,
        net_pay: fixture[:balance].net_pay,
        federal_income_tax: 400,
        social_security_tax: 310.0,
        medicare_tax: 72.5,
        employee_taxes: fixture[:balance].employee_taxes,
        pretax_deductions: 0,
        after_tax_deductions: 0,
        non_taxable_pay: 0,
        reported_tips: 1_000,
        tips_paid_out: 1_000,
        retirement: 0,
        roth_retirement: 0,
        fit_taxable_wages: 5_000,
        social_security_taxable_wages: 4_000,
        social_security_taxable_tips: 1_000,
        medicare_taxable_wages: 5_000,
        employer_social_security_tax: 310.0,
        employer_medicare_tax: 72.5,
        employer_taxes: fixture[:balance].employer_taxes,
        source_breakdown: { "earnings_breakdown" => { "Regular" => "4000.00", "PayTip" => "1000.00" } }
      )

      # Existing check-level review for the current revision stays intact when a stale balance submission is rejected.
      check_cls = record_classification(
        source_scope: "historical_paycheck",
        historical_paycheck: fixture[:paycheck],
        cash_tips_reported: 1_000.0,
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "Current revision check review"
      )

      recorder = YearEnd::Box12Classifications::Recorder.new(company: company, actor: reviewer, tax_year: 2026)
      expect do
        recorder.upsert!(
          params: {
            employee_id: employee.id,
            source_scope: "historical_balance",
            historical_employee_ytd_balance_id: fixture[:balance].id,
            cash_tips_reported: "1000.00",
            classification_method: "pos_tender_reconciliation",
            evidence_reference: "Submitted from stale tab showing superseded revision 1"
          },
          expected_source_digest: stale_balance_digest
        )
      end.to raise_error(
        YearEnd::Box12Classifications::Recorder::StaleSource,
        "This history was updated — reload and review the current version"
      )

      expect(YearEndBox12Classification.where(source_scope: "historical_balance").count).to eq(0)
      expect(YearEndBox12Classification.exists?(check_cls.id)).to be(true)
      expect(balance2.historical_ytd_bridge_id).to eq(bridge2.id)
    end

    it "leaves TT and service-charge filing gates blocked when a whole-bridge review is attempted while stale check reviews exist until resolved explicitly" do
      create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(2026, 1, 1))
      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 8, 14),
        gross_pay: 5_000,
        federal_income_tax: 400,
        social_security_tax: 310.0,
        medicare_tax: 72.5,
        employer_social_security_tax: 310.0,
        employer_medicare_tax: 72.5,
        reported_tips: 1_000
      )
      fixture[:paycheck].update_columns(
        earnings_breakdown: [
          { "label" => "Regular", "amount" => "4000.00" },
          { "label" => "PayTip", "amount" => "1000.00" }
        ]
      )
      fixture[:balance].update_columns(
        source_breakdown: { "earnings_breakdown" => { "Regular" => "4000.00", "PayTip" => "1000.00" } }
      )

      # Check review records both a mandatory service-charge finding and FLSA TT (even though no OT label exists on the check).
      check_cls = record_classification(
        source_scope: "historical_paycheck",
        historical_paycheck: fixture[:paycheck],
        cash_tips_reported: 0.0,
        qualified_overtime_compensation: 75.0,
        classification_method: "service_charge_wage_reclassification",
        evidence_reference: "Audit found $1,000 booked in Box 7 was mandatory service charges and $75 FLSA OT premium"
      )

      # Apply a ledger adjustment and bridge revision 2, making the check review stale.
      adjustment = HistoricalPaycheckAdjustment.create!(
        company: company,
        historical_paycheck: fixture[:paycheck],
        created_by: reviewer,
        kind: "correction",
        effective_pay_date: fixture[:paycheck].pay_date,
        filing_year: 2026,
        filing_quarter: 3,
        reason: "Unrecorded August tip pool payout",
        idempotency_key: "aug-tip-adj-gate-#{fixture[:paycheck].id}",
        gross_pay: 200.0,
        adjusted_gross: 200.0,
        employee_taxes: 15.30,
        federal_income_tax: 0.0,
        social_security_tax: 12.40,
        medicare_tax: 2.90,
        net_pay: 184.70,
        employer_taxes: 15.30,
        total_payroll_cost: 215.30,
        earnings_breakdown: [ { "label" => "PayTip", "amount" => "200.00" } ],
        employee_tax_breakdown: [
          { "label" => "SS", "amount" => "12.40" },
          { "label" => "Med", "amount" => "2.90" }
        ],
        employer_tax_breakdown: [
          { "label" => "Social Security Employer", "amount" => "12.40" },
          { "label" => "Medicare Employer", "amount" => "2.90" }
        ]
      )
      ledger = HistoricalPayroll::Ledger.new(batch: fixture[:batch])
      bridge2 = HistoricalYtdBridge.create!(
        company: company,
        historical_import_batch: fixture[:batch],
        historical_client_bootstrap: fixture[:bridge].historical_client_bootstrap,
        supersedes_historical_ytd_bridge: fixture[:bridge],
        revision: 2,
        status: "applied",
        plan_digest: Digest::SHA256.hexdigest("filing-bridge2-gate-#{fixture[:batch].id}"),
        preview_summary: {
          "through_period_end" => fixture[:period].end_date.iso8601,
          "through_pay_date" => fixture[:paycheck].pay_date.iso8601,
          "adjustment_digest" => ledger.adjustment_digest
        },
        reconciliation_summary: { "passed" => true },
        applied_at: 1.minute.from_now,
        applied_by: reviewer,
        apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
      )
      balance2 = HistoricalEmployeeYtdBalance.create!(
        historical_ytd_bridge: bridge2,
        company: company,
        employee: employee,
        tax_year: 2026,
        through_period_end: fixture[:period].end_date,
        through_pay_date: fixture[:paycheck].pay_date,
        gross_pay: 5_200,
        net_pay: fixture[:balance].net_pay + adjustment.net_pay,
        federal_income_tax: 400,
        social_security_tax: 322.40,
        medicare_tax: 75.40,
        employee_taxes: fixture[:balance].employee_taxes + adjustment.employee_taxes,
        pretax_deductions: 0,
        after_tax_deductions: 0,
        non_taxable_pay: 0,
        reported_tips: 1_200,
        tips_paid_out: 1_200,
        retirement: 0,
        roth_retirement: 0,
        fit_taxable_wages: 5_200,
        social_security_taxable_wages: 4_000,
        social_security_taxable_tips: 1_200,
        medicare_taxable_wages: 5_200,
        employer_social_security_tax: 322.40,
        employer_medicare_tax: 75.40,
        employer_taxes: fixture[:balance].employer_taxes + adjustment.employer_taxes,
        source_breakdown: { "earnings_breakdown" => { "Regular" => "4000.00", "PayTip" => "1200.00" } }
      )

      recorder = YearEnd::Box12Classifications::Recorder.new(company: company, actor: reviewer, tax_year: 2026)

      # Attempting a partial (TP-only) whole-bridge review while stale check reviews still exist is rejected
      # so stale TT and service-charge evidence is never silently cleared.
      expect do
        recorder.upsert!(
          params: {
            employee_id: employee.id,
            source_scope: "historical_balance",
            historical_employee_ytd_balance_id: balance2.id,
            cash_tips_reported: "1200.00",
            classification_method: "pos_tender_reconciliation",
            evidence_reference: "Partial TP-only whole-bridge attempt while stale check review exists"
          },
          expected_source_digest: YearEnd::Box12SourceEvidence.for_historical_balance(balance2)
        )
      end.to raise_error(ActiveRecord::RecordInvalid, /Cannot mix historical balance and historical paycheck classifications/i)

      expect(YearEndBox12Classification.exists?(check_cls.id)).to be(true)
      expect(YearEndBox12Classification.where(source_scope: "historical_balance", historical_employee_ytd_balance_id: balance2.id).count).to eq(0)

      report = W2GuAggregator.new(company, 2026).generate
      row = report[:employees].sole
      expect(row[:missing_tip_classification]).to be(true)
      expect(row[:missing_qualified_overtime]).to be(true)
      expect(row[:tip_wage_misclassification]).to be(true)

      warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: report).call.index_by { |w| w[:code] }
      expect(warnings.fetch("tip_classification_unreviewed")).to include(kind: "blocker", status: "blocked")
      expect(warnings.fetch("qualified_overtime_unreviewed")).to include(kind: "blocker", status: "blocked")
      expect(warnings.fetch("tip_wage_misclassification")).to include(kind: "blocker", status: "blocked")

      # Only after explicitly removing the stale check review and recording the full balance determination
      # do the TT and TP gates clear (while service-charge misclassification still blocks until Box 7 is corrected).
      recorder.destroy!(classification_id: check_cls.id)
      recorder.upsert!(
        params: {
          employee_id: employee.id,
          source_scope: "historical_balance",
          historical_employee_ytd_balance_id: balance2.id,
          cash_tips_reported: "0.00",
          qualified_overtime_compensation: "75.00",
          classification_method: "service_charge_wage_reclassification",
          evidence_reference: "Explicit whole-bridge review preserving service-charge blocker and $75 FLSA OT"
        },
        expected_source_digest: YearEnd::Box12SourceEvidence.for_historical_balance(balance2)
      )

      after_explicit = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(after_explicit[:missing_tip_classification]).to be(false)
      expect(after_explicit[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(after_explicit, "TT")).to eq(75.0)
      expect(after_explicit[:tip_wage_misclassification]).to be(true)
    end

    it "uses only actual tipped check work periods for Box 14b on whole-bridge reviews so untipped September codes are not emitted" do
      create(:employee_tipped_occupation,
        employee: employee,
        occupation_code: "000",
        effective_from: Date.new(2026, 1, 1),
        effective_to: Date.new(2026, 8, 31))
      create(:employee_tipped_occupation,
        employee: employee,
        occupation_code: "101",
        effective_from: Date.new(2026, 9, 1))

      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 1, 18),
        period_start: Date.new(2026, 1, 1),
        period_end: Date.new(2026, 1, 14),
        gross_pay: 2_300,
        federal_income_tax: 150,
        social_security_tax: 142.60,
        medicare_tax: 33.35,
        employer_social_security_tax: 142.60,
        employer_medicare_tax: 33.35,
        reported_tips: 300
      )
      fixture[:paycheck].update_columns(
        earnings_breakdown: [
          { "label" => "Regular", "amount" => "2000.00" },
          { "label" => "PayTip", "amount" => "300.00" }
        ]
      )

      # Untipped September paycheck in the same import batch.
      sep_period = HistoricalPayPeriod.create!(
        historical_import_batch: fixture[:batch],
        company: company,
        external_key: "filing-period-sep-#{fixture[:batch].id}",
        source_label: "Imported payroll 2026-09-18",
        start_date: Date.new(2026, 9, 1),
        end_date: Date.new(2026, 9, 14),
        pay_date: Date.new(2026, 9, 18),
        period_type: "regular",
        paycheck_count: 1,
        totals: { "gross_pay" => "2000.00" }
      )
      sep_check = HistoricalPaycheck.create!(
        historical_import_batch: fixture[:batch],
        historical_pay_period: sep_period,
        historical_worker: fixture[:paycheck].historical_worker,
        company: company,
        employee: employee,
        external_key: "filing-paycheck-sep-#{fixture[:batch].id}",
        source_employee_name: employee.full_name,
        source_row_number: 2,
        source_status: "paid",
        reconciliation_status: "matched",
        period_start: sep_period.start_date,
        period_end: sep_period.end_date,
        pay_date: sep_period.pay_date,
        gross_pay: 2_000,
        adjusted_gross: 2_000,
        employee_taxes: 253.0,
        federal_income_tax: 100,
        social_security_tax: 124.0,
        medicare_tax: 29.0,
        net_pay: 1_747.0,
        earnings_breakdown: [ { "label" => "Regular", "amount" => "2000.00" } ]
      )

      # Unrelated $50 Regular adjustment on the untipped September paycheck forces whole-bridge review.
      HistoricalPaycheckAdjustment.create!(
        company: company,
        historical_paycheck: sep_check,
        created_by: reviewer,
        kind: "correction",
        effective_pay_date: sep_check.pay_date,
        filing_year: 2026,
        filing_quarter: 3,
        reason: "Unrelated September regular pay adjustment",
        idempotency_key: "sep-unrel-adj-#{sep_check.id}",
        gross_pay: 50.0,
        adjusted_gross: 50.0,
        employee_taxes: 3.83,
        federal_income_tax: 0.0,
        social_security_tax: 3.10,
        medicare_tax: 0.73,
        net_pay: 46.17,
        employer_taxes: 3.83,
        total_payroll_cost: 53.83,
        earnings_breakdown: [ { "label" => "Regular", "amount" => "50.00" } ],
        employee_tax_breakdown: [ { "label" => "SS", "amount" => "3.10" }, { "label" => "Med", "amount" => "0.73" } ],
        employer_tax_breakdown: [ { "label" => "Social Security Employer", "amount" => "3.10" }, { "label" => "Medicare Employer", "amount" => "0.73" } ]
      )
      ledger = HistoricalPayroll::Ledger.new(batch: fixture[:batch])
      bridge2 = HistoricalYtdBridge.create!(
        company: company,
        historical_import_batch: fixture[:batch],
        historical_client_bootstrap: fixture[:bridge].historical_client_bootstrap,
        supersedes_historical_ytd_bridge: fixture[:bridge],
        revision: 2,
        status: "applied",
        plan_digest: Digest::SHA256.hexdigest("jan-only-tips-bridge2-#{fixture[:batch].id}"),
        preview_summary: {
          "through_period_end" => sep_period.end_date.iso8601,
          "through_pay_date" => sep_check.pay_date.iso8601,
          "adjustment_digest" => ledger.adjustment_digest
        },
        reconciliation_summary: { "passed" => true },
        applied_at: 1.minute.from_now,
        applied_by: reviewer,
        apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
      )
      balance2 = HistoricalEmployeeYtdBalance.create!(
        historical_ytd_bridge: bridge2,
        company: company,
        employee: employee,
        tax_year: 2026,
        through_period_end: sep_period.end_date,
        through_pay_date: sep_check.pay_date,
        gross_pay: 4_350,
        net_pay: fixture[:balance].net_pay + sep_check.net_pay + 46.17,
        federal_income_tax: 250,
        social_security_tax: 269.70,
        medicare_tax: 63.08,
        employee_taxes: fixture[:balance].employee_taxes + sep_check.employee_taxes + 3.83,
        pretax_deductions: 0,
        after_tax_deductions: 0,
        non_taxable_pay: 0,
        reported_tips: 300,
        tips_paid_out: 300,
        retirement: 0,
        roth_retirement: 0,
        fit_taxable_wages: 4_350,
        social_security_taxable_wages: 4_050,
        social_security_taxable_tips: 300,
        medicare_taxable_wages: 4_350,
        employer_social_security_tax: 269.70,
        employer_medicare_tax: 63.08,
        employer_taxes: fixture[:balance].employer_taxes + 153.0 + 3.83,
        source_breakdown: { "earnings_breakdown" => { "Regular" => "4050.00", "PayTip" => "300.00" } }
      )

      record_classification(
        source_scope: "historical_balance",
        historical_employee_ytd_balance: balance2,
        cash_tips_reported: 300.0,
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "Confirmed $300 January-only tips; September was untipped"
      )

      row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(row[:missing_tip_classification]).to be(false)
      expect(row[:missing_box14b_occupation_code]).to be(false)
      expect(row[:box14b_tipped_occupation_codes]).to eq([ "000" ])
    end

    it "requires whole bridge balance review for opening summary amounts" do
      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 6, 30),
        period_type: "opening_summary",
        gross_pay: 5_000,
        federal_income_tax: 400,
        social_security_tax: 310,
        medicare_tax: 72.50,
        employer_social_security_tax: 310,
        employer_medicare_tax: 72.50,
        reported_tips: 800
      )

      workspace = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2026, user: reviewer).call
      bal_source = workspace[:employees].sole[:sources].sole
      expect(bal_source[:requires_balance_review]).to be(true)
      expect(bal_source[:coverage_note]).to include("opening summary")

      recorder = YearEnd::Box12Classifications::Recorder.new(company: company, actor: reviewer, tax_year: 2026)
      expect do
        recorder.upsert!(params: {
          employee_id: employee.id,
          source_scope: "historical_paycheck",
          historical_paycheck_id: fixture[:paycheck].id,
          cash_tips_reported: "800.00",
          classification_method: "source_payroll_review",
          evidence_reference: "Trying to review opening summary as a single paycheck"
        }, expected_source_digest: YearEnd::Box12SourceEvidence.for_historical_paycheck(fixture[:paycheck]))
      end.to raise_error(ArgumentError, /opening summary/i)
    end

    it "reconciles original + corrective supplemental as one correction lineage without double-counting ($40 reviewed + $60 supplemental != $100)" do
      tax_config = create(:annual_tax_config, tax_year: 2026, ss_wage_base: 184_500.0)
      fsc = create(:filing_status_config, :single, annual_tax_config: tax_config)
      create(:tax_bracket, filing_status_config: fsc, bracket_order: 1, min_income: 0, max_income: nil, rate: 0.10)
      hourly_emp = create(:employee,
        company: company,
        department: department,
        employment_type: "hourly",
        pay_rate: 20.0,
        first_name: "Taylor",
        last_name: "Reyes",
        ssn_encrypted: "123-45-6780",
        address_line1: "456 Chalan San Antonio",
        city: "Tamuning",
        state: "GU",
        zip: "96913")
      period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 17))
      original = create(:payroll_item,
        company: company,
        pay_period: period,
        employee: hourly_emp,
        employment_type: "hourly",
        pay_rate: 20.0,
        hours_worked: 80.0,
        overtime_hours: 4.0,
        reported_tips: 0.0,
        cash_tips_reported: 0.0,
        qualified_overtime_compensation: nil)
      original.calculate!
      original.update_columns(qualified_overtime_compensation: nil)

      # Step 1: Reviewer enters a reporting-only $40 TT classification on the original item.
      cls = record_classification(
        worker: hourly_emp,
        source_scope: "payroll_item",
        payroll_item: original,
        qualified_overtime_compensation: 40.0,
        classification_method: "flsa_workweek_recalculation",
        evidence_reference: "Initial workweek review: 4 OT hrs * $10 half-time = $40"
      )
      before_supp = W2GuAggregator.new(company, 2026).generate[:employees].find { |r| r[:employee_id] == hourly_emp.id }
      expect(box12_amount(before_supp, "TT")).to eq(40.0)
      expect(before_supp[:missing_qualified_overtime]).to be(false)

      # Step 2: Operator issues a corrective supplemental setting qualified_overtime_compensation = $60 (delta from $0 baseline!).
      _, corrective = IssueCorrectivePaycheckService.issue!(
        original_pay_period: period,
        employee: hourly_emp,
        corrected_inputs: { overtime_hours: 6.0, qualified_overtime_compensation: 60.0 },
        pay_date: Date.new(2026, 4, 24),
        reason: "Added 2 missed OT hours and corrected qualified overtime to $60",
        actor: reviewer
      )
      expect(corrective.correction_for_payroll_item_id).to eq(original.id)
      expect(corrective.qualified_overtime_compensation.to_d).to eq(60.to_d)

      # Both original and corrective records are preserved untouched.
      expect(original.reload.qualified_overtime_compensation).to be_nil
      expect(corrective.reload.qualified_overtime_compensation.to_d).to eq(60.to_d)

      # Step 3: Prior $40 review MUST be invalidated (stale) and NEVER double-counted to $100!
      expect(cls.reload.stale?).to be(true)
      conflict_row = W2GuAggregator.new(company, 2026).generate[:employees].find { |r| r[:employee_id] == hourly_emp.id }
      expect(conflict_row[:missing_qualified_overtime]).to be(true)
      expect(box12_amount(conflict_row, "TT")).to eq(60.0) # Never $100!

      workspace = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2026, user: reviewer).call
      lineage_src = workspace[:employees].find { |e| e[:employee_id] == hourly_emp.id }[:sources].sole
      expect(lineage_src[:status]).to eq("stale")
      expect(lineage_src[:lineage_baseline_conflict]).to be(true)
      expect(lineage_src[:correction_count]).to eq(1)

      # Recorder rejects classifying the corrective supplemental directly.
      recorder = YearEnd::Box12Classifications::Recorder.new(company: company, actor: reviewer, tax_year: 2026)
      expect do
        recorder.upsert!(params: {
          employee_id: hourly_emp.id,
          source_scope: "payroll_item",
          payroll_item_id: corrective.id,
          qualified_overtime_compensation: "60.00",
          classification_method: "flsa_workweek_recalculation",
          evidence_reference: "Trying to review supplemental separately"
        }, expected_source_digest: lineage_src[:current_source_digest])
      end.to raise_error(ArgumentError, /combined correction lineage/i)

      # Step 4: Re-reviewing the combined lineage on the original item as $60 reconciles to $60 (never $120 or $100).
      recorder.upsert!(
        params: {
          employee_id: hourly_emp.id,
          source_scope: "payroll_item",
          payroll_item_id: original.id,
          qualified_overtime_compensation: "60.00",
          classification_method: "flsa_workweek_recalculation",
          evidence_reference: "Reconciled original + corrective supplemental lineage total = $60.00"
        },
        expected_source_digest: lineage_src[:current_source_digest]
      )
      reconciled_row = W2GuAggregator.new(company, 2026).generate[:employees].find { |r| r[:employee_id] == hourly_emp.id }
      expect(reconciled_row[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(reconciled_row, "TT")).to eq(60.0)
      expect(original.reload.qualified_overtime_compensation).to be_nil
      expect(corrective.reload.qualified_overtime_compensation.to_d).to eq(60.to_d)
    end

    it "blocks filing rather than emitting $0 when an unrelated corrective supplemental ($0 TT delta) changes a lineage after a $40 TT review" do
      original = commit_item(
        pay_date: Date.new(2026, 5, 15),
        reported_tips: 0.0,
        cash_tips_reported: 0.0,
        overtime_hours: 0.0,
        qualified_overtime_compensation: nil
      )

      cls = record_classification(
        source_scope: "payroll_item",
        payroll_item: original,
        qualified_overtime_compensation: 40.0,
        classification_method: "flsa_workweek_recalculation",
        evidence_reference: "FLSA regular-rate bonus adjustment yielded $40 qualified OT"
      )
      before_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(before_row[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(before_row, "TT")).to eq(40.0)

      # Unrelated corrective supplemental (e.g. bonus adjustment with $0 TT delta and 0 OT hours).
      supp_period = create(:pay_period, :committed,
        company: company,
        cycle: "supplemental",
        run_purpose: "correction",
        corrects_pay_period_id: original.pay_period_id,
        start_date: original.pay_period.start_date,
        end_date: original.pay_period.end_date,
        pay_date: Date.new(2026, 5, 22))
      create(:payroll_item,
        company: company,
        pay_period: supp_period,
        employee: employee,
        correction_for_payroll_item_id: original.id,
        gross_pay: 100.0,
        bonus: 100.0,
        overtime_hours: 0.0,
        reported_tips: 0.0,
        cash_tips_reported: 0.0,
        qualified_overtime_compensation: 0.0,
        fit_taxable_wages: 100.0,
        social_security_taxable_wages: 100.0,
        social_security_taxable_tips: 0.0,
        medicare_taxable_wages: 100.0,
        calculation_context_snapshot: {
          "corrective_paycheck" => {
            "version" => 1,
            "input_adjustments" => { "bonus" => { "mode" => "delta", "value" => "100.0" } }
          }
        })

      expect(cls.reload.stale?).to be(true)
      after_report = W2GuAggregator.new(company, 2026).generate
      after_row = after_report[:employees].sole
      expect(after_row[:missing_qualified_overtime]).to be(true)
      expect(box12_amount(after_row, "TT")).to be_nil

      warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: after_report).call.index_by { |w| w[:code] }
      expect(warnings.fetch("qualified_overtime_unreviewed")).to include(kind: "blocker", status: "blocked")

      workspace = YearEnd::Box12Classifications::Workspace.new(company: company, year: 2026, user: reviewer).call
      source = workspace[:employees].sole[:sources].sole
      expect(source[:status]).to eq("stale")

      # Re-confirming the lineage after the bonus correction resolves the gate.
      YearEnd::Box12Classifications::Recorder.new(company: company, actor: reviewer, tax_year: 2026).upsert!(
        params: {
          employee_id: employee.id,
          source_scope: "payroll_item",
          payroll_item_id: original.id,
          qualified_overtime_compensation: "45.00",
          classification_method: "flsa_workweek_recalculation",
          evidence_reference: "Recalculated FLSA regular rate with $100 bonus -> $45.00 TT"
        },
        expected_source_digest: source[:current_source_digest]
      )
      reconciled = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(reconciled[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(reconciled, "TT")).to eq(45.0)
    end

    it "blocks filing rather than emitting $0 when an unrelated corrective supplemental ($0 TP delta) changes a lineage after a TP review" do
      create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(2026, 1, 1))
      original = commit_item(
        pay_date: Date.new(2026, 5, 15),
        reported_tips: 0.0,
        cash_tips_reported: nil,
        overtime_hours: 0.0,
        qualified_overtime_compensation: 0.0
      )

      cls = record_classification(
        source_scope: "payroll_item",
        payroll_item: original,
        cash_tips_reported: 75.0,
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "POS tender reconciliation confirmed $75 cash tips"
      )
      before_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(before_row[:missing_tip_classification]).to be(false)
      expect(box12_amount(before_row, "TP")).to eq(75.0)

      supp_period = create(:pay_period, :committed,
        company: company,
        cycle: "supplemental",
        run_purpose: "correction",
        corrects_pay_period_id: original.pay_period_id,
        start_date: original.pay_period.start_date,
        end_date: original.pay_period.end_date,
        pay_date: Date.new(2026, 5, 22))
      create(:payroll_item,
        company: company,
        pay_period: supp_period,
        employee: employee,
        correction_for_payroll_item_id: original.id,
        gross_pay: 50.0,
        bonus: 50.0,
        reported_tips: 0.0,
        cash_tips_reported: 0.0,
        overtime_hours: 0.0,
        qualified_overtime_compensation: 0.0,
        fit_taxable_wages: 50.0,
        social_security_taxable_wages: 50.0,
        social_security_taxable_tips: 0.0,
        medicare_taxable_wages: 50.0)

      expect(cls.reload.stale?).to be(true)
      after_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(after_row[:missing_tip_classification]).to be(true)
      expect(box12_amount(after_row, "TP")).to be_nil
    end

    it "ties Box 14b codes to the work period that earned the tips so a September qualifying code never satisfies January nonqualifying tips" do
      # January tips (work period Jan 1 - Jan 14, paid Jan 18) under an earlier nonqualifying role (no code yet).
      jan_item = commit_item(
        pay_date: Date.new(2026, 1, 18),
        reported_tips: 300.0,
        cash_tips_reported: nil,
        overtime_hours: 0.0,
        qualified_overtime_compensation: 0.0,
        social_security_taxable_wages: 900.0,
        social_security_taxable_tips: 300.0
      )
      record_classification(
        source_scope: "payroll_item",
        payroll_item: jan_item,
        cash_tips_reported: 300.0,
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "January voluntary cash tips reconciled to POS"
      )

      # Later September transfer to qualifying occupation "101" (effective Sep 1 onward).
      create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(2026, 9, 1))

      # September "101" MUST NOT satisfy Box 14b for January's tips!
      jan_only_report = W2GuAggregator.new(company, 2026).generate
      jan_only_row = jan_only_report[:employees].sole
      expect(jan_only_row[:box14b_tipped_occupation_codes]).to be_empty
      expect(jan_only_row[:missing_box14b_occupation_code]).to be(true)
      expect(jan_only_report[:compliance_issues]).to include("1 tipped employee(s) missing Treasury tipped occupation code")

      # Even if the employee ALSO earns tips in September under "101", January's uncovered tips still block filing!
      commit_item(
        pay_date: Date.new(2026, 9, 18),
        reported_tips: 200.0,
        cash_tips_reported: 200.0,
        overtime_hours: 0.0,
        qualified_overtime_compensation: 0.0,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0
      )
      mixed_uncovered = W2GuAggregator.new(company, 2026).generate
      mixed_row = mixed_uncovered[:employees].sole
      expect(mixed_row[:box14b_tipped_occupation_codes]).to eq([ "101" ])
      expect(mixed_row[:missing_box14b_occupation_code]).to be(true)
      warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: mixed_uncovered).call
      expect(warnings.map { |w| w[:code] }).to include("tipped_occupation_code_missing")

      # Assigning "000" for Jan 1 - Aug 31 covers January's nonqualifying work; Box 14b now carries ["000", "101"] and clears.
      create(:employee_tipped_occupation,
        employee: employee,
        occupation_code: "000",
        effective_from: Date.new(2026, 1, 1),
        effective_to: Date.new(2026, 8, 31))
      covered_report = W2GuAggregator.new(company, 2026).generate
      covered_row = covered_report[:employees].sole
      expect(covered_row[:box14b_tipped_occupation_codes]).to eq(%w[000 101])
      expect(covered_row[:missing_box14b_occupation_code]).to be(false)
      covered_warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: covered_report).call
      expect(covered_warnings.map { |w| w[:code] }).not_to include("tipped_occupation_code_missing")
    end

    it "flags historical balances with standalone OT label, adds disjoint reviewed history to native, and prevents balance/paycheck overlap" do
      fixture = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 6, 18),
        gross_pay: 5_000,
        federal_income_tax: 400,
        social_security_tax: 310,
        medicare_tax: 72.50,
        employer_social_security_tax: 310,
        employer_medicare_tax: 72.50,
        reported_tips: 1_000
      )
      fixture[:balance].update_columns(
        source_breakdown: {
          "earnings_breakdown" => { "Regular" => "3400.00", "PayTip" => "1000.00", "OT" => "600.00" }
        }
      )
      fixture[:paycheck].update_columns(
        earnings_breakdown: [
          { "label" => "Regular", "amount" => "3400.00" },
          { "label" => "PayTip", "amount" => "1000.00" },
          { "label" => "OT", "amount" => "600.00" }
        ],
        hours_breakdown: [ { "label" => "OT", "hours" => "20.0" } ]
      )

      commit_item(
        pay_date: Date.new(2026, 9, 18),
        reported_tips: 300.0,
        cash_tips_reported: 300.0,
        overtime_hours: 4.0,
        qualified_overtime_compensation: 40.0,
        social_security_taxable_wages: 900.0,
        social_security_taxable_tips: 300.0
      )

      before_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(before_row[:missing_tip_classification]).to be(true)
      expect(before_row[:missing_qualified_overtime]).to be(true)
      expect(box12_amount(before_row, "TP")).to eq(300.0)
      expect(box12_amount(before_row, "TT")).to eq(40.0)

      # Classify at the historical_balance level.
      bal_cls = record_classification(
        source_scope: "historical_balance",
        historical_employee_ytd_balance: fixture[:balance],
        cash_tips_reported: 900.0,
        qualified_overtime_compensation: 200.0,
        classification_method: "flsa_workweek_recalculation",
        evidence_reference: "Reconciled Jan-Jun QuickBooks PayTip and OT checks against POS tender and weekly time sheets"
      )

      # Attempting to ALSO add a historical_paycheck classification in the same batch is rejected by model AND DB trigger!
      overlapping = YearEndBox12Classification.new(
        company: company,
        employee: employee,
        tax_year: 2026,
        source_scope: "historical_paycheck",
        historical_paycheck: fixture[:paycheck],
        cash_tips_reported: 100.0,
        classification_method: "source_payroll_review",
        evidence_reference: "Duplicate check attempt",
        reviewed_by: reviewer,
        reviewed_by_name: reviewer.name,
        reviewed_by_email: reviewer.email,
        reviewed_by_role: reviewer.role,
        reviewed_at: Time.current
      )
      expect(overlapping).not_to be_valid
      expect(overlapping.errors.full_messages.join).to include("Cannot mix historical paycheck and historical balance")
      expect { overlapping.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid, /cannot overlap/)

      after_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(after_row[:missing_tip_classification]).to be(false)
      expect(after_row[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(after_row, "TP")).to eq(1_200.0)
      expect(box12_amount(after_row, "TT")).to eq(240.0)

      # Removing balance classification and using paycheck-level classification instead works cleanly without double counting.
      bal_cls.destroy!
      record_classification(
        source_scope: "historical_paycheck",
        historical_paycheck: fixture[:paycheck],
        cash_tips_reported: 850.0,
        qualified_overtime_compensation: 195.0,
        classification_method: "source_payroll_review",
        evidence_reference: "Check-level QB PayTip and OT review"
      )

      check_row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(check_row[:missing_tip_classification]).to be(false)
      expect(check_row[:missing_qualified_overtime]).to be(false)
      expect(box12_amount(check_row, "TP")).to eq(1_150.0)
      expect(box12_amount(check_row, "TT")).to eq(235.0)
    end
  end

  describe "fingerprint invalidation, source-change invalidation, and close-out gate" do
    it "invalidates W2FilingInputsFingerprint when classifications change and invalidates classification approval when underlying sources change" do
      item = commit_item(
        reported_tips: 0.0,
        cash_tips_reported: nil,
        overtime_hours: 4.0,
        qualified_overtime_compensation: nil
      )

      fp_before = W2FilingInputsFingerprint.new(company: company, year: 2026).call

      classification = record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: nil,
        qualified_overtime_compensation: 40.0,
        classification_method: "flsa_workweek_recalculation",
        evidence_reference: "Verified 4 hrs FLSA OT at $20/hr regular rate"
      )

      fp_after_create = W2FilingInputsFingerprint.new(company: company, year: 2026).call
      expect(fp_after_create).not_to eq(fp_before)

      # Changing classification amount invalidates fingerprint.
      classification.update!(qualified_overtime_compensation: 42.0)
      fp_after_update = W2FilingInputsFingerprint.new(company: company, year: 2026).call
      expect(fp_after_update).not_to eq(fp_after_create)

      # Mark W-2 readiness current on fp_after_update.
      readiness = W2FilingReadiness.create!(
        company: company,
        year: 2026,
        status: "filing_ready",
        preflight_fingerprint: fp_after_update,
        ready_fingerprint: fp_after_update,
        marked_ready_at: Time.current,
        marked_ready_by: reviewer
      )
      expect(readiness.current?(fp_after_update)).to be(true)

      # Mutating underlying PayrollItem evidence field invalidates BOTH classification approval and W-2 readiness!
      item.update_columns(overtime_hours: 12.0)
      expect(classification.reload.stale?).to be(true)

      report = W2GuAggregator.new(company, 2026).generate
      row = report[:employees].sole
      expect(row[:missing_qualified_overtime]).to be(true)
      expect(box12_amount(row, "TT")).to be_nil

      fp_after_source_change = W2FilingInputsFingerprint.new(company: company, year: 2026, report: report).call
      expect(fp_after_source_change).not_to eq(fp_after_update)
      expect(readiness.current?(fp_after_source_change)).to be(false)
    end

    it "prevents acknowledge-only warnings from clearing the close-out gate for unreviewed tips or overtime" do
      item = commit_item(
        reported_tips: 150.0,
        cash_tips_reported: nil,
        overtime_hours: 4.0,
        qualified_overtime_compensation: nil,
        social_security_taxable_wages: 1_050.0,
        social_security_taxable_tips: 150.0
      )
      create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(2026, 1, 1))

      report = W2GuAggregator.new(company, 2026).generate
      warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: report).call.index_by { |w| w[:code] }

      expect(warnings.fetch("tip_classification_unreviewed")).to include(kind: "blocker", status: "blocked")
      expect(warnings.fetch("qualified_overtime_unreviewed")).to include(kind: "blocker", status: "blocked")

      # Even if a legacy YearEndAcknowledgement row already exists in the DB with the exact digest, it must NOT clear the gate!
      %w[tip_classification_unreviewed qualified_overtime_unreviewed].each do |code|
        YearEndAcknowledgement.create!(
          company: company,
          tax_year: 2026,
          warning_code: code,
          warning_digest: warnings.fetch(code)[:digest],
          note: "Legacy acknowledgement attempt",
          acknowledged_by: reviewer,
          acknowledged_by_name: reviewer.name,
          acknowledged_by_email: reviewer.email,
          acknowledged_by_role: reviewer.role,
          acknowledged_at: Time.current
        )
      end

      rechecked = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: report).call.index_by { |w| w[:code] }
      expect(rechecked.fetch("tip_classification_unreviewed")).to include(status: "blocked", acknowledgement: nil)
      expect(rechecked.fetch("qualified_overtime_unreviewed")).to include(status: "blocked", acknowledgement: nil)

      # AcknowledgementRecorder refuses both codes.
      expect do
        YearEnd::AcknowledgementRecorder.new(
          company: company, actor: reviewer, tax_year: 2026,
          warning_code: "tip_classification_unreviewed",
          warning_digest: warnings.fetch("tip_classification_unreviewed")[:digest],
          note: "Trying to bypass"
        ).call
      end.to raise_error(ReportValidationError, /must be fixed, not acknowledged/)

      # Recording reviewed Box 12 classification clears BOTH warnings!
      record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 150.0,
        qualified_overtime_compensation: 40.0
      )
      cleared_report = W2GuAggregator.new(company, 2026).generate
      cleared_warnings = YearEnd::JudgmentWarnings.new(company: company, year: 2026, w2_report: cleared_report).call
      expect(cleared_warnings.map { |w| w[:code] }).not_to include("tip_classification_unreviewed", "qualified_overtime_unreviewed")
    end
  end

  describe "EFW2 output end-to-end" do
    it "carries reviewed TP, TT, and Box 14b occupation codes into the 512-byte SSA EFW2 file" do
      create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(2026, 1, 1))
      create(:employee_tipped_occupation, employee: employee, occupation_code: "000", effective_from: Date.new(2026, 6, 1))
      item = commit_item(
        reported_tips: 250.0,
        cash_tips_reported: nil,
        overtime_hours: 6.0,
        qualified_overtime_compensation: nil,
        social_security_taxable_wages: 950.0,
        social_security_taxable_tips: 250.0
      )
      record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 225.50,
        qualified_overtime_compensation: 67.25
      )

      submitter = FilingSubmitter.create!(
        organization: company.organization,
        ein: "66-7654321",
        name: "Cornerstone Practice",
        address_line1: "1 Main St",
        city: "Hagatna",
        state: "GU",
        zip: "96910",
        contact_name: "Practice Lead",
        contact_phone: "6715551234",
        contact_email: "filing@example.com",
        bso_user_id: "ABCDEFGH"
      )

      generator = Efw2W2GuGenerator.new(company: company, year: 2026, submitter: submitter)
      expect(generator.problems).to be_empty

      records = generator.generate.split("\r\n")
      rw = records.find { |r| r.start_with?("RW") }
      ro = records.find { |r| r.start_with?("RO") }
      ru = records.find { |r| r.start_with?("RU") }

      # RO pos 232..242 = Box 12 TP (11 digits, cents), RO pos 243..253 = Box 12 TT (11 digits, cents)
      expect(ro.byteslice(231, 11)).to eq("00000022550")
      expect(ro.byteslice(242, 11)).to eq("00000006725")
      # RU pos 310..324 = Total TP (15 digits, cents), RU pos 325..339 = Total TT (15 digits, cents)
      expect(ru.byteslice(309, 15)).to eq("000000000022550")
      expect(ru.byteslice(324, 15)).to eq("000000000006725")
      # RW pos 490..495 = Box 14b (up to two 3-digit codes, including 000)
      expect(rw.byteslice(489, 6)).to eq("000101")
    end
  end

  describe "tenant-safe references and staged RLS policy" do
    it "rejects cross-company references and stages the company_isolation RLS policy" do
      other_company = create(:company)
      other_employee = create(:employee, company: other_company)
      item = commit_item(reported_tips: 50.0)

      cross_tenant = YearEndBox12Classification.new(
        company: company,
        employee: other_employee,
        tax_year: 2026,
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 50.0,
        classification_method: "pos_tender_reconciliation",
        evidence_reference: "Cross-tenant test",
        reviewed_by: reviewer,
        reviewed_by_name: reviewer.name,
        reviewed_by_email: reviewer.email,
        reviewed_by_role: reviewer.role,
        reviewed_at: Time.current
      )
      expect(cross_tenant).not_to be_valid
      expect { cross_tenant.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid)

      expect(RlsTables::RLS_PROTECTED_TABLES).to include("year_end_box12_classifications")
      status = RlsDatabase.table_status(ApplicationRecord.connection).find { |row| row["table"] == "year_end_box12_classifications" }
      expect(status).to include("policy" => true)
    end
  end
end
