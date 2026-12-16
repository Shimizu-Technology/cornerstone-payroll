# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Client profitability", type: :request do
  let(:practice) { create(:company, name: "Cornerstone") }
  let(:organization) { practice.organization }
  let!(:acme) { create(:company, organization: organization, name: "Acme Bakery, Inc.") }
  let(:admin) { create(:user, company: practice, role: "admin") }
  let!(:mark) { create(:employee, company: practice, first_name: "Mark", last_name: "Santos", email: "mark@cornerstone.example") }
  let(:current) { admin }
  let(:connected) { TaxWorkHours::Configuration.new(base_url: "https://tax.example.test", secret: "test-secret-value") }
  let(:disconnected) { TaxWorkHours::Configuration.new(base_url: nil, secret: nil) }

  before do
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_user) { current }
    allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_company_id).and_return(practice.id)
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(disconnected)
  end

  def json
    response.parsed_body
  end

  def seed_hours
    import = WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 10, 1), range_end: Date.new(2026, 10, 31),
                                    status: "succeeded", finished_at: Time.current)
    [ [ 12, "mark@cornerstone.example", 345, "Acme Bakery", nil, 5 ], [ 12, "mark@cornerstone.example", 500, "Internal – Cornerstone", "internal", 2 ],
      [ 20, "ky@cornerstone.example", 777, "Zeta Farms", nil, 1 ] ].each do |tax_user_id, email, client_id, name, kind, hours|
      WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: tax_user_id, email: email,
                          work_date: Date.new(2026, 10, 5), tax_client_id: client_id, client_name: name, system_kind: kind,
                          hours: hours, approval_state: "approved", category: "Bookkeeping")
    end
  end

  %w[manager accountant].each do |role|
    it "is closed to #{role}s" do
      user = create(:user, company: practice, role: role)
      CompanyAssignment.create!(user: user, company: practice)
      allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_user).and_return(user)
      get "/api/v1/admin/client_profitability"
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/client_profitability/report", params: { from: "2026-10" }
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "shows a not-connected state without calling Tax or erroring" do
    get "/api/v1/admin/client_profitability"
    expect(response).to have_http_status(:ok)
    expect(json["connection"]).to eq("connected" => false, "missing" => %w[CORNERSTONE_TAX_API_URL PAYROLL_WORK_HOURS_SECRET],
                                     "problem" => nil, "tax_host" => nil)
    expect(json["has_hours"]).to be(false)

    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-10", through: "2026-10" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["code"]).to eq("not_connected")
    expect(WorkHourImport.count).to eq(0)
  end

  it "saves the report defaults and how pay is counted" do
    get "/api/v1/admin/client_profitability"
    expect(json["settings"]).to include("default_cost_pending" => false, "default_spread_overhead" => false,
                                        "default_period" => "month", "cost_basis" => "pay_date")
    patch "/api/v1/admin/client_profitability/settings",
          params: { default_cost_pending: true, default_spread_overhead: true, default_period: "quarter", cost_basis: "work_period" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(json["settings"]).to include("default_cost_pending" => true, "default_spread_overhead" => true,
                                        "default_period" => "quarter", "cost_basis" => "work_period")
    patch "/api/v1/admin/client_profitability/settings", params: { cost_basis: "accrual" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "builds the report and its CSV with the basis the screen asked for, not a newer saved one" do
    ClientProfitabilitySetting.create!(organization: organization, practice_company: practice, cost_basis: "work_period")
    get "/api/v1/admin/client_profitability/report", params: { from: "2026-10", cost_basis: "pay_date" }
    expect(json.dig("options", "cost_basis")).to eq("pay_date")
    get "/api/v1/admin/client_profitability/export", params: { from: "2026-10", cost_basis: "pay_date" }
    expect(CSV.parse(response.body)).to include([ "Count pay by", "Pay date (matches the Annual Payroll Summary)" ])
    get "/api/v1/admin/client_profitability/report", params: { from: "2026-10" }
    expect(json.dig("options", "cost_basis")).to eq("work_period")
    get "/api/v1/admin/client_profitability/export", params: { from: "2026-10", cost_basis: "accrual" }
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "saves the practice company, book and tax-prep services, and rejects another organization's client" do
    patch "/api/v1/admin/client_profitability/settings",
          params: { practice_company_id: practice.id, tax_prep_service_names: [ "Tax Preparation", "tax preparation" ] }, as: :json
    expect(response).to have_http_status(:ok)
    expect(json["settings"]).to include("practice_company_id" => practice.id, "tax_prep_service_names" => [ "Tax Preparation" ])

    patch "/api/v1/admin/client_profitability/settings", params: { practice_company_id: create(:company).id }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(AuditLog.where(action: "client_profitability#update_settings").count).to eq(1)
  end

  it "never offers a Tax Practice invoice's fee line or recipient to a Payroll-only admin (#976)" do
    book = organization.finance_books.find_by!(is_default: true)
    profile = create(:invoice_billing_profile, organization: organization, finance_book: book)
    customer = create(:invoice_recipient, company: nil, organization: organization, finance_book: book, name: "Visible Customer")
    taxpayer = create(:invoice_recipient, company: nil, organization: organization, finance_book: book, tax_practice_origin: true,
      name: "Taxpayer Sample")
    [ [ customer, "Monthly Bookkeeping", false ], [ taxpayer, "Schedule C for Taxpayer Sample", true ] ].each do |recipient, label, tagged|
      invoice = build(:invoice, company: nil, organization: organization, finance_book: book, invoice_billing_profile: profile,
        invoice_recipient: recipient, tax_practice_origin: tagged)
      invoice.line_items.build(line_kind: "service_fee", item_name: label, description: label, quantity: 1, rate: 100, position: 0)
      invoice.save!
    end

    get "/api/v1/admin/client_profitability"
    expect(response).to have_http_status(:ok)
    expect(json.dig("options", "service_names")).to include("Monthly Bookkeeping")
    expect(response.body).not_to include("Schedule C")
    expect(response.body).not_to include("Taxpayer Sample")
  end

  it "queues a refresh, refuses a second one while it runs, and reports its status" do
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(connected)
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 11, 21))
    allow(TaxWorkHoursImportJob).to receive(:perform_later).and_return(true)
    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-10", through: "2026-12" }
    expect(response).to have_http_status(:accepted)
    expect(json["import"]).to include("status" => "queued", "range_start" => "2026-10-01", "range_end" => "2026-11-21")
    expect(TaxWorkHoursImportJob).to have_received(:perform_later).with(WorkHourImport.last.id)
    expect(response.body).not_to include("test-secret-value")

    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-10" }
    expect(response).to have_http_status(:conflict)

    get "/api/v1/admin/client_profitability/imports/#{WorkHourImport.last.id}"
    expect(json.dig("import", "status")).to eq("queued")

    WorkHourImport.update_all(status: "failed")
    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-12" }
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "lists Tax clients and staff with suggestions, and saves, changes and removes links" do
    ClientProfitabilitySetting.create!(organization: organization, practice_company: practice)
    seed_hours
    get "/api/v1/admin/client_profitability/links"
    clients = json["clients"].index_by { |client| client["name"] }
    expect(clients["Acme Bakery"]["suggestion"]).to include("company_id" => acme.id, "match" => "exact")
    expect(clients["Internal – Cornerstone"]).to include("handled_automatically" => true)
    expect(clients["Zeta Farms"]["suggestion"]).to be_nil
    staff = json["staff"].index_by { |person| person["tax_user_id"] }
    expect(staff[12]["suggestion"]).to include("employee_id" => mark.id, "match" => "exact")

    put "/api/v1/admin/client_profitability/client_links/345", params: { disposition: "company", company_id: acme.id, tax_client_name: "Acme Bakery" }
    expect(response).to have_http_status(:ok)
    put "/api/v1/admin/client_profitability/client_links/777", params: { disposition: "company", company_id: create(:company).id }
    expect(response).to have_http_status(:unprocessable_content)
    put "/api/v1/admin/client_profitability/client_links/777", params: { disposition: "internal" }
    expect(WorkHourClientLink.find_by(tax_client_id: 777).disposition).to eq("internal")
    delete "/api/v1/admin/client_profitability/client_links/777"
    expect(response).to have_http_status(:no_content)
    unlinked = WorkHourClientLink.find_by(tax_client_id: 777)
    expect(unlinked).to have_attributes(active: false, disposition: "internal") # kept, not deleted
    put "/api/v1/admin/client_profitability/client_links/777", params: { disposition: "company", company_id: acme.id }
    expect(unlinked.reload).to have_attributes(active: true, disposition: "company", company_id: acme.id)
    expect(WorkHourClientLink.where(tax_client_id: 777).count).to eq(1)

    other_employee = create(:employee, company: acme)
    put "/api/v1/admin/client_profitability/staff_links/12", params: { disposition: "employee", employee_id: other_employee.id }
    expect(response).to have_http_status(:unprocessable_content)
    put "/api/v1/admin/client_profitability/staff_links/12", params: { disposition: "employee", employee_id: mark.id }
    expect(response).to have_http_status(:ok)
    put "/api/v1/admin/client_profitability/staff_links/20", params: { disposition: "no_payroll" }
    expect(response).to have_http_status(:ok)

    get "/api/v1/admin/client_profitability"
    expect(json["needs_linking"]).to eq("clients" => 0, "staff" => 0)
  end

  it "offers invoice customers with no Payroll client, suggests them by name, and links to one" do
    ClientProfitabilitySetting.create!(organization: organization, practice_company: practice)
    book = FinanceBook.default_for!(organization)
    customer = create(:invoice_recipient, organization: organization, company: nil, finance_book: book, name: "Roland's Watch Repair (Ponce)")
    create(:invoice_recipient, organization: organization, company: acme, finance_book: book, name: "Acme billing contact")
    import = WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 10, 1), range_end: Date.new(2026, 10, 31),
                                    status: "succeeded")
    WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: 12, work_date: Date.new(2026, 10, 5),
                        tax_client_id: 880, client_name: "Roland's Watch Repair – Zenaida Ponce", hours: 2, approval_state: "approved")

    get "/api/v1/admin/client_profitability/links"
    expect(json["recipients"]).to eq([ { "id" => customer.id, "name" => "Roland's Watch Repair (Ponce)" } ])
    roland = json["clients"].find { |client| client["tax_client_id"] == 880 }
    expect(roland["suggestion"]).to include("disposition" => "recipient", "invoice_recipient_id" => customer.id, "match" => "similar")

    put "/api/v1/admin/client_profitability/client_links/880", params: { disposition: "recipient", invoice_recipient_id: create(:invoice_recipient, company: nil, organization: create(:organization)).id }
    expect(response).to have_http_status(:unprocessable_content) # another organization's customer
    other_book = FinanceBook.create!(organization: organization, name: "Second book", legal_name: "Second book", kind: "organization")
    ClientProfitabilitySetting.find_by!(organization: organization).update!(finance_book: book)
    other_customer = create(:invoice_recipient, organization: organization, company: nil, finance_book: other_book)
    put "/api/v1/admin/client_profitability/client_links/880", params: { disposition: "recipient", invoice_recipient_id: other_customer.id }
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["error"]).to match(/financial book/)
    put "/api/v1/admin/client_profitability/client_links/880", params: { disposition: "recipient", invoice_recipient_id: customer.id }
    expect(response).to have_http_status(:ok)
    get "/api/v1/admin/client_profitability/links"
    expect(json["clients"].find { |client| client["tax_client_id"] == 880 }["link"])
      .to include("disposition" => "recipient", "invoice_recipient_id" => customer.id, "recipient_name" => "Roland's Watch Repair (Ponce)")

    delete "/api/v1/admin/client_profitability/client_links/880"
    expect(WorkHourClientLink.find_by(tax_client_id: 880)).to have_attributes(active: false, disposition: "recipient")
  end

  it "returns the report and a CSV, keeping unlinked hours visible" do
    ClientProfitabilitySetting.create!(organization: organization, practice_company: practice)
    seed_hours
    WorkHourClientLink.create!(organization: organization, tax_client_id: 345, disposition: "company", company: acme)

    get "/api/v1/admin/client_profitability/report", params: { from: "2026-10", through: "2026-10", spread_overhead: "true" }
    expect(response).to have_http_status(:ok)
    expect(json.dig("options", "spread_overhead")).to be(true)
    expect(json["clients"].map { |client| client["name"] }).to eq([ "Acme Bakery, Inc." ])
    expect(json["unassigned"].map { |line| line["name"] }).to eq([ "Zeta Farms" ])
    expect(json.dig("connection", "connected")).to be(false)

    get "/api/v1/admin/client_profitability/export", params: { from: "2026-10" }
    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Disposition"]).to include("client-profitability-2026-10.csv")
    csv = CSV.parse(response.body)
    expect(csv[4].first(4)).to eq([ "Section", "Client", "Person", "Hours" ])
    expect(csv.map(&:first)).to include("Client", "Person", "Not linked yet", "Total")
    expect(AuditLog.where(action: "client_profitability#export").count).to eq(1)

    get "/api/v1/admin/client_profitability/report", params: { from: "October" }
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "releases the reservation and says so when the job can't be queued" do
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(connected)
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 11, 21))
    allow(TaxWorkHoursImportJob).to receive(:perform_later).and_return(false)
    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-11" }
    expect(response).to have_http_status(:service_unavailable)
    expect(json["code"]).to eq("not_queued")
    expect(WorkHourImport.last).to have_attributes(status: "failed", error_code: "not_queued")

    allow(TaxWorkHoursImportJob).to receive(:perform_later).and_raise(ActiveRecord::ConnectionNotEstablished)
    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-11" }
    expect(response).to have_http_status(:service_unavailable)

    allow(TaxWorkHoursImportJob).to receive(:perform_later).and_return(true)
    post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-11" }
    expect(response).to have_http_status(:accepted)
  end

  it "sends people linked to the old staff payroll client back to the queue when it changes" do
    ClientProfitabilitySetting.create!(organization: organization, practice_company: practice)
    link = WorkHourStaffLink.create!(organization: organization, tax_user_id: 12, disposition: "employee", employee: mark)
    owner = WorkHourStaffLink.create!(organization: organization, tax_user_id: 13, disposition: "no_payroll")
    patch "/api/v1/admin/client_profitability/settings", params: { practice_company_id: acme.id }, as: :json
    expect(response).to have_http_status(:ok)
    expect(link.reload.active).to be(false)
    expect(owner.reload.active).to be(true)
  end

  describe "organization selection" do
    let(:other_org) { create(:organization, name: "Other firm") }
    let!(:other_company) { create(:company, organization: other_org, name: "Other staff payroll") }
    let!(:other_employee) { create(:employee, company: other_company, first_name: "Olive") }
    let(:super_admin) { create(:user, company: practice, role: "super_admin") }

    before do
      ClientProfitabilitySetting.create!(organization: organization, practice_company: practice)
      ClientProfitabilitySetting.create!(organization: other_org, practice_company: other_company)
      other_import = WorkHourImport.create!(organization: other_org, range_start: Date.new(2026, 10, 1), range_end: Date.new(2026, 10, 31),
                                            status: "succeeded")
      WorkHourRow.create!(organization: other_org, work_hour_import: other_import, tax_user_id: 90, work_date: Date.new(2026, 10, 2),
                          tax_client_id: 901, client_name: "Other Tax client", hours: 3, approval_state: "approved")
      seed_hours
      allow(TaxWorkHours::Configuration).to receive(:current).and_return(connected)
      allow(TaxWorkHoursImportJob).to receive(:perform_later).and_return(true)
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 11, 21))
    end

    def org_header(org)
      { "X-Organization-Id" => org.id.to_s }
    end

    let(:endpoints) do
      own_import = WorkHourImport.where(organization: organization).first
      [
        [ :get, "/api/v1/admin/client_profitability", {} ],
        [ :patch, "/api/v1/admin/client_profitability/settings", { tax_prep_service_names: [ "Tax Preparation" ] } ],
        [ :post, "/api/v1/admin/client_profitability/refresh", { from: "2026-11" } ],
        [ :get, "/api/v1/admin/client_profitability/imports/#{own_import.id}", {} ],
        [ :get, "/api/v1/admin/client_profitability/links", {} ],
        [ :put, "/api/v1/admin/client_profitability/client_links/901", { disposition: "internal" } ],
        [ :delete, "/api/v1/admin/client_profitability/client_links/901", {} ],
        [ :put, "/api/v1/admin/client_profitability/staff_links/90", { disposition: "no_payroll" } ],
        [ :delete, "/api/v1/admin/client_profitability/staff_links/90", {} ],
        [ :get, "/api/v1/admin/client_profitability/report", { from: "2026-10" } ],
        [ :get, "/api/v1/admin/client_profitability/export", { from: "2026-10" } ]
      ]
    end

    it "makes a super admin name an organization on every endpoint" do
      allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_user).and_return(super_admin)
      endpoints.each do |verb, path, params|
        public_send(verb, path, params: params, as: verb == :get ? nil : :json)
        expect(response).to have_http_status(:unprocessable_content), "#{verb} #{path} without an organization"
      end
    end

    it "refuses another organization for an org admin on every endpoint, and changes nothing there" do
      endpoints.each do |verb, path, params|
        public_send(verb, path, params: params, headers: org_header(other_org), as: verb == :get ? nil : :json)
        expect(response).to have_http_status(:forbidden), "#{verb} #{path} for another organization"
      end
      expect(WorkHourImport.where(organization: other_org).count).to eq(1)
      expect(WorkHourClientLink.where(organization: other_org)).to be_empty
      expect(WorkHourStaffLink.where(organization: other_org)).to be_empty
      expect(ClientProfitabilitySetting.find_by(organization: other_org).tax_prep_service_names).to eq([])
    end

    it "rejects a malformed or unknown organization" do
      get "/api/v1/admin/client_profitability", headers: { "X-Organization-Id" => "abc" }
      expect(response).to have_http_status(:unprocessable_content)
      get "/api/v1/admin/client_profitability", headers: { "X-Organization-Id" => "999999" }
      expect(response).to have_http_status(:not_found)
    end

    it "reads and writes only the organization a super admin selected" do
      allow_any_instance_of(Api::V1::Admin::ClientProfitabilityController).to receive(:current_user).and_return(super_admin)
      headers = org_header(other_org)

      get "/api/v1/admin/client_profitability", headers: headers
      expect(json.dig("options", "companies").map { |company| company["name"] }).to eq([ "Other staff payroll" ])
      expect(json.dig("settings", "practice_company_id")).to eq(other_company.id)

      patch "/api/v1/admin/client_profitability/settings", params: { tax_prep_service_names: [ "Tax Preparation" ] }, headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(ClientProfitabilitySetting.find_by(organization: other_org).tax_prep_service_names).to eq([ "Tax Preparation" ])
      expect(ClientProfitabilitySetting.find_by(organization: organization).tax_prep_service_names).to eq([])

      post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-11" }, headers: headers, as: :json
      expect(response).to have_http_status(:accepted)
      expect(WorkHourImport.find(json.dig("import", "id")).organization).to eq(other_org)

      own_import = WorkHourImport.where(organization: organization).first
      get "/api/v1/admin/client_profitability/imports/#{own_import.id}", headers: headers
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/client_profitability/links", headers: headers
      expect(json["clients"].map { |client| client["name"] }).to eq([ "Other Tax client" ])

      put "/api/v1/admin/client_profitability/client_links/901", params: { disposition: "company", company_id: acme.id }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content) # a client from the other organization
      put "/api/v1/admin/client_profitability/client_links/901", params: { disposition: "company", company_id: other_company.id }, headers: headers, as: :json
      expect(WorkHourClientLink.find_by(tax_client_id: 901).organization).to eq(other_org)

      put "/api/v1/admin/client_profitability/staff_links/90", params: { disposition: "employee", employee_id: mark.id }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_content) # an employee of the other organization
      put "/api/v1/admin/client_profitability/staff_links/90", params: { disposition: "employee", employee_id: other_employee.id }, headers: headers, as: :json
      expect(WorkHourStaffLink.find_by(tax_user_id: 90)).to have_attributes(organization_id: other_org.id, employee_id: other_employee.id)

      get "/api/v1/admin/client_profitability/report", params: { from: "2026-10" }, headers: headers
      expect(json["clients"].map { |client| client["name"] }).to eq([ "Other staff payroll" ])
      get "/api/v1/admin/client_profitability/export", params: { from: "2026-10" }, headers: headers
      expect(response.body).to include("Other staff payroll")
      expect(response.body).not_to include("Acme")

      get "/api/v1/admin/client_profitability", headers: org_header(organization)
      expect(json.dig("settings", "practice_company_id")).to eq(practice.id)
    end
  end

  context "with the Tax Practice timekeeping master on (p4.05)" do
    before do
      allow(TaxWorkHours::Configuration).to receive(:current).and_return(connected)
      ClientProfitabilitySetting.create!(organization: organization, practice_company: practice)
      seed_hours
      native_clock_master_on!(organization)
    end

    it "refuses a refresh from Tax and reserves nothing" do
      post "/api/v1/admin/client_profitability/refresh", params: { from: "2026-10", through: "2026-10" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(json["code"]).to eq("native_clock_master")
      expect(WorkHourImport.where(status: %w[queued running])).to be_empty
    end

    it "lists each client and person with its native ID beside the legacy one" do
      WorkHourRow.where(tax_client_id: 345).update_all(native_tax_client_id: 9345)
      WorkHourRow.where(tax_user_id: 12).update_all(native_user_id: 900)

      get "/api/v1/admin/client_profitability/links"
      expect(response).to have_http_status(:ok)
      expect(json["clients"].find { |client| client["tax_client_id"] == 345 }).to include("native_tax_client_id" => 9345)
      expect(json["clients"].find { |client| client["tax_client_id"] == 777 }).to include("native_tax_client_id" => nil)
      expect(json["staff"].find { |person| person["tax_user_id"] == 12 }).to include("native_user_id" => 900)
    end
  end
end
