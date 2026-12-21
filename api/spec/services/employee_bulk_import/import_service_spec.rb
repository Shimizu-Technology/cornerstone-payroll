# frozen_string_literal: true

require "rails_helper"
require "csv"
require "support/log_capture"

RSpec.describe EmployeeBulkImport::ImportService, type: :service do
  include LogCapture
  subject(:service) { described_class.new(create(:company)) }

  let(:complete_row) do
    {
      "first_name" => "Alex",
      "last_name" => "Worker",
      "employment_type" => "hourly",
      "pay_rate" => "15.00",
      "pay_frequency" => "biweekly",
      "hire_date" => "2026-01-01",
      "w4_effective_on" => "2026-01-01",
      "address_line1" => "123 Marine Corps Dr",
      "city" => "Hagatna",
      "state" => "GU",
      "zip" => "96910",
      "ssn" => "123-45-6789"
    }
  end

  it "shows only the active intake requirements in missing-header errors" do
    service.company.update!(employee_intake_expires_at: 1.hour.from_now)
    service.send(:validate_headers, [ "first_name" ])
    expect(service.errors.first).to eq("Missing required columns: last_name, employment_type, pay_rate, pay_frequency. Required: first_name, last_name, employment_type, pay_rate, pay_frequency")
  end

  it "validates each preview row's contact details once" do
    company = create(:company)
    import_service = described_class.new(company)
    headers = complete_row.keys
    expect(EmployeeContactValidator).to receive(:call).once.and_call_original

    row = import_service.send(:parse_row, headers.map { |key| complete_row[key] }, headers, 2, {}, Set.new, Set.new, Set.new, Hash.new(0))

    expect(row[:errors]).to be_empty
  end

  it "redacts identifier-shaped address cells in preview and refuses a direct apply with the same cells" do
    values = {
      "address_line1" => "000-00-0775",
      "address_line2" => "00-0000776",
      "city" => "000000777",
      "state" => "900-00-0778",
      "zip" => "000000779"
    }
    data = complete_row.merge(values)
    csv = CSV.generate do |rows|
      rows << data.keys
      rows << data.values
    end
    preview = service.parse(portal_upload("employees.csv", csv, "text/csv"))[:rows].sole
    expect(preview).to include(valid: false)
    expect(preview[:errors].count).to eq(values.length)
    expect(preview[:raw].keys).not_to include(*values.keys)

    attrs = service.send(:build_attributes, data, {})
    result = nil
    log = capture_rails_log { result = service.create_employees!([ { row_number: 2, attributes: attrs } ]) }
    expect(result).to include(created: 0, failed: 1)
    expect(result[:errors].sole[:messages].count).to eq(values.length)
    expect(log).not_to include(*values.values)
    expect(service.company.employees).to be_empty

    valid = service.send(:build_attributes, complete_row.merge("address_line2" => "Unit 7", "zip" => "96910-1234"), {})
    expect(service.create_employees!([ { row_number: 2, attributes: valid } ])).to include(created: 1, failed: 0)
    expect(service.company.employees.sole).to have_attributes(address_line2: "Unit 7", zip: "96910-1234")
  end

  it "accepts complete W-2 filing data" do
    expect(service.send(:validate_row_data, complete_row)).to be_empty
  end

  it "reports missing common filing data and SSN during preview" do
    errors = service.send(:validate_row_data, complete_row.except("hire_date", "address_line1", "ssn"))

    expect(errors).to include(
      "hire_date is required",
      "address_line1 is required",
      "ssn is required for W-2 employees and individual contractors"
    )
  end

  it "requires legal business name and EIN instead of SSN for business contractors" do
    row = complete_row.merge(
      "employment_type" => "contractor",
      "contractor_type" => "business",
      "contractor_pay_type" => "flat_fee",
      "ssn" => "",
      "business_name" => "AIRE Services LLC",
      "contractor_ein" => "12-3456789"
    )

    expect(service.send(:validate_row_data, row)).to be_empty
  end

  it "records the imported W-4 election with its effective date and actor" do
    company = create(:company)
    actor = create(:user, company: company, organization: company.organization, role: "admin")
    import_service = described_class.new(company, actor: actor)
    attributes = import_service.send(:build_attributes, complete_row.merge("w4_effective_on" => "2026-01-15"), {})

    result = import_service.create_employees!([
      { row_number: 2, attributes: attributes, raw: complete_row }
    ])

    expect(result).to include(created: 1, failed: 0)
    expect(company.employees.sole.created_by_id).to eq(actor.id)
    expect(company.employees.sole.employee_w4_elections.sole).to have_attributes(
      effective_on: Date.new(2026, 1, 15),
      source: "employee_creation",
      created_by_id: actor.id
    )
  end

  it "runs shared contact validation, normalizes Guam phones, warns on coworker/structural emails, and rejects marked placeholders" do
    company = create(:company)
    EmployeePlaceholderEmail.create!(organization: company.organization, email: "marked-placeholder@example.com")
    create(:employee, company: company, first_name: "Existing", last_name: "Family", email: "family.bulk@example.com")
    create(:user, company: company, organization: company.organization, role: "admin", name: "Staff Person", email: "staff.bulk@example.com")
    import_service = described_class.new(company)

    expect(import_service.send(:validate_row_data, complete_row.merge("email" => "marked-placeholder@example.com"))).to include(/placeholder/i)
    expect(import_service.send(:validate_row_data, complete_row.merge("email" => "noemail@example.com"))).to be_empty
    # An actorless preview can't confirm anyone's identity, so it gets the generic rejection.
    login_errors = import_service.send(:validate_row_data, complete_row.merge("email" => "staff.bulk@example.com"))
    expect(login_errors).to eq([ "email #{EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR}" ])
    contact = import_service.send(:validate_contact_for_row, complete_row.merge("email" => "staff.bulk@example.com"))
    expect(contact).to have_attributes(login_email_rejected: true, login_email_rejection_reason: "other_user_login")
    expect(import_service.send(:validate_row_data, complete_row.merge("phone" => "not-a-phone"))).to include(/valid phone/i)

    valid_row = complete_row.merge("email" => "Family.Bulk@Example.com", "phone" => "555-0190")
    attrs = import_service.send(:build_attributes, valid_row, {})
    result = import_service.create_employees!([ { row_number: 2, attributes: attrs, raw: valid_row } ])

    expect(result).to include(created: 1, failed: 0)
    expect(result[:warnings].first[:warnings].first).to include(code: "shared_company_email")
    created = company.employees.find_by!(first_name: "Alex", last_name: "Worker")
    expect(created).to have_attributes(
      email: "family.bulk@example.com",
      phone: "+16715550190",
      contact_source: "import",
      email_verified_at: nil
    )
  end

  describe "contractor rows whose taxpayer ID is already on file (F8)" do
    let(:company) { create(:company) }
    let(:import_service) { described_class.new(company) }

    def business_row(name, ein)
      complete_row.except("ssn", "w4_effective_on").merge(
        "first_name" => name, "last_name" => "Payee", "employment_type" => "contractor", "pay_frequency" => "biweekly",
        "contractor_type" => "business", "contractor_pay_type" => "flat_fee",
        "business_name" => "#{name} Works LLC", "contractor_ein" => ein
      )
    end

    def import(*rows)
      import_service.create_employees!(rows.each_with_index.map do |row, index|
        { row_number: index + 2, attributes: import_service.send(:build_attributes, row, {}), raw: row }
      end)
    end

    it "refuses a row whose EIN an existing contractor has, and imports nothing" do
      existing = create(:employee, :business_contractor, company: company, contractor_ein: "98-0000971")

      result = import(business_row("Unique", "98-0000972"), business_row("Copy", "98-0000971"))

      expect(result).to include(created: 0, failed: 1)
      expect(result[:errors].sole).to include(row: 3)
      expect(result[:errors].sole[:messages].join).to include("record ##{existing.id}")
      expect(result.to_s).not_to include("0000971")
      expect(company.employees.where.not(id: existing.id)).to be_empty
    end

    it "refuses two rows of one file with the same EIN" do
      result = import(business_row("First", "98-0000973"), business_row("Second", "98-0000973"))

      expect(result).to include(created: 0, failed: 1)
      expect(result[:errors].sole).to include(row: 3)
      expect(company.employees).to be_empty
    end

    it "imports contractors whose EINs are their own" do
      expect(import(business_row("First", "98-0000974"), business_row("Second", "98-0000975"))).to include(created: 2, failed: 0)
    end
  end
end
