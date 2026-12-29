# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollImport::ImportService do
  let(:company) { create(:company) }
  let(:pay_period) { create(:pay_period, company: company) }
  let(:service) { described_class.new(pay_period) }

  it "keeps approval and commit blocked after restoring hours on a stale payroll item" do
    ensure_verified_test_tax_years(2026)
    pay_period.update!(start_date: "2026-11-01", end_date: "2026-11-14", pay_date: "2026-11-20")
    admin_user = create(:user, company: company, role: "admin")
    employee = create(:employee, :hourly, company: company, pay_rate: 30)
    item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company,
      employment_type: "hourly", pay_rate: 20, hours_worked: 10, overtime_hours: 0, holiday_hours: 0, pto_hours: 0,
      calculation_context_snapshot: { PayrollCompensationImpact::RECALCULATION_KEY => true },
      custom_columns_data: { "client_change_evidence" => {
        "kind" => "extra_hours", "baseline_regular_hours" => 8, "applied_regular_hours" => 10,
        "baseline_allocations" => [], "applied_allocations" => [],
        "applied_hours" => { "hours_worked" => "10.0", "overtime_hours" => "0.0", "holiday_hours" => "0.0", "pto_hours" => "0.0" }
      } })

    result = service.apply!(matched: [ { employee_id: employee.id, restore_client_hours_only: true } ])

    expect(result[:errors]).to be_empty
    expect(item.reload).to have_attributes(hours_worked: 8, pay_rate: 20)

    expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(true)
    lifecycle = PayPeriodLifecycleService.new(pay_period: pay_period, actor: admin_user)
    pay_period.update_columns(status: "calculated", calculated_at: Time.current)
    expect { lifecycle.approve! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Recalculate payroll/)
    pay_period.update_columns(status: "approved")
    expect { lifecycle.commit! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Recalculate payroll/)
  end

  it "bulk loads compensation for a 100-person Revel preview" do
    records = 100.times.map do |index|
      employee = create(:employee, company: company, first_name: "Revel", last_name: "Worker#{index}", pay_rate: 18)
      employee.employee_wage_rates.create!(label: "Regular", rate: 18, is_primary: true)
      { employee_name: "#{employee.last_name}, #{employee.first_name}", regular_hours: 8, overtime_hours: 0 }
    end

    queries = compensation_read_queries do
      expect(service.preview(pdf_records: records, excel_records: [])[:matched].size).to eq(100)
    end
    expect(queries.size).to eq(3)
  end

  describe "variable pay absent from source files" do
    let!(:owner) { create(:employee, company: company, employment_type: "salary", salary_type: "variable", pay_rate: 225_000) }

    it "requires an individual reviewed amount with explicit payroll-setup provenance" do
      create(:employee, company: company, employment_type: "salary", salary_type: "variable", status: "inactive")
      create(:employee, employment_type: "salary", salary_type: "variable")
      preview = service.preview(pdf_records: [], excel_records: [])
      expect(preview[:matched]).to contain_exactly(include(employee_id: owner.id, payroll_setup_only: true,
        period_pay_required: true, period_pay_missing: true, current_period_pay: nil, period_pay: nil))
      expect { service.apply!(matched: preview[:matched]) }.to raise_error(ArgumentError, /#{owner.full_name}/)
      expect(pay_period.payroll_items).to be_empty
    end

    it "does not reintroduce an owner already excluded from the pay period" do
      pay_period.pay_period_excluded_employees.create!(employee: owner)
      expect(service.preview(pdf_records: [], excel_records: [])[:matched]).to be_empty
      expect(pay_period.pay_period_excluded_employees.pluck(:employee_id)).to eq([ owner.id ])
    end

    it "leaves out an active owner who is not on this period's roster" do
      owner.update!(hire_date: pay_period.end_date + 1.day)
      preview = service.preview(pdf_records: [], excel_records: [])
      expect(preview[:matched]).to be_empty
      expect { service.apply!(matched: preview[:matched]) }.not_to raise_error
    end

    it "does not add base-salary rows to a special run that excludes base salary" do
      pay_period.update!(includes_base_salary: false)
      expect(service.preview(pdf_records: [], excel_records: [])[:matched]).to be_empty
    end

    it "keeps a single row when the owner already appears in the workbook" do
      preview = service.preview(pdf_records: [], excel_records: [ { employee_id: owner.id, period_pay: 4500.00 } ])
      expect(preview[:matched].length).to eq(1)
      expect(preview[:matched].first).to include(employee_id: owner.id, period_pay: 4500.00)
      expect(preview[:matched].first[:payroll_setup_only]).to be_nil
    end
  end

  # The worker here used to start from 2 saved hours; client hours on a saved paycheck are now refused,
  # so removal is checked for a worker whose only hours came from the client.
  describe "removing previously imported client hours" do
    let!(:worker) { create(:employee, company: company, pay_rate: 35) }
    let!(:job) { create(:employee_wage_rate, employee: worker, rate: 35, label: "Maintenance", is_primary: true) }
    let(:item) { pay_period.payroll_items.find_by!(employee: worker) }

    before do
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |paycheck| paycheck.save! }
      row = { employee_id: worker.id, workbook_only: true, total_tips: 0,
        client_extra_hours: { hours: "68", regular_hours: "68", overtime_hours: "0", employee_wage_rate_id: job.id, rate: "35" },
        client_change_evidence: { kind: "extra_hours", submission_id: 1 } }
      expect(service.apply!(matched: [ row ])[:errors]).to be_empty
      expect(item.hours_worked).to eq(68)
    end

    it "restores workbook-only baseline hours and allocations when the change is skipped or removed" do
      result = service.apply!(matched: [ { employee_id: worker.id, workbook_only: true, total_tips: 0 } ])
      expect(result[:errors]).to be_empty
      expect(item.reload.hours_worked).to eq(0)
      expect(item.wage_rate_hours).to be_empty
      expect(item.custom_columns_data["client_change_evidence"]).to be_nil
    end

    it "refuses removal after a worksheet edit and retains the evidence and saved hours" do
      item.update!(hours_worked: 69)
      evidence = item.custom_columns_data["client_change_evidence"]
      result = service.apply!(matched: [ { employee_id: worker.id, workbook_only: true, total_tips: 0 } ])
      expect(result[:errors].sole[:error]).to include("Reconcile the worksheet hours")
      expect(item.reload.hours_worked).to eq(69)
      expect(item.custom_columns_data["client_change_evidence"]).to eq(evidence)
    end
  end

  describe "recording the hours an import wrote" do
    let!(:worker) { create(:employee, company: company, pay_rate: 20) }

    before { allow_any_instance_of(PayrollItem).to receive(:calculate!) { |paycheck| paycheck.save! } }

    it "does not record hand-entered hours on a workbook-only row as imported, so a later Revel PDF asks first" do
      item = create(:payroll_item, company: company, employee: worker, pay_period: pay_period, pay_rate: 20, hours_worked: 8, import_source: "mosa_revel")

      expect(service.apply!(matched: [ { employee_id: worker.id, workbook_only: true, total_tips: 0 } ])[:errors]).to be_empty

      expect(item.reload.hours_worked).to eq(8)
      expect(item.custom_columns_data["mosa_imported_hours"]).to eq("regular_hours" => "0.0", "overtime_hours" => "0.0")
      edited = PayrollImport::LivePreviewRowState.hand_edited_hours({ "employee_id" => worker.id, "employee_name" => "Worker", "regular_hours" => 10 }, item)
      expect(edited).to include("saved_regular_hours" => "8.0", "source_regular_hours" => "10.0")
    end

    it "keeps the hours an earlier Revel import recorded when a later import is workbook-only" do
      expect(service.apply!(matched: [ { employee_id: worker.id, regular_hours: 40, overtime_hours: 1, total_tips: 0 } ])[:errors]).to be_empty
      item = pay_period.payroll_items.find_by!(employee: worker)
      item.update!(hours_worked: 38)

      expect(service.apply!(matched: [ { employee_id: worker.id, workbook_only: true, total_tips: 0 } ])[:errors]).to be_empty

      expect(item.reload.custom_columns_data["mosa_imported_hours"]).to eq("regular_hours" => "40.0", "overtime_hours" => "1.0")
      edited = PayrollImport::LivePreviewRowState.hand_edited_hours({ "employee_id" => worker.id, "regular_hours" => 42, "overtime_hours" => 1 }, item)
      expect(edited).to include("saved_regular_hours" => "38.0", "source_regular_hours" => "42.0")
    end

    it "falls back to the last applied import's Revel hours for rows imported before hours were recorded" do
      item = create(:payroll_item, company: company, employee: worker, pay_period: pay_period, pay_rate: 20, hours_worked: 36, import_source: "mosa_revel")
      PayrollImportRecord.create!(pay_period: pay_period, status: "applied",
        matched_data: [ { employee_id: worker.id, regular_hours: 40.0, overtime_hours: 0.0 } ])
      applied = PayrollImport::LivePreviewRowState.applied_hours_by_employee(pay_period)
      row = { "employee_id" => worker.id, "regular_hours" => 41, "overtime_hours" => 0 }

      expect(PayrollImport::LivePreviewRowState.hand_edited_hours(row, item, applied_hours: applied))
        .to include("saved_regular_hours" => "36.0", "source_regular_hours" => "41.0")
      item.update!(hours_worked: 40)
      expect(PayrollImport::LivePreviewRowState.hand_edited_hours(row, item, applied_hours: applied)).to be_nil
    end
  end

  # This used to put the client's 68 hours on top of the saved two-job split and restore the split when a
  # corrected send removed them. Client hours on a saved paycheck are now refused, so the split never moves.
  describe "client hours over a saved worksheet split" do
    let!(:worker) { create(:employee, company: company, pay_rate: 35) }
    let!(:maintenance) { create(:employee_wage_rate, employee: worker, rate: 35, label: "Maintenance", is_primary: true) }
    let!(:kitchen) { create(:employee_wage_rate, employee: worker, rate: 18, label: "Kitchen") }

    it "refuses the client's hours and keeps each job's own hours and rate" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |paycheck| paycheck.save! }
      item = create(:payroll_item, company: company, employee: worker, pay_period: pay_period, pay_rate: 35, hours_worked: 5, import_source: "mosa_revel")
      item.wage_rate_hours = [
        { employee_wage_rate_id: maintenance.id, label: "Maintenance", rate: 35.0, regular_hours: 2.0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true },
        { employee_wage_rate_id: kitchen.id, label: "Kitchen", rate: 18.0, regular_hours: 3.0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, active: true }
      ]
      item.save!
      added = { employee_id: worker.id, workbook_only: true, total_tips: 0,
        client_extra_hours: { hours: "68", regular_hours: "68", overtime_hours: "0", employee_wage_rate_id: maintenance.id, rate: "35" },
        client_change_evidence: { kind: "extra_hours", submission_id: 1 } }
      expect(service.apply!(matched: [ added ])[:errors].sole[:error]).to include("already has a paycheck saved on this payroll")
      expect(item.reload.hours_worked).to eq(5)
      expect(item.wage_rate_hours.map { |entry| [ entry["employee_wage_rate_id"], entry["regular_hours"].to_d ] })
        .to contain_exactly([ maintenance.id, 2 ], [ kitchen.id, 3 ])
    end
  end

  describe "#apply!" do
    context "with unreconciled or unsupported Revel hours" do
      let(:worker) { create(:employee, company: company, first_name: "Jordan", last_name: "Fixture") }
      let(:other_worker) { create(:employee, company: company) }
      let(:row) { { employee_id: worker.id, regular_hours: "40.00", overtime_hours: "0.00", total_hours: "40.00" } }

      before { create(:tax_table, tax_year: pay_period.pay_date.year) }

      {
        "double-time hours" => [ { doubletime_hours: "2.25", total_hours: "42.25" }, /2\.25 double-time hours/ ],
        "unaccounted hours" => [ { total_hours: "42.25" }, /2\.25 more hours/ ],
        "double-time pay alone" => [ { doubletime_pay: "67.50" }, /\$67\.50 in double-time pay/ ]
      }.each do |scenario, (fields, message)|
        it "rejects #{scenario} before writing any employee's payroll" do
          expect {
            service.apply!(matched: [ row.merge(employee_id: other_worker.id), row.merge(fields) ])
          }.to raise_error(ArgumentError, message)

          expect(pay_period.payroll_items).to be_empty
          expect(pay_period.reload).to be_draft
        end
      end

      it "allows a one-hundredth-hour variance and skips an excluded row with an hours gap" do
        pay_period.pay_period_excluded_employees.create!(employee: other_worker)
        result = service.apply!(matched: [
          row.merge(total_hours: "40.01"),
          row.merge(employee_id: other_worker.id, total_hours: "42.25")
        ])

        expect(result[:errors]).to be_empty
        expect(result[:skipped]).to contain_exactly(include(employee_id: other_worker.id))
        expect(pay_period.payroll_items.sole).to have_attributes(employee_id: worker.id, hours_worked: BigDecimal("40.00"))
      end
    end

    it "snapshots the delivery method before issuing review so profile edits cannot change imported payroll" do
      employee = create(:employee, company: company, payment_delivery_method: "direct_deposit")
      actor = create(:user, company: company, organization: company.organization)
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.update!(gross_pay: 600, net_pay: 500) }
      results = service.apply!(matched: [ { employee_id: employee.id, regular_hours: 40, total_tips: 0 } ])
      expect(results[:errors]).to be_empty
      item = pay_period.payroll_items.find_by!(employee: employee)
      checksum = pay_period.payroll_review_packages.current.last.calculation_checksum
      EmployeePaymentDefaultService.new(employee: employee, method: "paper_check", actor: actor).call
      expect(item.reload.payment_delivery_method).to eq("direct_deposit")
      expect(PayrollReview::CalculationSnapshot.new(pay_period: pay_period).call[:checksum]).to eq(checksum)
    end

    it "calculates a new imported paycheck for an employee with a default payroll deduction" do
      config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: pay_period.pay_date.year)
      create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
      employee = create(:employee, company: company, pay_rate: 15)
      field = create(:payroll_field_definition, company: company, name: "Health Insurance", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "insurance")
      employee.employee_payroll_fields.create!(payroll_field_definition: field, amount: 105)

      results = service.apply!(matched: [ { employee_id: employee.id, regular_hours: 40, overtime_hours: 0, total_tips: 0 } ])

      expect(results[:errors]).to be_empty
      item = pay_period.payroll_items.find_by!(employee: employee)
      expect(item.company_id).to eq(company.id)
      expect(item.gross_pay).to eq(600)
      expect(item.payroll_item_field_entries.map { |entry| [ entry.label, entry.amount.to_f ] }).to include([ "Health Insurance", 105.0 ])
    end

    it "copies employee recurring payroll adjustments onto MoSa imported payroll items before calculating" do
      employee = create(
        :employee,
        company: company,
        first_name: "Sloane",
        last_name: "Ellis",
        employment_type: "salary",
        salary_type: "variable",
        pay_rate: 120_000.00,
        default_payroll_adjustments: [
          { "label" => "Test taxable bonus", "amount" => 100.0, "treatment" => "taxable_addition", "active" => true },
          { "label" => "Test reimbursement", "amount" => 25.0, "treatment" => "non_taxable_addition", "active" => true },
          { "label" => "Test pre-tax deduction", "amount" => 10.0, "treatment" => "pre_tax_deduction", "active" => true },
          { "label" => "Test rent payment", "amount" => 15.0, "treatment" => "post_tax_deduction", "active" => true }
        ]
      )

      create(:payroll_item, pay_period: pay_period, employee: employee,
        employment_type: "salary", pay_rate: employee.pay_rate, salary_override: 1000, import_source: "mosa_revel")

      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }

      result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            regular_hours: 0,
            overtime_hours: 0,
            total_tips: 0,
            loan_deduction: 200.0
          }
        ]
      )

      expect(result[:errors]).to be_empty
      payroll_item = pay_period.payroll_items.find_by!(employee: employee)
      expect(payroll_item.import_source).to eq("mosa_revel")
      expect(payroll_item.payroll_adjustments).to contain_exactly(
        include("label" => "Test taxable bonus", "amount" => 100.0, "treatment" => "taxable_addition"),
        include("label" => "Test reimbursement", "amount" => 25.0, "treatment" => "non_taxable_addition"),
        include("label" => "Test pre-tax deduction", "amount" => 10.0, "treatment" => "pre_tax_deduction"),
        include("label" => "Test rent payment", "amount" => 15.0, "treatment" => "post_tax_deduction")
      )
    end

    it "applies separate owner period pay and typed one-time components with source evidence" do
      employee = create(
        :employee,
        company: company,
        first_name: "Mo",
        last_name: "Owner",
        employment_type: "salary",
        salary_type: "variable",
        pay_rate: 0
      )
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }

      result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            regular_hours: 0,
            overtime_hours: 0,
            total_tips: 0,
            period_pay: 9_000,
            period_pay_evidence: {
              scope: "THIS EMPLOYEE ONLY",
              effective_pay_date: pay_period.pay_date.iso8601,
              source: "Approved owner instruction"
            },
            payroll_components: [
              {
                component_type: "REIMBURSEMENT",
                label: "Travel reimbursement",
                amount: 150,
                kind: "addition",
                tax_treatment: "non_taxable_addition",
                category: "reimbursement",
                effective_pay_date: pay_period.pay_date.iso8601,
                source: "Approved receipt"
              },
              {
                component_type: "POST-TAX DEDUCTION",
                label: "Uniform repayment",
                amount: 20,
                kind: "deduction",
                tax_treatment: "post_tax_deduction",
                category: "other",
                payee_name: "MoSa",
                effective_pay_date: pay_period.pay_date.iso8601,
                source: "Signed instruction"
              }
            ]
          }
        ]
      )

      expect(result[:errors]).to be_empty
      payroll_item = pay_period.payroll_items.find_by!(employee: employee)
      expect(payroll_item.salary_override).to eq(9_000.to_d)
      expect(payroll_item.custom_columns_data.fetch("period_pay_evidence")).to include(
        "scope" => "THIS EMPLOYEE ONLY",
        "amount" => "9000.0",
        "source" => "Approved owner instruction",
        "employee_id" => employee.id
      )
      expect(payroll_item.payroll_item_field_entries).to contain_exactly(
        have_attributes(label: "Travel reimbursement", amount: 150.to_d, tax_treatment: "non_taxable_addition", source: "import"),
        have_attributes(label: "Uniform repayment", amount: 20.to_d, tax_treatment: "post_tax_deduction", source: "import")
      )
      expect(payroll_item.payroll_item_field_entries.find_by!(label: "Uniform repayment").metadata).to include("payee_name" => "MoSa", "source" => "Signed instruction")
    end

    it "rejects workbook period pay for a fixed-pay employee" do
      employee = create(:employee, company: company, employment_type: "salary", salary_type: "per_period", pay_rate: 1_000)

      result = service.apply!(
        matched: [ { employee_id: employee.id, period_pay: 9_000, total_tips: 0 } ]
      )

      expect(result[:success]).to be_empty
      expect(result[:errors].first[:error]).to include("only allowed for variable-pay salary employees")
      expect(pay_period.payroll_items.where(employee: employee)).to be_empty
    end

    it "does not reuse period pay evidence from a replaced change workbook" do
      employee = create(
        :employee,
        company: company,
        employment_type: "salary",
        salary_type: "variable",
        pay_rate: 0
      )
      existing = create(
        :payroll_item,
        pay_period: pay_period,
        employee: employee,
        employment_type: "salary",
        pay_rate: 0,
        salary_override: 9_000,
        import_source: "mosa_revel",
        custom_columns_data: {
          "period_pay_evidence" => {
            "amount" => "9000.0",
            "source_type" => "mosa_change_workbook"
          }
        }
      )

      expect {
        service.apply!(matched: [ { employee_id: employee.id, regular_hours: 0, overtime_hours: 0, total_tips: 0 } ])
      }.to raise_error(ArgumentError, /Enter Pay this period/)
      expect(existing.reload.salary_override).to eq(9_000.to_d)
    end

    [ nil, BigDecimal("0.00") ].each do |replacement_amount|
      label = replacement_amount.nil? ? "omitted" : "zero"

      it "clears workbook period pay when a replacement value is #{label}" do
        pay_period.update!(includes_base_salary: false)
        employee = create(
          :employee,
          company: company,
          employment_type: "salary",
          salary_type: "variable",
          pay_rate: 0
        )
        existing = create(
          :payroll_item,
          pay_period: pay_period,
          employee: employee,
          employment_type: "salary",
          pay_rate: 0,
          salary_override: BigDecimal("9000.00"),
          import_source: "mosa_revel",
          custom_columns_data: {
            "period_pay_evidence" => {
              "amount" => "9000.0",
              "source_type" => "mosa_change_workbook"
            }
          }
        )
        allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }
        row = { employee_id: employee.id, total_tips: BigDecimal("0.00") }
        row[:period_pay] = replacement_amount unless replacement_amount.nil?

        result = service.apply!(matched: [ row ])

        expect(result[:errors]).to be_empty
        expect(existing.reload.salary_override).to be_nil
        expect(existing.custom_columns_data).not_to have_key("period_pay_evidence")
      end
    end

    context "when replacing imported one-time components" do
      let(:employee) do
        create(:employee, company: company, first_name: "Jordan", last_name: "Fixture",
          employment_type: "hourly", pay_rate: BigDecimal("20.00"))
      end
      let(:reimbursement) do
        {
          component_type: "REIMBURSEMENT", label: "Travel reimbursement", amount: BigDecimal("25.00"),
          kind: "addition", tax_treatment: "non_taxable_addition", category: "reimbursement",
          effective_pay_date: pay_period.pay_date.iso8601, source: "Approved receipt"
        }
      end

      before { create(:tax_table, tax_year: pay_period.pay_date.year) }

      def apply_components(*components)
        result = service.apply!(matched: [
          { employee_id: employee.id, regular_hours: BigDecimal("10.00"), payroll_components: components }
        ])
        expect(result[:errors]).to be_empty
        expect(result[:success]).to contain_exactly(include(employee_id: employee.id))
        pay_period.payroll_items.find_by!(employee: employee)
      end

      it "recalculates with one entry when the same label is imported again" do
        item = apply_components(reimbursement)
        previous = item.payroll_item_field_entries.sole

        item = apply_components(reimbursement.merge(amount: BigDecimal("50.00")))

        expect(item.payroll_item_field_entries.sole).to have_attributes(label: "Travel reimbursement",
          amount: BigDecimal("50.00"), source: "import")
        expect(PayrollItemFieldEntry.exists?(previous.id)).to be(false)
        expect(item.payroll_item_earnings.where(category: "non_taxable")).to contain_exactly(
          have_attributes(label: "Travel reimbursement", amount: BigDecimal("50.00"))
        )
        expect(item.net_pay).to eq(BigDecimal("234.70"))
      end

      it "removes an omitted reimbursement from net pay and earnings while keeping a manual entry" do
        item = apply_components(reimbursement)
        expect(item.net_pay).to eq(BigDecimal("209.70"))
        manual = item.payroll_item_field_entries.create!(
          label: "Manual supplies reimbursement", amount: BigDecimal("10.00"),
          kind: "addition", tax_treatment: "non_taxable_addition", category: "reimbursement",
          source: "manual", employee_paid: true
        )

        item = apply_components

        expect(item.payroll_item_field_entries).to contain_exactly(manual)
        expect(manual.reload.amount).to eq(BigDecimal("10.00"))
        expect(item).to have_attributes(gross_pay: BigDecimal("200.00"), withholding_tax: BigDecimal("0.00"),
          social_security_tax: BigDecimal("12.40"), medicare_tax: BigDecimal("2.90"), net_pay: BigDecimal("194.70"))
        expect(item.payroll_item_earnings).to contain_exactly(
          have_attributes(label: "Regular Pay", amount: BigDecimal("200.00")),
          have_attributes(label: "Manual supplies reimbursement", amount: BigDecimal("10.00"))
        )
      end

      it "removes an omitted taxable bonus from gross pay, taxes, net pay and earnings" do
        bonus = {
          component_type: "BONUS", label: "Launch bonus", amount: BigDecimal("40.00"),
          kind: "addition", tax_treatment: "taxable_addition", category: "other",
          effective_pay_date: pay_period.pay_date.iso8601, source: "Approved bonus"
        }
        item = apply_components(bonus)
        expect(item).to have_attributes(gross_pay: BigDecimal("240.00"), social_security_tax: BigDecimal("14.88"),
          medicare_tax: BigDecimal("3.48"), net_pay: BigDecimal("221.64"))

        item = apply_components

        expect(item.payroll_item_field_entries).to be_empty
        expect(item).to have_attributes(gross_pay: BigDecimal("200.00"), withholding_tax: BigDecimal("0.00"),
          social_security_tax: BigDecimal("12.40"), medicare_tax: BigDecimal("2.90"), net_pay: BigDecimal("184.70"))
        expect(item.payroll_item_earnings).to contain_exactly(
          have_attributes(label: "Regular Pay", amount: BigDecimal("200.00"))
        )
      end

      it "rebuilds a post-tax deduction and its itemized deduction with the replacement amount" do
        deduction = {
          component_type: "POST-TAX DEDUCTION", label: "Uniform repayment", amount: BigDecimal("20.00"),
          kind: "deduction", tax_treatment: "post_tax_deduction", category: "other",
          payee_name: "Fixture Company", effective_pay_date: pay_period.pay_date.iso8601, source: "Signed instruction"
        }
        item = apply_components(deduction)
        expect(item.net_pay).to eq(BigDecimal("164.70"))

        item = apply_components(deduction.merge(amount: BigDecimal("35.00")))

        expect(item.payroll_item_field_entries.sole).to have_attributes(label: "Uniform repayment",
          amount: BigDecimal("35.00"), tax_treatment: "post_tax_deduction", source: "import")
        expect(item.payroll_item_deductions.where(category: "post_tax")).to contain_exactly(
          have_attributes(label: "Uniform repayment", amount: BigDecimal("35.00"))
        )
        expect(item).to have_attributes(gross_pay: BigDecimal("200.00"), withholding_tax: BigDecimal("0.00"),
          social_security_tax: BigDecimal("12.40"), medicare_tax: BigDecimal("2.90"), net_pay: BigDecimal("149.70"))
      end
    end

    it "preserves existing imported components when a replacement component is invalid" do
      employee = create(:employee, company: company, employment_type: "hourly", pay_rate: 20)
      payroll_item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 20,
        import_source: "mosa_revel"
      )
      existing = payroll_item.payroll_item_field_entries.create!(
        label: "Approved reimbursement",
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        category: "reimbursement",
        amount: BigDecimal("75.00"),
        employee_paid: true,
        employer_paid: false,
        source: "import"
      )

      result = service.apply!(matched: [
        {
          employee_id: employee.id,
          total_tips: BigDecimal("0.00"),
          payroll_components: [
            {
              component_type: "REIMBURSEMENT",
              label: "Invalid replacement",
              amount: BigDecimal("-10.00"),
              kind: "addition",
              tax_treatment: "non_taxable_addition",
              category: "reimbursement"
            }
          ]
        }
      ])

      expect(result[:errors].first[:error]).to match(/must be positive/i)
      expect(existing.reload).to be_persisted
      expect(payroll_item.payroll_item_field_entries.where(source: "import").pluck(:label)).to eq([ "Approved reimbursement" ])
    end

    it "rolls back a valid component replacement when payroll calculation fails" do
      employee = create(:employee, company: company, employment_type: "hourly", pay_rate: 20)
      payroll_item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 20,
        import_source: "mosa_revel"
      )
      existing = payroll_item.payroll_item_field_entries.create!(
        label: "Approved reimbursement",
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        category: "reimbursement",
        amount: BigDecimal("75.00"),
        employee_paid: true,
        employer_paid: false,
        source: "import"
      )
      allow_any_instance_of(PayrollItem).to receive(:calculate!).and_raise(ArgumentError, "Calculation stopped")

      result = service.apply!(matched: [
        {
          employee_id: employee.id,
          total_tips: BigDecimal("0.00"),
          payroll_components: [
            {
              component_type: "REIMBURSEMENT",
              label: "Replacement reimbursement",
              amount: BigDecimal("100.00"),
              kind: "addition",
              tax_treatment: "non_taxable_addition",
              category: "reimbursement",
              effective_pay_date: pay_period.pay_date.iso8601,
              source: "Approved receipt"
            }
          ]
        }
      ])

      expect(result[:errors].first[:error]).to eq("Calculation stopped")
      expect(existing.reload).to be_persisted
      expect(payroll_item.payroll_item_field_entries.where(source: "import").pluck(:label)).to eq([ "Approved reimbursement" ])
    end

    it "can import Excel tips as already-paid tip offsets for daily tip clients" do
      employee = create(
        :employee,
        company: company,
        first_name: "Tina",
        last_name: "Tips",
        employment_type: "hourly",
        pay_rate: 10.0
      )

      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }

      result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            regular_hours: 40,
            overtime_hours: 0,
            total_tips: 75.0
          }
        ],
        tips_paid_out_from_tips: true
      )

      expect(result[:errors]).to be_empty
      payroll_item = pay_period.payroll_items.find_by!(employee: employee)
      expect(payroll_item.reported_tips).to eq(75.0)
      expect(payroll_item.tips_paid_out).to eq(75.0)
    end

    it "uses the legacy workbook-level tip setting when the per-employee answer is blank" do
      employee = create(:employee, company: company, employment_type: "hourly", pay_rate: 10.0)
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }

      result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            regular_hours: 40,
            overtime_hours: 0,
            total_tips: 75.0,
            tips_already_paid: nil
          }
        ],
        tips_paid_out_from_tips: true
      )

      expect(result[:errors]).to be_empty
      expect(pay_period.payroll_items.find_by!(employee: employee).tips_paid_out).to eq(75.0)
    end

    it "lets an explicit per-employee answer override the legacy workbook-level tip setting" do
      employee = create(:employee, company: company, employment_type: "hourly", pay_rate: 10.0)
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }

      result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            regular_hours: 40,
            overtime_hours: 0,
            total_tips: 75.0,
            tips_already_paid: false
          }
        ],
        tips_paid_out_from_tips: true
      )

      expect(result[:errors]).to be_empty
      expect(pay_period.payroll_items.find_by!(employee: employee).tips_paid_out).to eq(0.0)
    end

    it "replaces a hand-entered row only for the people staff confirmed" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }
      confirmed = create(:employee, company: company, employment_type: "hourly", pay_rate: 10.0)
      other = create(:employee, company: company, employment_type: "hourly", pay_rate: 10.0)
      [ confirmed, other ].each { |employee| create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 12) }
      rows = [ confirmed, other ].map { |employee| { employee_id: employee.id, regular_hours: 30, overtime_hours: 0 } }

      actor = create(:user, company: company)
      review = described_class.new(pay_period, actor: actor)
      result = review.apply!(matched: rows, force_overwrite: true, overwrite_employee_ids: [ confirmed.id ])

      expect(result[:errors].map { |error| error[:employee_id] }).to eq([ other.id ])
      expect(pay_period.payroll_items.find_by!(employee: confirmed).hours_worked).to eq(30)
      expect(pay_period.payroll_items.find_by!(employee: other).hours_worked).to eq(12)
      event = AuditLog.find_by!(action: "payroll_hours.choose_source")
      expect(event.user_id).to eq(actor.id)
      expect(event.metadata).to include("saved_source" => "manual", "incoming_source" => "mosa_revel", "choice" => "replace")
    end

    it "clears stale paid-out tip offsets when a re-import no longer marks tips as paid out" do
      employee = create(
        :employee,
        company: company,
        first_name: "Rita",
        last_name: "Reimport",
        employment_type: "hourly",
        pay_rate: 10.0
      )

      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }

      first_result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            regular_hours: 40,
            overtime_hours: 0,
            total_tips: 100.0
          }
        ],
        tips_paid_out_from_tips: true
      )
      expect(first_result[:errors]).to be_empty

      second_result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            regular_hours: 40,
            overtime_hours: 0,
            total_tips: 40.0
          }
        ],
        force_overwrite: true,
        tips_paid_out_from_tips: false
      )

      expect(second_result[:errors]).to be_empty
      payroll_item = pay_period.payroll_items.find_by!(employee: employee)
      expect(payroll_item.reported_tips).to eq(40.0)
      expect(payroll_item.tips_paid_out).to eq(0.0)
    end
  end

  describe "#preview" do
    it "routes a reconciled recurring workbook amount through the named ledger instead of a direct scalar" do
      employee = create(:employee, company: company, first_name: "Mo", last_name: "Owner")
      deduction_type = DeductionType.create!(company: company, name: "Owner recurring repayment", category: "post_tax", sub_category: "loan")
      loan = EmployeeLoan.create!(
        company: company,
        employee: employee,
        deduction_type: deduction_type,
        name: "Owner recurring repayment",
        tracking_mode: "recurring_no_balance",
        payment_amount: 50,
        first_deduction_date: pay_period.pay_date
      )
      employee.employee_deductions.create!(deduction_type: deduction_type, amount: 50, active: true)

      result = service.preview(
        pdf_records: [ { employee_name: "Owner, Mo", regular_hours: 0 } ],
        excel_records: [ { employee_id: employee.id, loan_deduction: 50, recurring_loan_deduction: 50 } ]
      )

      expect(result[:can_apply]).to be(true)
      expect(result[:matched]).to contain_exactly(include(
        employee_id: employee.id,
        loan_deduction: 0.0,
        loan_reconciliation_errors: [],
        loan_reconciliation_matches: [ include(employee_loan_id: loan.id, amount: 50.to_d) ]
      ))
    end

    it "deducts a legacy one-time loan amount directly when no named ledger exists" do
      employee = create(:employee, company: company, first_name: "Sloane", last_name: "Owner")

      result = service.preview(
        pdf_records: [ { employee_name: "Owner, Sloane", regular_hours: 0 } ],
        excel_records: [ { employee_id: employee.id, loan_deduction: 50, recurring_loan_deduction: 50 } ]
      )

      expect(result[:can_apply]).to be(true)
      expect(result[:matched].first).to include(loan_deduction: 50.0, loan_reconciliation_errors: [], loan_reconciliation_matches: [])
    end

    it "uses a separate workbook amount as the variable employee's period pay" do
      employee = create(
        :employee,
        company: company,
        first_name: "Sloan",
        last_name: "Owner",
        employment_type: "salary",
        salary_type: "variable",
        pay_rate: 0
      )

      result = service.preview(
        pdf_records: [ { employee_name: "Owner, Sloan", regular_hours: 0 } ],
        excel_records: [ { employee_id: employee.id, period_pay: 8_500, period_pay_evidence: { source: "Owner instruction" } } ]
      )

      expect(result[:can_apply]).to be(true)
      expect(result[:matched]).to contain_exactly(include(
        employee_id: employee.id,
        period_pay: 8_500,
        period_pay_evidence: { source: "Owner instruction" },
        current_period_pay: "8500.0",
        period_pay_source: "change_workbook",
        period_pay_missing: false
      ))
    end

    it "keeps a generated one-payroll deduction available when no named loan is due" do
      employee = create(:employee, company: company, first_name: "Avery", last_name: "Example")

      result = service.preview(
        pdf_records: [ { employee_name: "Example, Avery", regular_hours: 40 } ],
        excel_records: [ { employee_id: employee.id, loan_deduction: 20, one_payroll_deduction: 20 } ]
      )

      expect(result[:can_apply]).to be(true)
      expect(result[:matched]).to contain_exactly(include(loan_deduction: 20.0, loan_reconciliation_errors: []))
    end

    it "never resolves a stable employee ID from another client" do
      create(:employee, company: company, first_name: "Avery", last_name: "Example")
      other_employee = create(:employee, company: create(:company), first_name: "Outside", last_name: "Worker")

      result = service.preview(
        pdf_records: [],
        excel_records: [
          { employee_id: other_employee.id, employee_name: other_employee.full_name, total_tips: 50.0 }
        ]
      )

      expect(result[:matched]).to be_empty
      expect(result[:unmatched_excel_names]).to eq([ other_employee.full_name ])
      expect(result[:can_apply]).to be(false)
    end

    it "merges excel rows that fuzzy-match to the same employee" do
      employee = create(:employee, company: company, first_name: "Jane", last_name: "Doe")
      matcher = instance_double(PayrollImport::NameMatcher)

      allow(PayrollImport::NameMatcher).to receive(:new).and_return(matcher)
      allow(matcher).to receive(:match_excel_name).and_return({ employee_id: employee.id })

      result = service.preview(
        pdf_records: [],
        excel_records: [
          {
            first_name: "Jane", last_name: "Doe", total_tips: 10.0, tips_foh: 10.0,
            loan_deduction: 5.0, recurring_loan_deduction: 5.0, tip_pool: "foh"
          },
          {
            first_name: "J", last_name: "Doe", total_tips: 7.5, tips_boh: 7.5,
            loan_deduction: 2.5, installment_beginning_balance: 20.0,
            installment_new_amount: 5.0, installment_payment: 2.5,
            installment_estimated_ending_balance: 22.5, tip_pool: "boh"
          },
          {
            first_name: "Jane", last_name: "D.", total_tips: 0.0,
            loan_deduction: 1.5, installment_beginning_balance: 15.0,
            installment_new_amount: 2.0, installment_payment: 1.5,
            installment_estimated_ending_balance: 15.5
          }
        ]
      )

      expect(result[:matched]).to contain_exactly(
        include(
          employee_id: employee.id,
          total_tips: 17.5,
          tips_boh: 7.5,
          tips_foh: 10.0,
          loan_deduction: 9.0,
          recurring_loan_deduction: 5.0,
          installment_beginning_balance: 20.0,
          installment_new_amount: 7.0,
          installment_payment: 4.0,
          installment_estimated_ending_balance: 22.5,
          tip_pool: "mixed"
        )
      )
    end

    it "accounts for unmatched workbook rows instead of silently discarding their money" do
      create(:employee, company: company, first_name: "Avery", last_name: "Example")

      result = service.preview(
        pdf_records: [
          {
            employee_name: "Example, Avery",
            regular_hours: 40.0,
            overtime_hours: 2.0,
            regular_pay: 4_000.0,
            overtime_pay: 500.0,
            total_pay: 4_500.0
          }
        ],
        excel_records: [
          { first_name: "Missing", last_name: "Worker", total_tips: 117.50, loan_deduction: 123.50 }
        ]
      )

      expect(result).to include(
        unmatched_pdf_names: [],
        unmatched_excel_names: [ "Missing Worker" ],
        can_apply: false
      )
      expect(result[:matched].first).not_to include(:regular_pay, :overtime_pay, :total_pay)
      expect(result[:matched].first).to include(regular_hours: 40.0, overtime_hours: 2.0)
    end

    it "flags suggested typo matches for explicit review while keeping every source row" do
      employee = create(:employee, company: company, first_name: "Riley", last_name: "Marlowe")

      result = service.preview(
        pdf_records: [ { employee_name: "Malrowe, Riley", regular_hours: 37.5 } ],
        excel_records: [ { first_name: "Riley", last_name: "Malrowe", total_tips: 117.50 } ]
      )

      expect(result).to include(
        unmatched_pdf_names: [],
        unmatched_excel_names: [],
        can_apply: true
      )
      expect(result[:matched]).to contain_exactly(include(employee_id: employee.id, total_tips: 117.50))
      expect(result[:low_confidence_matches]).to contain_exactly(
        include(source: "Tips/loans workbook", source_name: "Riley Malrowe", employee_id: employee.id),
        include(source: "Revel hours", source_name: "Malrowe, Riley", employee_id: employee.id)
      )
    end

    it "blocks duplicate source rows that resolve to one employee" do
      employee = create(:employee, company: company, first_name: "Avery", last_name: "Example")

      result = service.preview(
        pdf_records: [
          { employee_name: "Example, Avery", regular_hours: 20.0 },
          { employee_name: "Example, Avery J.", regular_hours: 20.0 }
        ],
        excel_records: []
      )

      expect(result[:can_apply]).to be(false)
      expect(result[:duplicate_employee_matches]).to contain_exactly(
        employee_id: employee.id,
        employee_name: employee.full_name,
        source_names: [ "Example, Avery", "Example, Avery J." ]
      )
    end
  end

  describe "workbook-only client extra hours with newly added second wage rate" do
    it "refuses the row because the paycheck was saved before the client's hours, and saves nothing" do
      employee = create(:employee, company: company, first_name: "Employee", last_name: "01", pay_rate: 35.00)
      rate_35 = employee.employee_wage_rates.find_by(is_primary: true) ||
        employee.employee_wage_rates.create!(label: "Primary", rate: 35.00, is_primary: true, active: true)
      rev1_allocations = [
        {
          "employee_wage_rate_id" => rate_35.id,
          "label" => rate_35.label,
          "rate" => 35.0,
          "regular_hours" => 44.5,
          "overtime_hours" => 0.0,
          "holiday_hours" => 0.0,
          "pto_hours" => 0.0,
          "active" => true,
          "is_primary" => true
        }
      ]
      item = create(
        :payroll_item,
        company: company,
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 35.00,
        hours_worked: 44.50,
        overtime_hours: 0.00,
        import_source: "mosa_revel",
        custom_columns_data: {
          "wage_rate_hours" => rev1_allocations,
          "client_change_evidence" => {
            "kind" => "extra_hours",
            "submission_id" => 1,
            "baseline_regular_hours" => "40.0",
            "baseline_allocations" => [],
            "applied_regular_hours" => "44.5",
            "applied_allocations" => rev1_allocations,
            "applied_hours" => {
              "hours_worked" => "44.5",
              "overtime_hours" => "0.0",
              "holiday_hours" => "0.0",
              "pto_hours" => "0.0"
            }
          }
        }
      )

      # Newly active $42/hr job selected on the next revision
      rate_42 = employee.employee_wage_rates.create!(label: "Specialty", rate: 42.00, is_primary: false, active: true)

      result = service.apply!(
        matched: [
          {
            employee_id: employee.id,
            workbook_only: true,
            selected_wage_rate_id: rate_42.id,
            client_extra_hours: { hours: "4.5", regular_hours: "4.5", overtime_hours: "0", employee_wage_rate_id: rate_35.id, rate: "35.0" },
            client_change_evidence: { kind: "extra_hours", submission_id: 2, reviewed_value: "4.5" }
          }
        ]
      )

      expect(result[:success]).to be_empty
      # This used to stop with "Choose a saved job for the existing hours". The paycheck was saved before the
      # client's first hours, so the row is now refused before any job is chosen.
      expect(result[:errors].sole[:error]).to eq("Employee 01 already has a paycheck saved on this payroll. Add these hours there by hand, or decline with a reason.")

      item.reload
      expect(item.hours_worked).to eq(BigDecimal("44.50"))
      expect(item.wage_rate_hours).to eq(rev1_allocations)
    end
  end
end
