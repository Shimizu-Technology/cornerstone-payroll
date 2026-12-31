# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/support/prevailing_wage_cash_fringe_tax_rule_seed")

# A change is stored and shown only under the firm, and the client, that own
# the record, whoever made it.
RSpec.describe "Activity log ownership", type: :request do
  let(:firm_a) { create(:organization, name: "Firm Alpha") }
  let(:firm_b) { create(:organization, name: "Firm Bravo") }
  let(:client_a) { create(:company, organization: firm_a, name: "Alpha Client") }
  let(:client_b) { create(:company, organization: firm_b, name: "Bravo Client One") }
  let(:other_client_b) { create(:company, organization: firm_b, name: "Bravo Client Two") }
  let(:platform_admin) { create(:user, organization: firm_a, company: client_a, role: :super_admin, name: "Alex Platform") }
  let(:admin_a) { create(:user, organization: firm_a, company: client_a, role: :org_admin, name: "Avery Alpha") }
  let(:admin_b) { create(:user, organization: firm_b, company: client_b, role: :org_admin, name: "Blake Bravo") }
  let(:staff_b) { create(:user, organization: firm_b, company: client_b, role: :accountant, name: "Bravo Worker", explicit_company_assignments: false) }
  let(:actor) { platform_admin }

  before do
    [ client_a, client_b, other_client_b, platform_admin, admin_a, admin_b, staff_b ]
    allow_any_instance_of(ApplicationController).to receive(:current_user) { @viewer || actor }
  end

  after { Current.reset }

  def send_json(verb, path, company: client_a, **params)
    public_send(verb, "/api/v1/admin/#{path}", params: params, headers: { "X-Company-Id" => company.id.to_s }, as: :json)
    expect(response).to have_http_status(:success), response.body
  end

  # Everything that firm's admin can read: the screen's data and the CSV.
  def history(person)
    @viewer = person
    get "/api/v1/admin/audit_logs", params: { per_page: 100 }
    expect(response).to have_http_status(:ok)
    screen = response.parsed_body.fetch("data")
    get "/api/v1/admin/audit_logs/export"
    { screen: screen, text: "#{screen.to_json}#{response.body}" }
  ensure
    @viewer = nil
  end

  def lines(person)
    history(person)[:screen].flat_map { |row| row.dig("changes", "groups").flat_map { |group| group["changes"].map { |change| [ row["action"], change["label"], change["before"], change["after"] ] } } }
  end

  it "files a platform admin's edit of another firm's client access in that firm's history only" do
    create(:company_assignment, user: staff_b, company: client_b)
    staff_b.update_columns(explicit_company_assignments: false)
    send_json(:put, "company_assignments/bulk_update", user_id: staff_b.id, company_ids: [ other_client_b.id ])

    expect(history(admin_a)[:text]).not_to match(/Bravo|company_assignments/)
    expect(AuditLog.where(action: "company_assignments#bulk_update").pluck(:organization_id).uniq).to eq([ firm_b.id ])
    changes = AuditLog.where(organization_id: firm_b.id).flat_map { |log| Array(log.metadata["record_changes"]) }
    expect(changes.map { |change| change.values_at("record_type", "event") }).to include(%w[CompanyAssignment created], %w[CompanyAssignment deleted], %w[User updated])
    expect(AuditLog.where(organization_id: firm_b.id)).to all(have_attributes(actor_name: "Alex Platform", ip_address: "127.0.0.1"))
  end

  it "files saving the same client access again under that person's firm too" do
    create(:company_assignment, user: staff_b, company: client_b)
    staff_b.update_columns(explicit_company_assignments: true)
    send_json(:put, "company_assignments/bulk_update", user_id: staff_b.id, company_ids: [ client_b.id ])

    expect(history(admin_a)[:text]).not_to match(/Bravo|company_assignments/)
    expect(AuditLog.where(action: "company_assignments#bulk_update").pluck(:organization_id)).to eq([ firm_b.id ])
  end

  it "files a platform admin's edit of another firm in that firm's history only" do
    send_json(:patch, "organizations/#{firm_b.id}", organization: { name: "Firm Bravo Renamed" })

    expect(history(admin_a)[:text]).not_to match(/Bravo|organizations#/)
    expect(lines(admin_b)).to include([ "organizations#update", "Name", "Firm Bravo", "Firm Bravo Renamed" ])
  end

  it "files a platform admin's edit of another firm's login in that firm's history only" do
    send_json(:patch, "users/#{staff_b.id}", user: { name: "Bravo Worker Renamed" })

    expect(history(admin_a)[:text]).not_to match(/Bravo|users#/)
    expect(lines(admin_b)).to include([ "users#updated", "Name", "Bravo Worker", "Bravo Worker Renamed" ])
  end

  it "files a platform admin's work on another firm's client under that client and firm only" do
    employee = create(:employee, company: client_b, first_name: "Bravo", last_name: "Employee", city: "Tamuning")
    send_json(:patch, "employees/#{employee.id}", company: client_b, employee: { city: "Dededo" })

    expect(history(admin_a)[:text]).not_to match(/Bravo|Dededo/)
    expect(lines(admin_b)).to include([ "employees#update", "City", "Tamuning", "Dededo" ])
    expect(AuditLog.find_by!(action: "employees#update")).to have_attributes(company_id: client_b.id, organization_id: firm_b.id)
  end

  describe "records that name no client or firm of their own" do
    def collect
      Current.audit_changes = AuditChanges.new
      Current.request_id = "spec-request"
      Current.ip_address = "192.0.2.7"
      yield
    end

    def carried(**filed_under)
      AuditLog.record!(user: platform_admin, action: "spec#saved", record_type: "spec", **filed_under).metadata.to_json
    end

    it "belong to whoever the record they hang on belongs to" do
      preference = nil
      collect do
        preference = PortalNotificationPreference.create!(user: staff_b, category: PortalNotificationPreference::MUTABLE_CATEGORIES.first, delivery_mode: "off")
      end
      expect(Current.audit_changes.waiting_owners).to eq([ [ nil, firm_b.id ] ])
      expect(carried(company_id: nil, organization_id: firm_a.id)).not_to include("record_changes")
      expect(carried(company_id: client_a.id)).not_to include("record_changes")
      expect(carried(company_id: nil, organization_id: firm_b.id)).to include("PortalNotificationPreference", preference.id.to_s)
    end

    it "keep no values anywhere when their owner isn't known" do
      rule = PayComponentTaxRule.create!(PrevailingWageCashFringeTaxRuleSeed::ATTRIBUTES.merge(company: nil, component_key: "spec_everyone", display_name: "For everyone"))
      collect { rule.update!(display_name: "For everyone, renamed") }
      expect(Current.audit_changes.waiting_owners).to be_empty
      [ { company_id: nil, organization_id: firm_a.id }, { company_id: nil, organization_id: firm_b.id }, { company_id: client_a.id } ].each do |filed_under|
        expect(carried(**filed_under)).not_to include("record_changes")
      end
    end

    it "leave an invoice for a taxpayer to the Tax log, which only names what changed" do
      book = firm_a.finance_books.find_by!(is_default: true)
      collect do
        taxpayer = create(:invoice_recipient, company: nil, organization: firm_a, finance_book: book, name: "Casey Taxpayer", tax_practice_origin: true)
        create(:invoice, company: nil, organization: firm_a, finance_book: book, tax_practice_origin: true, invoice_recipient: taxpayer, total_amount: 432)
      end
      expect(carried(company_id: nil, organization_id: firm_a.id)).not_to match(/Casey|432|InvoiceRecipient|"Invoice"/)
      changes = Current.audit_changes.take(company_id: nil, organization_id: firm_a.id, tax: true).first.fetch("record_changes")
      expect(changes.map { |change| change["record_type"] }).to include("InvoiceRecipient", "Invoice")
      expect(changes.find { |change| change["record_type"] == "Invoice" }["redacted_fields"]).to include("invoice_number", "due_date")
      expect(changes.flat_map(&:keys)).not_to include("name", "before_values", "after_values")
    end

    it "takes nothing for an entry whose client is another firm's" do
      collect { client_b.update!(city: "Dededo") }
      wrong = AuditLog.create!(user: platform_admin, company_id: client_b.id, organization_id: firm_a.id, action: "spec#direct", record_type: "spec")
      expect(wrong.metadata.to_json).not_to include("Dededo")
      expect(carried(company_id: client_b.id, organization_id: firm_a.id)).to include("Dededo")
      expect(AuditLog.order(:id).last.organization_id).to eq(firm_b.id)
    end
  end
end
