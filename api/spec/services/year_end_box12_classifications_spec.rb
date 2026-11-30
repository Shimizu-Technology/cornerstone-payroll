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

    it "preserves NULL (unresolved) versus reviewed zero (0.00 replacing fallback and clearing gate)" do
      item = commit_item(
        reported_tips: 200.0,
        cash_tips_reported: nil,
        overtime_hours: 4.0,
        qualified_overtime_compensation: nil,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0
      )

      # Review ONLY TP as $0.00 (mandatory service charges); leave TT as NULL.
      classification = record_classification(
        source_scope: "payroll_item",
        payroll_item: item,
        cash_tips_reported: 0.0,
        qualified_overtime_compensation: nil,
        classification_method: "verified_nonqualifying_zero",
        evidence_reference: "Confirmed 18% mandatory banquet service charge; regular wages, not tips"
      )

      expect(classification.cash_tips_reported).to eq(0.to_d)
      expect(classification.qualified_overtime_compensation).to be_nil

      row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(box12_amount(row, "TP")).to be_nil
      expect(row[:missing_tip_classification]).to be(false)
      expect(row[:unresolved_tip_preview]).to be(false)
      expect(row[:missing_qualified_overtime]).to be(true)

      # Now also review TT as $0.00 (non-FLSA contractual daily OT).
      classification.update!(qualified_overtime_compensation: 0.0)
      row = W2GuAggregator.new(company, 2026).generate[:employees].sole
      expect(box12_amount(row, "TT")).to be_nil
      expect(row[:missing_qualified_overtime]).to be(false)
    end
  end

  describe "disjoint historical classifications and OT label matching" do
    it "matches standalone QuickBooks OT labels as well as overtime without false positives" do
      expect(YearEnd::Box12SourceEvidence.overtime_label?("OT")).to be(true)
      expect(YearEnd::Box12SourceEvidence.overtime_label?("Gross pay - OT")).to be(true)
      expect(YearEnd::Box12SourceEvidence.overtime_label?("Overtime Pay")).to be(true)
      expect(YearEnd::Box12SourceEvidence.overtime_label?("Other")).to be(false)
      expect(YearEnd::Box12SourceEvidence.overtime_label?("Total")).to be(false)
      expect(YearEnd::Box12SourceEvidence.overtime_label?("PTO")).to be(false)
      expect(YearEnd::Box12SourceEvidence.overtime_label?("Subtotal")).to be(false)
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
