# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Firm Operations entitlement on switchless write paths", type: :request do
  firm_ops = PlatformEntitlements::FirmOperations

  # Every routed verb on a Firm Operations controller, with placeholder IDs.
  # New routes on these controllers join the sweep automatically.
  firm_ops_routes = Rails.application.routes.routes.flat_map do |route|
    controller = route.defaults[:controller]
    next [] unless controller && firm_ops.controller?(controller)

    path = route.path.spec.to_s.sub("(.:format)", "").gsub(/:\w+/, "999")
    route.verb.split("|").map { |verb| { verb: verb, path: path, controller: controller, action: route.defaults[:action] } }
  end.uniq.freeze

  mutating_routes = firm_ops_routes.reject do |route|
    firm_ops.read_request?(controller_path: route[:controller], action_name: route[:action], request_method: route[:verb])
  end.freeze

  let(:home) { create(:company) }
  let(:organization) { home.organization }
  let(:admin) { create(:user, company: home, organization: organization, role: "admin") }
  let(:book) { FinanceBook.default_for!(organization) }
  let(:headers) do
    { "X-Company-Id" => home.id.to_s, "X-Organization-Id" => organization.id.to_s, "X-Finance-Book-Id" => book.id.to_s }
  end
  let(:token_secret) do
    FinanceApiToken.issue!(finance_book: book, actor: admin, name: "Agent", scopes: %w[read draft_write]).last
  end

  before do
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(admin)
    allow(TaxWorkHours::Configuration).to receive(:current).and_return(TaxWorkHours::Configuration.new(base_url: nil, secret: nil))
  end

  def entitle!(enforcement_mode, modules = [])
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
                                    enforcement_mode: enforcement_mode, enabled_module_keys: modules, reason: "Firm Operations spec")
  end

  def request_headers(route)
    return headers unless route[:controller] == "api/v1/finance/access"

    headers.except("X-Company-Id").merge("Authorization" => "Bearer #{token_secret}")
  end

  def call(route)
    process(route[:verb].downcase.to_sym, route[:path], params: {}, headers: request_headers(route))
  end

  def refused?
    response.status == 403 && response.parsed_body.is_a?(Hash) &&
      response.parsed_body["code"] == PlatformEntitlements::FirmOperations::ERROR_CODE
  end

  def business_counts
    [ Invoice, InvoicePayment, InvoiceCreditNote, InvoiceSendSchedule, InvoiceRecurrence, InvoiceRecipient,
      InvoiceBillingProfile, InvoiceChatSession, InvoiceChatMessage, FinanceBook, FinanceApiToken, Expense,
      ExpenseVendor, ExpensePayment, GeneralTransmittal, ClientProfitabilitySetting, WorkHourImport ].map(&:count)
  end

  describe "route coverage" do
    it "covers every Firm Operations controller named in the spec" do
      expected = %w[
        invoices invoice_payments invoice_credit_notes invoice_send_schedules invoice_recurrences invoice_recipients
        invoice_billing_profiles invoice_chat_sessions finance_books finance_api_tokens expenses expense_vendors
        expense_payments general_transmittals client_profitability
      ].map { |name| "api/v1/admin/#{name}" } + %w[api/v1/finance/access]

      expect(expected).to all(satisfy { |path| firm_ops.controller?(path) })
      expect(mutating_routes.map { |route| route[:controller] }.uniq).to match_array(expected)
    end

    it "gates every invoice assistant write action" do
      gated = mutating_routes.select { |route| route[:controller] == "api/v1/admin/invoice_chat_sessions" }.map { |route| route[:action] }
      expect(gated).to include("create", "update", "destroy", "restore", "message", "restore_preview", "confirm")
    end

    it "keeps only reviewed read-only POST actions open" do
      open_writes = firm_ops_routes.reject { |route| route[:verb].in?(%w[GET HEAD]) } - mutating_routes
      expect(open_writes.map { |route| [ route[:controller], route[:action] ] }).to contain_exactly(
        [ "api/v1/admin/invoices", "preview_pdf" ],
        [ "api/v1/admin/invoice_billing_profiles", "sample_pdf" ],
        [ "api/v1/admin/general_transmittals", "preview_pdf" ]
      )
    end
  end

  context "when the organization is enforced without org.firm_ops" do
    before { entitle!("enforced") }

    mutating_routes.each do |route|
      it "refuses #{route[:verb]} #{route[:path]} with 403 module_not_entitled" do
        token_secret
        expect { call(route) }.not_to change { business_counts }
        expect(response).to have_http_status(:forbidden), response.body
        expect(response.parsed_body).to eq(
          "error" => PlatformEntitlements::FirmOperations::ERROR_MESSAGE, "code" => "module_not_entitled", "module_key" => "org.firm_ops"
        )
      end
    end

    it "keeps historical records readable" do
      profile = create(:invoice_billing_profile, organization: organization, finance_book: book)
      recipient = create(:invoice_recipient, organization: organization, finance_book: book, company: nil)
      invoice = create(:invoice, :with_line_item, company: home, organization: organization, finance_book: book,
                                                  invoice_billing_profile: profile, invoice_recipient: recipient)

      %w[
        invoices invoice_recipients invoice_billing_profiles invoice_recurrences invoice_send_schedules
        invoice_chat_sessions finance_books finance_api_tokens finance_overview invoice_receivables expenses
        expense_vendors general_transmittals
      ].each do |resource|
        get "/api/v1/admin/#{resource}", headers: headers
        expect(response).to have_http_status(:ok), "GET #{resource}: #{response.body}"
      end

      get "/api/v1/admin/invoices/#{invoice.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("invoice", "id")).to eq(invoice.id)

      post "/api/v1/admin/invoice_billing_profiles/#{profile.id}/sample_pdf", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")

      post "/api/v1/admin/invoices/#{invoice.id}/preview_pdf", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.media_type).to eq("application/pdf")

      transmittal = create(:general_transmittal, :with_item, company: home)
      post "/api/v1/admin/general_transmittals/#{transmittal.id}/preview_pdf", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.media_type).to eq("application/pdf")

      get "/api/v1/admin/client_profitability", headers: headers
      expect(response).to have_http_status(:ok), response.body

      token_headers = request_headers(controller: "api/v1/finance/access")
      get "/api/v1/finance/invoices/#{invoice.id}", headers: token_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("invoice", "id")).to eq(invoice.id)
    end

    %w[manager accountant].each do |role|
      it "refuses a #{role} on role, not on the plan, for admin-only finance writes" do
        staff = create(:user, company: home, organization: organization, role: role)
        allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(staff)

        post "/api/v1/admin/expenses", params: { expense: { description: "Supplies" } }, headers: headers
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to eq("error" => "Admin access required")

        patch "/api/v1/admin/finance_books/#{book.id}", params: { finance_book: { name: "Renamed" } }, headers: headers
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to eq("error" => "Admin access required")
      end
    end

    it "refuses a read-only finance key on scope, not on the plan, for draft writes" do
      read_only = FinanceApiToken.issue!(finance_book: book, actor: admin, name: "Reader", scopes: %w[read]).last
      token_headers = headers.except("X-Company-Id").merge("Authorization" => "Bearer #{read_only}")

      expect { post "/api/v1/finance/invoices", params: {}, headers: token_headers }.not_to change { business_counts }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => "This key cannot edit invoice drafts")

      patch "/api/v1/finance/invoices/999", params: {}, headers: token_headers
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => "This key cannot edit invoice drafts")
    end
  end

  {
    "a legacy organization with no entitlement row" => nil,
    "an advisory organization without org.firm_ops" => [ "advisory", [] ],
    "an enforced organization with org.firm_ops" => [ "enforced", [ "org.firm_ops" ] ]
  }.each do |label, entitlement|
    it "never refuses writes for #{label}" do
      entitle!(*entitlement) if entitlement
      token_secret

      aggregate_failures do
        mutating_routes.each do |route|
          call(route)
          expect(refused?).to be(false), "#{route[:verb]} #{route[:path]} was refused: #{response.body}"
        end
      end
    end
  end

  it "lets an entitled organization write after the same request was refused" do
    entitlement = entitle!("enforced")
    post "/api/v1/admin/expense_vendors", params: { expense_vendor: { name: "Office supplier" } }, headers: headers
    expect(refused?).to be(true)

    entitlement.update!(superseded_at: Time.current)
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 2,
                                    enforcement_mode: "enforced", enabled_module_keys: [ "org.firm_ops" ], reason: "Add Firm Operations")
    expect { post "/api/v1/admin/expense_vendors", params: { expense_vendor: { name: "Office supplier" } }, headers: headers }
      .to change(ExpenseVendor, :count).by(1)
    expect(response).to have_http_status(:created), response.body
  end

  it "checks the selected organization, not the actor's own, for a super admin" do
    other = create(:company)
    super_admin = create(:user, company: home, organization: organization, role: "super_admin")
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user).and_return(super_admin)
    OrganizationEntitlement.create!(organization: other.organization, effective_on: PayrollBusinessClock.today, version: 1,
                                    enforcement_mode: "enforced", enabled_module_keys: [], reason: "Firm Operations spec")
    other_book = FinanceBook.default_for!(other.organization)

    post "/api/v1/admin/expense_vendors", params: { expense_vendor: { name: "Office supplier" } },
                                          headers: { "X-Organization-Id" => other.organization_id.to_s, "X-Finance-Book-Id" => other_book.id.to_s }
    expect(refused?).to be(true)

    post "/api/v1/admin/expense_vendors", params: { expense_vendor: { name: "Office supplier" } }, headers: headers.except("X-Company-Id")
    expect(response).to have_http_status(:created), response.body
  end
end
