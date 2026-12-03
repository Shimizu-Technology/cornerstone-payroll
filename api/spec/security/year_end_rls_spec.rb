# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"

RSpec.describe "Year-end requests and jobs with forced RLS", :rls, type: :request do
  include EnforcedRlsHelpers
  include PdfBoxText

  let(:connection) { ApplicationRecord.connection }
  let(:company) { create(:company, name: "Selected Synthetic Employer", ein: "98-7654321") }
  let(:other_company) { create(:company, name: "Foreign Synthetic Employer", ein: "12-3456789") }
  let(:staff) { create(:user, company: company, organization: company.organization, role: :admin) }
  let(:headers) { { "X-Company-Id" => company.id.to_s } }
  let(:year) { 2026 }

  before do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(staff)
    TenantScope.as_system(reason: "Create synthetic year-end fixtures for two companies") do
      CompanyAssignment.create!(user: staff, company: company)
      create(:information_return_threshold, tax_year: year, threshold_amount: 2_000)
      @worker, @payee = create_filing_rows(company, "Selected", 2_100)
      @other_worker, @other_payee = create_filing_rows(other_company, "Neighbor", 3_000)
    end
    enforce_as_runtime_role!
  end

  def create_filing_rows(employer, name, compensation)
    department = create(:department, company: employer, name: "#{name} Department")
    worker = create(:employee, company: employer, department: department, first_name: name, last_name: "Worker")
    payee = create(:employee, :contractor, company: employer, department: department, first_name: name, last_name: "Payee")
    period = create(:pay_period, :committed, company: employer, start_date: "2026-02-17", end_date: "2026-03-03", pay_date: "2026-03-06")
    create(:payroll_item, company: employer, employee: worker, pay_period: period,
      gross_pay: 2_000, net_pay: 1_600, withholding_tax: 150, social_security_tax: 124, employer_social_security_tax: 124,
      medicare_tax: 29, employer_medicare_tax: 29, social_security_taxable_wages: 2_000, social_security_taxable_tips: 0,
      medicare_taxable_wages: 2_000, fit_taxable_wages: 2_000)
    create(:payroll_item, company: employer, employee: payee, pay_period: period, employment_type: "contractor",
      gross_pay: compensation, net_pay: compensation, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0,
      employer_social_security_tax: 0, employer_medicare_tax: 0)
    %w[w2_gu form_1099].each do |filing_type|
      create(:payroll_filing_responsibility, :annual, company: employer, filing_type: filing_type, source_cutoff_date: nil)
    end
    [ worker, payee ]
  end

  def get_report(name)
    get "/api/v1/admin/reports/#{name}", params: { year: year }, headers: headers
    expect(response).to have_http_status(:ok), response.body
  end

  def pdf_pages(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages
  end

  def pdf_text(pages)
    pages.flat_map { |page| [ page.text, *pdf_rows(page) ] }.join("\n")
  end

  it "shows the checklist and its W-9 finding for the selected company" do
    get "/api/v1/admin/year_end/checklist", params: { year: year }, headers: headers

    expect(response).to have_http_status(:ok), response.body
    people = response.parsed_body.dig("data", "steps").find { |step| step["key"] == "people" }
    expect(people.fetch("data")).to include("w2_employee_count" => 1, "contractor_count" => 1)
    expect(people.fetch("issues").select { |issue| issue["code"] == "PAYEE_W9_MISSING" }).to contain_exactly(
      a_hash_including("employee_id" => @payee.id)
    )
    expect(response.body).not_to include(@other_worker.full_name, @other_payee.full_name)
  end

  it "previews native and imported W-2GU wages for the selected worker" do
    TenantScope.as_system(reason: "Create synthetic opening balances for both companies") do
      [ @worker, @other_worker ].zip([ 1_000, 4_000 ]).each do |worker, gross|
        create_historical_filing_source(company: worker.company, employee: worker, pay_date: Date.new(year, 1, 30),
          gross_pay: gross, federal_income_tax: 0, social_security_tax: gross * 0.062, medicare_tax: gross * 0.0145,
          employer_social_security_tax: gross * 0.062, employer_medicare_tax: gross * 0.0145)
      end
    end
    get_report("w2_gu")

    expect(response.parsed_body.dig("report", "employees")).to contain_exactly(
      a_hash_including("employee_id" => @worker.id, "box1_wages_tips_other_comp" => 3_000)
    )
    expect(response.body).not_to include(@other_worker.full_name)
  end

  it "downloads W-2GU employee copies containing only the selected worker" do
    get_report("w2_gu_employee_copies")

    expect(response.media_type).to eq("application/pdf")
    pages = pdf_pages(response.body)
    expect(pages.size).to eq(2) # One employee's Copy B/C and instructions.
    expect(text_in_box(pages.first, W2GuOfficialCopies::FIELDS.fetch(:first_name))).to eq(@worker.first_name)
    expect(pdf_text(pages)).not_to include(@other_worker.first_name, other_company.name)
    TenantScope.with_company(company.id) do
      expect(AuditLog.where(action: "reports#w2_gu_employee_copies").sole.company_id).to eq(company.id)
    end
  end

  it "previews and downloads a 1099-NEC for the selected payee only" do
    get_report("form_1099_nec")

    expect(response.parsed_body.dig("report", "reportable_contractors")).to contain_exactly(
      a_hash_including("employee_id" => @payee.id, "total_compensation" => 2_100)
    )
    get_report("form_1099_nec_recipient_copies")
    expect(response.media_type).to eq("application/pdf")
    text = pdf_text(pdf_pages(response.body))
    expect(text).to include(@payee.full_name)
    expect(text).not_to include(@other_payee.full_name, other_company.name)
  end

  it "imports a worker without using another company's matching worker or department" do
    foreign_department = TenantScope.with_company(other_company.id) { @other_worker.department }
    csv = CSV.generate do |rows|
      rows << %w[first_name last_name employment_type pay_rate pay_frequency hire_date w4_effective_on department address_line1 city state zip ssn]
      rows << [ @other_worker.first_name, @other_worker.last_name, "hourly", 15, "biweekly", "2026-01-01", "2026-01-01",
        foreign_department.name, "1 Sample Road", "Hagatna", "GU", "96910", "123-45-6789" ]
    end
    post "/api/v1/admin/employee_bulk_imports/preview", headers: headers, params: { file: portal_upload("employees.csv", csv, "text/csv") }

    expect(response).to have_http_status(:ok), response.body
    preview = response.parsed_body
    row = preview.fetch("rows").sole
    expect(row).to include("valid" => true, "duplicate" => false, "new_department" => true)
    data = row.fetch("data").merge("_department_name" => foreign_department.name).compact
    post "/api/v1/admin/employee_bulk_imports/apply_json", headers: headers, as: :json,
      params: { employees: [ data ], preview_id: preview.fetch("preview_id") }

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("created" => 1, "failed" => 0)
    TenantScope.with_company(company.id) do
      employees = Employee.where(first_name: @other_worker.first_name, last_name: @other_worker.last_name)
      imported = employees.sole
      expect(imported).to have_attributes(company_id: company.id, ssn_digits: "123456789")
      expect(imported.department).to have_attributes(company_id: company.id, name: foreign_department.name)
      expect(imported.employee_w4_elections.sole.effective_on).to eq(Date.new(year, 1, 1))
    end
    TenantScope.with_company(other_company.id) do
      expect(Employee.where(first_name: @other_worker.first_name, last_name: @other_worker.last_name).sole.id).to eq(@other_worker.id)
      expect(Department.where(name: foreign_department.name).sole.id).to eq(foreign_department.id)
    end
  end

  it "applies the year-end bulk occupation update only to eligible workers in the selected company" do
    [ @worker, @other_worker ].each do |worker|
      TenantScope.with_company(worker.company_id) do
        payroll_item = PayrollItem.find_by!(employee_id: worker.id)
        payroll_item.update_columns(reported_tips: 100, cash_tips_reported: 100,
          social_security_taxable_wages: 1_900, social_security_taxable_tips: 100)
      end
    end
    path = "/api/v1/admin/year_end/tipped_occupations"
    input = { tax_year: year, occupation_code: "102" }
    post path, headers: headers, as: :json, params: input.merge(employee_ids: [ @worker.id, @other_worker.id ])

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).not_to include(@other_worker.full_name)
    TenantScope.with_company(company.id) { expect(EmployeeTippedOccupation.all).to be_empty }

    post path, headers: headers, as: :json, params: input.merge(employee_ids: [ @worker.id ])
    expect(response).to have_http_status(:created), response.body
    TenantScope.with_company(company.id) do
      expect(EmployeeTippedOccupation.sole).to have_attributes(employee_id: @worker.id, occupation_code: "102")
    end
    TenantScope.with_company(other_company.id) { expect(EmployeeTippedOccupation.all).to be_empty }
  end

  it "posts final W-2GU copies and notices only for the queued company" do
    storage = instance_double(R2StorageService)
    uploads = {}
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload) { |key, bytes, **| uploads[key] = bytes }
    allow(storage).to receive(:delete) { |key| uploads.delete(key) }
    [ company, other_company ].each do |employer|
      TenantScope.with_company(employer.id) do
        employer.client_operating_profiles.create!(
          effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
          employee_portal_enabled: true, options: { "employee_portal" => { "features" => { "tax_forms" => true } } }
        )
        activate_employee_app!(employer, [ EmployeeAppSwitch::MASTER, EmployeeAppSwitch::TAX_FORMS ])
        fingerprint = W2GuOfficialCopies.snapshot(employer, year).fetch(:fingerprint)
        W2FilingReadiness.create!(company: employer, year: year, status: "filing_ready", preflight_fingerprint: fingerprint,
          ready_fingerprint: fingerprint, marked_ready_at: Time.current)
      end
    end

    result = PostEmployeeW2GuCopiesJob.perform_now(company.id, year, staff.id)

    expect(result).to have_attributes(status: :posted, posted_count: 1)
    document = result.documents.sole
    expect(document).to have_attributes(company_id: company.id, employee_id: @worker.id, tax_year: year)
    expect(uploads.keys).to eq([ document.storage_key ])
    pages = pdf_pages(uploads.fetch(document.storage_key))
    expect(text_in_box(pages.first, W2GuOfficialCopies::FIELDS.fetch(:first_name))).to eq(@worker.first_name)
    expect(pdf_text(pages)).not_to include(@other_worker.first_name, "DRAFT")
    TenantScope.with_company(company.id) do
      expect(EmployeeDocumentNotice.sole).to have_attributes(employee_document_id: document.id, employee_id: @worker.id)
    end
    TenantScope.with_company(other_company.id) do
      expect(EmployeeDocument.all).to be_empty
      expect(EmployeeDocumentNotice.all).to be_empty
    end
  end

  it "caches the e-file findings for the queued company only" do
    [ @worker, @other_worker ].each do |worker|
      TenantScope.with_company(worker.company_id) { worker.update!(ssn_encrypted: "900-00-0786") }
    end
    revision = TenantScope.with_company(company.id) { YearEnd::InputRevision.for(company.id, year).fetch(company.id) }

    YearEndEfileCheckJob.perform_now(company.id, year, revision)

    checks = YearEnd::EfileCheck.read_many([ company.id, other_company.id ], year)
    expect(checks.keys).to eq([ company.id ])
    expect(checks.fetch(company.id)).to include(revision: revision)
    expect(checks.dig(company.id, :issues)).to contain_exactly(
      a_hash_including(code: "EMPLOYEE_EFILE_INVALID", employee_id: @worker.id, message: a_string_including(@worker.full_name))
    )
  end
end
