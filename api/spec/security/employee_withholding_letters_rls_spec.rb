# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Withholding letter database protections", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }

  def fixture(company, sequence)
    TenantScope.with_company(company.id) do
      employee = create(:employee, company: company, first_name: "Demo", last_name: "Cedar", ssn_encrypted: "900-70-041#{sequence}")
      actor = create(:user, company: company, organization: company.organization)
      letter = EmployeeWithholdingLetter.create!(company: company, employee: employee, recorded_by: actor,
        agency: "irs", letter_type: "release", outcome: "election_appended", reference: "TEST-RELEASE",
        letter_date: Date.new(2026, 1, 1), received_on: Date.new(2026, 1, 2), begin_on: Date.new(2026, 1, 4),
        effective_on: Date.new(2026, 1, 4))
      [ employee, letter ]
    end
  end

  it "rejects cross-company rows and protects evidence at the database" do
    companies = TenantScope.as_system(reason: "Create test companies") { create_list(:company, 2) }
    employee, letter = fixture(companies.first, 1)
    other, foreign = fixture(companies.last, 2)
    enforce_as_runtime_role!

    TenantScope.with_company(employee.company_id) do
      expect(EmployeeWithholdingLetter.ids).to eq([ letter.id ])
      expect(EmployeeWithholdingLetter.where(id: foreign.id).delete_all).to eq(0)
      expect do
        EmployeeWithholdingLetter.transaction(requires_new: true) do
          EmployeeWithholdingLetter.insert_all!([ foreign.attributes.except("id") ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)

      expect do
        EmployeeWithholdingLetter.transaction(requires_new: true) do
          EmployeeWithholdingLetter.where(id: letter.id).update_all(reference: "TEST-CHANGE")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end
    TenantScope.with_company(other.company_id) { expect(EmployeeWithholdingLetter.ids).to eq([ foreign.id ]) }
  end

  it "rejects a same-company wrong-worker election link and truncation" do
    company = TenantScope.as_system(reason: "Create test company") { create(:company) }
    employee, letter = fixture(company, 1)
    other, = fixture(company, 2)
    TenantScope.with_company(company.id) do
      expect do
        EmployeeW4Election.transaction(requires_new: true) do
          EmployeeW4Election.insert_all!([ EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
            company_id: company.id, employee_id: other.id, source: "agency_release", reason: "Synthetic release",
            employee_withholding_letter_id: letter.id, effective_on: letter.effective_on
          ) ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_w4_elections_withholding_letter/)
      expect do
        EmployeeW4Election.transaction(requires_new: true) do
          EmployeeW4Election.insert_all!([ EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
            company_id: company.id, employee_id: employee.id, source: "agency_lock_in", reason: "Synthetic wrong type",
            employee_withholding_letter_id: letter.id, effective_on: letter.effective_on,
            received_on: letter.received_on, receipt_method: "agency_letter"
          ) ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /does not match its letter/)
      expect do
        EmployeeWithholdingLetter.transaction(requires_new: true) { connection.execute("TRUNCATE employee_withholding_letters CASCADE") }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect(employee.employee_withholding_letters.ids).to eq([ letter.id ])
    end
  end
end
