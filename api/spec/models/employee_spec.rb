require "rails_helper"

RSpec.describe Employee, type: :model do
  describe "QuickBooks configuration review" do
    it "allows only explicitly reviewed filing fields to remain blank after a protected import" do
      employee = build(
        :employee,
        hire_date: nil,
        address_line1: nil,
        city: nil,
        state: nil,
        zip: nil,
        configuration_source: "quickbooks_history",
        configuration_review_status: "needs_review",
        configuration_review_items: [
          {
            "code" => "verify_hire_date",
            "message" => "Confirm hire date",
            "fields" => %w[hire_date]
          },
          {
            "code" => "employee_address_missing",
            "message" => "Confirm employee address",
            "fields" => %w[address_line1 city state zip]
          }
        ]
      )

      expect(employee).to be_valid
    end

    it "does not weaken ordinary employee filing-data validation" do
      employee = build(:employee, hire_date: nil, address_line1: nil)

      expect(employee).not_to be_valid
      expect(employee.errors[:hire_date]).to include("can't be blank")
      expect(employee.errors[:address_line1]).to include("can't be blank")
    end

    it "keeps source-field review items open until a reviewer documents the resolution" do
      employee = create(
        :employee,
        hire_date: nil,
        configuration_source: "quickbooks_history",
        configuration_review_status: "needs_review",
        configuration_review_items: [
          {
            "code" => "verify_hire_date",
            "message" => "Confirm hire date",
            "fields" => %w[hire_date]
          },
          {
            "code" => "legacy_w4_allowances",
            "message" => "Confirm current W-4",
            "fields" => %w[allowances w4_form_version]
          }
        ]
      )

      employee.update!(hire_date: Date.new(2024, 1, 15))

      expect(employee.reload.configuration_review_items.pluck("code")).to eq([ "verify_hire_date", "legacy_w4_allowances" ])
      expect(employee.configuration_review_status).to eq("needs_review")
    end

    it "does not treat entering a value as the same thing as reviewing its source" do
      employee = create(
        :employee,
        hire_date: nil,
        configuration_source: "quickbooks_history",
        configuration_review_status: "needs_review",
        configuration_review_items: [
          {
            "code" => "verify_hire_date",
            "message" => "Confirm hire date",
            "fields" => %w[hire_date]
          }
        ]
      )

      employee.update!(hire_date: Date.new(2024, 1, 15))

      expect(employee.reload.configuration_review_items.pluck("code")).to eq([ "verify_hire_date" ])
      expect(employee.configuration_review_status).to eq("needs_review")
    end

    it "preserves a reviewer's completed status when an unrelated edit resolves nothing" do
      employee = create(
        :employee,
        configuration_source: "quickbooks_history",
        configuration_review_status: "complete",
        configuration_review_items: [
          {
            "code" => "tax_setup_confirmation",
            "message" => "Reviewer completed this manual check",
            "fields" => %w[filing_status]
          }
        ]
      )

      employee.update!(middle_name: "Reviewed")

      expect(employee.reload.configuration_review_status).to eq("complete")
      expect(employee.configuration_review_items.pluck("code")).to eq([ "tax_setup_confirmation" ])
    end

    it "keeps malformed review items and invalid field names on the validation path without executing them" do
      employee = build(
        :employee,
        hire_date: nil,
        configuration_source: "quickbooks_history",
        configuration_review_status: "needs_review",
        configuration_review_items: [
          17,
          {
            "code" => "invalid_source_field",
            "message" => "Invalid source field",
            "fields" => [ "destroy!" ]
          }
        ]
      )

      expect { employee.valid? }.not_to raise_error
      expect(employee.configuration_review_items).to contain_exactly(
        17,
        hash_including("code" => "invalid_source_field", "fields" => [ "destroy!" ])
      )
      expect(employee.errors[:configuration_review_items]).to include("contains an invalid review item")
      expect(employee.errors[:hire_date]).to include("can't be blank")
    end

    it "does not let an unknown or empty-field review item waive required filing data" do
      employee = build(
        :employee,
        hire_date: nil,
        address_line1: nil,
        configuration_source: "quickbooks_history",
        configuration_review_status: "needs_review",
        configuration_review_items: [
          {
            "code" => "unknown_review",
            "message" => "Unknown review",
            "fields" => %w[hire_date]
          },
          {
            "code" => "employee_address_missing",
            "message" => "Address review with no fields",
            "fields" => []
          }
        ]
      )

      expect(employee).not_to be_valid
      expect(employee.errors[:hire_date]).to include("can't be blank")
      expect(employee.errors[:address_line1]).to include("can't be blank")
      expect(employee.configuration_review_items.pluck("code")).to contain_exactly("unknown_review", "employee_address_missing")
    end
  end

  describe "#legal_name" do
    it "adds the suffix in its printed form, even before validation normalizes it" do
      employee = build(:employee, first_name: "Alex", middle_name: nil, last_name: "Testperson", name_suffix: " Jr. ")

      expect(employee.legal_name).to eq("Alex Testperson Jr.")
      employee.name_suffix = " iii "
      expect(employee.legal_name).to eq("Alex Testperson III")
      expect(employee).to be_valid
      expect(employee.name_suffix).to eq("III")
    end
  end

  describe "#active_wage_rates" do
    let!(:company) { create(:company) }
    let!(:department) { create(:department, company: company) }
    let!(:employee) do
      create(:employee,
        company: company,
        department: department,
        employment_type: "hourly",
        pay_rate: 20.00
      )
    end

    let!(:inactive_rate) do
      EmployeeWageRate.create!(
        employee: employee,
        label: "Zulu",
        rate: 18.00,
        is_primary: false,
        active: false
      )
    end
    let!(:secondary_rate) do
      EmployeeWageRate.create!(
        employee: employee,
        label: "Bravo",
        rate: 22.00,
        is_primary: false,
        active: true
      )
    end
    let!(:primary_rate) do
      EmployeeWageRate.create!(
        employee: employee,
        label: "Alpha",
        rate: 25.00,
        is_primary: true,
        active: true
      )
    end

    it "uses the preloaded wage rate association without another query" do
      preloaded_employee = described_class.includes(:employee_wage_rates).find(employee.id)
      sql_queries = []

      callback = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]

        sql_queries << payload[:sql]
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        preloaded_employee.active_wage_rates
      end

      employee_wage_rate_queries = sql_queries.select { |sql| sql.match?(/employee_wage_rates/i) }
      expect(employee_wage_rate_queries).to be_empty
    end

    it "returns active wage rates ordered by primary then label" do
      preloaded_employee = described_class.includes(:employee_wage_rates).find(employee.id)

      expect(preloaded_employee.active_wage_rates.map(&:id)).to eq([
        primary_rate.id,
        secondary_rate.id
      ])
      expect(preloaded_employee.active_wage_rates).not_to include(inactive_rate)
    end
  end

  describe "#primary_wage_rate" do
    let!(:company) { create(:company) }
    let!(:department) { create(:department, company: company) }
    let!(:employee) do
      create(:employee,
        company: company,
        department: department,
        employment_type: "hourly",
        pay_rate: 20.00
      )
    end
    let!(:secondary_rate) do
      EmployeeWageRate.create!(
        employee: employee,
        label: "Bravo",
        rate: 22.00,
        is_primary: false,
        active: true
      )
    end
    let!(:primary_rate) do
      EmployeeWageRate.create!(
        employee: employee,
        label: "Alpha",
        rate: 25.00,
        is_primary: true,
        active: true
      )
    end

    it "returns the primary wage rate when wage rates are preloaded" do
      preloaded_employee = described_class.includes(:employee_wage_rates).find(employee.id)

      expect(preloaded_employee.primary_wage_rate).to eq(primary_rate)
    end
  end

  describe "pay rate normalization" do
    it "rounds pay_rate to cents before validation" do
      employee = build(:employee, pay_rate: 9.987654)

      employee.validate

      expect(employee.pay_rate.to_f).to eq(9.99)
    end

    it "supports legitimate high annual salaries" do
      employee = build(:employee, employment_type: "salary", pay_rate: 5_460_000)

      expect(employee).to be_valid
      expect(employee.pay_rate.to_f).to eq(5_460_000.0)
    end

    it "rejects a pay rate beyond the database precision" do
      employee = build(:employee, pay_rate: 1_000_000_000_000)

      expect(employee).not_to be_valid
      expect(employee.errors[:pay_rate]).to be_present
    end

    it "rounds W-4 monetary fields to cents before validation" do
      employee = build(
        :employee,
        additional_withholding: 14.999,
        w4_dependent_credit: 1234.567,
        w4_step4a_other_income: 99.999,
        w4_step4b_deductions: 88.888
      )

      employee.validate

      expect(employee.additional_withholding.to_f).to eq(15.0)
      expect(employee.w4_dependent_credit.to_f).to eq(1234.57)
      expect(employee.w4_step4a_other_income.to_f).to eq(100.0)
      expect(employee.w4_step4b_deductions.to_f).to eq(88.89)
    end
  end

  describe "recurring payroll adjustments" do
    it "reads employee default adjustments for active adjustment helpers" do
      employee = build(
        :employee,
        default_payroll_adjustments: [
          { "label" => "Rent", "amount" => 150.0, "treatment" => "post_tax_deduction", "active" => true },
          { "label" => "Inactive", "amount" => 25.0, "treatment" => "post_tax_deduction", "active" => false }
        ]
      )

      expect(employee.active_payroll_adjustments.map { |adjustment| adjustment["label"] }).to eq([ "Rent" ])
      expect(employee.payroll_adjustments_total("post_tax_deduction")).to eq(150.0)
    end

    it "copies employee defaults to a payroll item only until that item is explicitly overridden" do
      employee = create(
        :employee,
        default_payroll_adjustments: [
          { "label" => "Recurring Bonus", "amount" => 50.0, "treatment" => "taxable_addition", "active" => true }
        ]
      )
      pay_period = create(:pay_period, company: employee.company)
      item = build(:payroll_item, employee: employee, company: employee.company, pay_period: pay_period, payroll_adjustments: [])

      item.sync_default_payroll_adjustments!(employee)
      expect(item.payroll_adjustments.first["label"]).to eq("Recurring Bonus")
      expect(item).to be_payroll_adjustments_default_snapshot

      item.payroll_adjustments = []
      item.mark_payroll_adjustments_overridden!
      item.sync_default_payroll_adjustments!(employee)
      expect(item.payroll_adjustments).to eq([])
      expect(item).not_to be_payroll_adjustments_default_snapshot
    end

    it "removes recurring additions from a special run while preserving explicit one-time entries" do
      employee = create(
        :employee,
        default_custom_earnings: [ { "label" => "Recurring allowance", "amount" => 80.0 } ],
        default_payroll_adjustments: [
          { "label" => "Recurring reimbursement", "amount" => 40.0, "treatment" => "non_taxable_addition", "active" => true }
        ]
      )
      pay_period = create(
        :pay_period,
        company: employee.company,
        run_purpose: "bonus",
        includes_base_salary: false,
        includes_recurring_items: false
      )
      item = build(
        :payroll_item,
        employee: employee,
        company: employee.company,
        pay_period: pay_period,
        custom_earnings: employee.default_custom_earnings,
        payroll_adjustments: employee.default_payroll_adjustments
      )

      item.sync_default_custom_earnings!(employee)
      item.sync_default_payroll_adjustments!(employee)
      expect(item.custom_earnings).to be_empty
      expect(item.payroll_adjustments).to be_empty

      one_time_earning = { "label" => "One-time award", "amount" => 125.0 }
      one_time_adjustment = { "label" => "One-time repayment", "amount" => 25.0, "treatment" => "post_tax_deduction", "active" => true }
      item.custom_earnings = [ one_time_earning ]
      item.mark_custom_earnings_overridden!
      item.payroll_adjustments = [ one_time_adjustment ]
      item.mark_payroll_adjustments_overridden!

      item.sync_default_custom_earnings!(employee)
      item.sync_default_payroll_adjustments!(employee)
      expect(item.custom_earnings).to eq([ one_time_earning ])
      expect(item.payroll_adjustments).to eq([ one_time_adjustment ])
    end

    it "refreshes a non-overridden payroll item when employee defaults change" do
      employee = create(
        :employee,
        default_payroll_adjustments: [
          { "label" => "Rent reimbursement", "amount" => 150.0, "treatment" => "non_taxable_addition", "active" => true }
        ]
      )
      pay_period = create(:pay_period, :calculated, company: employee.company)
      item = create(
        :payroll_item,
        employee: employee,
        company: employee.company,
        pay_period: pay_period,
        payroll_adjustments: employee.default_payroll_adjustments
      )

      employee.update!(
        default_payroll_adjustments: employee.default_payroll_adjustments + [
          { "label" => "Bonus", "amount" => 1_234.56, "treatment" => "taxable_addition", "active" => true }
        ]
      )
      item.sync_default_payroll_adjustments!(employee)

      expect(item.payroll_adjustments.map { |adjustment| adjustment["label"] }).to contain_exactly(
        "Rent reimbursement",
        "Bonus"
      )
      expect(item).to be_payroll_adjustments_default_snapshot
    end

    it "clears stale defaults from a non-overridden open payroll item" do
      removed_default = { "label" => "Removed default", "amount" => 25.0, "treatment" => "post_tax_deduction", "active" => true }
      employee = create(:employee, default_payroll_adjustments: [ removed_default ])
      pay_period = create(:pay_period, :calculated, company: employee.company)
      item = build(
        :payroll_item,
        employee: employee,
        company: employee.company,
        pay_period: pay_period,
        payroll_adjustments: []
      )
      item.sync_default_payroll_adjustments!(employee)
      item.save!
      employee.update!(default_payroll_adjustments: [])

      item.sync_default_payroll_adjustments!(employee)

      expect(item.payroll_adjustments).to eq([])
    end

    it "preserves an unmarked legacy adjustment that cannot be proven to be an employee default" do
      employee = create(
        :employee,
        default_payroll_adjustments: [
          { "label" => "Current default", "amount" => 75.0, "treatment" => "post_tax_deduction", "active" => true }
        ]
      )
      pay_period = create(:pay_period, :calculated, company: employee.company)
      legacy_manual = { "label" => "Legacy manual", "amount" => 50.0, "treatment" => "post_tax_deduction", "active" => true }
      item = create(
        :payroll_item,
        employee: employee,
        company: employee.company,
        pay_period: pay_period,
        payroll_adjustments: [ legacy_manual ]
      )

      item.sync_default_payroll_adjustments!(employee)

      expect(item.payroll_adjustments).to eq([ legacy_manual ])
      expect(item).not_to be_payroll_adjustments_default_snapshot
    end

    %i[approved committed].each do |state|
      it "does not refresh defaults on a #{state} payroll item" do
        employee = create(
          :employee,
          default_payroll_adjustments: [
            { "label" => "Current default", "amount" => 75.0, "treatment" => "post_tax_deduction", "active" => true }
          ]
        )
        pay_period = create(:pay_period, state, company: employee.company)
        item = build(
          :payroll_item,
          employee: employee,
          company: employee.company,
          pay_period: pay_period,
          payroll_adjustments: [
            { "label" => "Historical snapshot", "amount" => 50.0, "treatment" => "post_tax_deduction", "active" => true }
          ]
        )

        item.sync_default_payroll_adjustments!(employee)

        expect(item.payroll_adjustments).to contain_exactly(include("label" => "Historical snapshot", "amount" => 50.0))
      end
    end
  end

  describe ".needs_contact_details" do
    let(:company) { create(:company) }
    let(:contact) do
      { email: "own@example.com", phone: "+16715550101", address_line1: "100 Marine Corps Dr", city: "Hagatna", state: "GU", zip: "96910" }
    end

    it "treats whitespace-only contact fields as missing, as well as NULL and empty strings" do
      complete = create(:employee, company: company, **contact)
      tab_phone = create(:employee, company: company, **contact, email: "tab@example.com")
      tab_phone.update_column(:phone, "\t")
      newline_city = create(:employee, company: company, **contact, email: "newline@example.com")
      newline_city.update_column(:city, " \n ")
      empty_zip = create(:employee, company: company, **contact, email: "empty@example.com")
      empty_zip.update_column(:zip, "")
      null_email = create(:employee, company: company, **contact, email: nil)

      expect(described_class.where(company: company).needs_contact_details).to contain_exactly(
        tab_phone, newline_city, empty_zip, null_email
      )
      expect(described_class.where(company: company).needs_contact_details).not_to include(complete)
    end

    it "matches a flagged email stored with surrounding whitespace" do
      shared = create(:employee, company: company, **contact)
      shared.update_column(:email, "Shared@Example.com\t")

      expect(described_class.where(company: company).needs_contact_details(flagged_emails: [ "shared@example.com" ])).to eq([ shared ])
    end
  end

  describe "address validation" do
    it "requires filing identity and address fields for new W-2 employees" do
      employee = build(:employee, address_line1: "", city: "", state: "", zip: "")

      expect(employee).not_to be_valid
      expect(employee.errors.attribute_names).to include(:address_line1, :city, :state, :zip)
    end

    it "requires mailing address fields for individual contractors" do
      employee = build(:employee, :contractor, pay_rate: 50.0,
        address_line1: nil, city: nil, state: nil, zip: nil)

      expect(employee).not_to be_valid
      expect(employee.errors.attribute_names).to include(:address_line1, :city, :state, :zip)
    end

    it "allows edits to legacy records with missing personal details" do
      employee = create(:employee)
      employee.update_columns(hire_date: nil, address_line1: nil, city: nil, state: nil, zip: nil)

      employee.first_name = "Updated"

      expect(employee).to be_valid
      expect(employee.save).to be(true)
    end

    %i[hire_date address_line1 city state zip ssn_encrypted].each do |field|
      it "rejects clearing a filled #{field} but saves it when already blank" do
        employee = create(:employee)
        original = employee.public_send(field)
        expect(employee.update(field => "")).to be(false)
        expect(employee.reload.public_send(field)).to eq(original)

        employee.update_columns(field => nil)
        expect(employee.update(field => "", first_name: "Updated")).to be(true)
        expect(employee.reload.first_name).to eq("Updated")
      end
    end

    it "still allows an incomplete legacy record to be terminated" do
      employee = create(:employee)
      employee.update_columns(hire_date: nil, address_line1: nil, city: nil, state: nil, zip: nil)

      expect(employee.update(status: "terminated", termination_date: Date.current)).to be(true)
    end

    it "requires an SSN for individual contractors" do
      employee = build(:employee, :contractor, ssn_encrypted: nil)

      expect(employee).not_to be_valid
      expect(employee.errors[:ssn]).to include("can't be blank")
    end

    it "uses legal business name and EIN instead of SSN for business contractors" do
      employee = build(:employee, :business_contractor)

      expect(employee).to be_valid

      employee.business_name = nil
      employee.contractor_ein = "12-345"

      expect(employee).not_to be_valid
      expect(employee.errors.attribute_names).to include(:business_name, :contractor_ein)
      expect(employee.errors[:contractor_ein]).to include("must contain exactly 9 digits")
    end

    it "does not emit a malformed city/state/zip line when address parts are blank" do
      employee = build(:employee, :contractor, address_line1: nil, address_line2: nil, city: nil, state: nil, zip: nil)

      expect(employee.full_address).to eq("")
    end
  end

  describe "tax classification immutability" do
    it "allows hourly and salary changes within W-2 treatment" do
      employee = create(:employee, employment_type: "hourly")

      employee.assign_attributes(employment_type: "salary", salary_type: "annual", pay_rate: 52_000)

      expect(employee).to be_valid
    end

    it "blocks changing between W-2 and 1099 on the same record" do
      employee = create(:employee, employment_type: "hourly")

      employee.employment_type = "contractor"

      expect(employee).not_to be_valid
      expect(employee.errors[:employment_type]).to include(
        "cannot change between W-2 and 1099 in place; create a new worker record"
      )
    end
  end

  describe "YTD cache usage" do
    let!(:company) { create(:company) }
    let!(:employee) { create(:employee, company: company) }

    it "returns cached pre-period totals without hitting payroll_items again" do
      employee.cache_ytd_values!(
        year: 2026,
        as_of_pay_date: Date.new(2026, 2, 14),
        before_pay_period_id: 123,
        totals: {
          gross_pay: 1000.0,
          net_pay: 800.0,
          withholding_tax: 75.0,
          social_security_tax: 62.0,
          medicare_tax: 14.5,
          additional_withholding: 5.0,
          retirement: 10.0,
          roth_retirement: 6.0,
          insurance: 4.0,
          loans: 3.0
        }
      )

      expect(employee).not_to receive(:payroll_items)

      totals = employee.ytd_totals_before(
        year: 2026,
        pay_date: Date.new(2026, 2, 14),
        pay_period_id: 123
      )

      expect(totals).to include(
        gross_pay: 1000.0,
        net_pay: 800.0,
        withholding_tax: 75.0,
        social_security_tax: 62.0,
        medicare_tax: 14.5
      )
    end

    it "reconstructs legacy Social Security taxable carry-forward from stored tax" do
      AnnualTaxConfig.find_or_initialize_by(tax_year: 2026).tap do |config|
        config.assign_attributes(
          ss_wage_base: 184_500,
          ss_rate: 0.062,
          medicare_rate: 0.0145,
          additional_medicare_rate: 0.009,
          additional_medicare_threshold: 200_000,
          is_active: false
        )
        config.save!
      end
      prior_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 1, 1),
        end_date: Date.new(2026, 1, 14),
        pay_date: Date.new(2026, 1, 16))
      current_period = create(:pay_period,
        company: company,
        start_date: Date.new(2026, 1, 15),
        end_date: Date.new(2026, 1, 28),
        pay_date: Date.new(2026, 1, 30))
      create(:payroll_item,
        employee: employee,
        company: company,
        pay_period: prior_period,
        gross_pay: 1_200.0,
        reported_tips: 200.0,
        social_security_tax: 62.0,
        social_security_taxable_wages: nil,
        social_security_taxable_tips: nil)

      totals = employee.ytd_totals_before(
        year: 2026,
        pay_date: current_period.pay_date,
        pay_period_id: current_period.id
      )

      expect(totals[:social_security_taxable_total]).to eq(1_000.0)
    end
  end

  describe "#refuse_duplicate_contractor_tin!" do
    let(:company) { create(:company) }

    it "raises naming the other contractor record, never the TIN" do
      existing = create(:employee, :business_contractor, company: company, contractor_ein: "98-0000991")
      payee = create(:employee, :business_contractor, company: company, contractor_ein: "98-0000992")
      payee.update_columns(contractor_ein: Employee.find(existing.id).contractor_ein)

      expect { Employee.find(payee.id).refuse_duplicate_contractor_tin! }.to raise_error(ActiveRecord::RecordInvalid) { |error|
        message = error.record.errors[:contractor_ein].join
        expect(message).to include("record ##{existing.id}")
        expect(message).not_to include("0000991")
      }
    end

    it "passes a contractor whose TIN is its own" do
      create(:employee, :business_contractor, company: company, contractor_ein: "98-0000993")
      payee = create(:employee, :business_contractor, company: company, contractor_ein: "98-0000994")

      expect { Employee.find(payee.id).refuse_duplicate_contractor_tin! }.not_to raise_error
    end
  end
end
