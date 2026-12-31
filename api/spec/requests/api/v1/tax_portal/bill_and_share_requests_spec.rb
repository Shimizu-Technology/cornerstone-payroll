# frozen_string_literal: true

require "rails_helper"

# p2.57: "Your bill" and asking to share a profile, in the Tax Client Portal.
# Run under the real non-owner payroll_app role, so the policies are proven
# with the controllers: another client, another firm, a hidden return, an
# archived client and a link without the taxpayer's own authority never read
# a bill or a share request.
RSpec.describe "Tax Client Portal bill and share requests", type: :request do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:base_domain) { "portal-base.example.test" }
  let(:issuer) { "https://clerk.example.test" }
  let(:portal_origin) { "https://palm-tax.portal.#{base_domain}" }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(signing_key) }
  let(:jwks_fetch) { ->(_uri) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] } }

  let!(:org) { create(:organization, name: "Palm Tax Services", portal_host_label: "palm-tax") }
  let!(:company) { create(:company, organization: org) }
  let!(:admin) { create(:user, organization: org, company: company, role: :org_admin, clerk_id: "user_p257_admin", name: "Lani Demo") }
  let!(:employee) { create(:user, organization: org, company: nil, role: :tax_only, clerk_id: "user_p257_employee") }
  let!(:other_org) { create(:organization, name: "Reef Tax Services", portal_host_label: "reef-tax") }
  let!(:rosa) { client!("Rosa") }
  let!(:neighbor) { client!("Neighbor") }
  let!(:tax_return) do
    return!(rosa, base_fee_cents: 40_000, amount_paid_cents: 25_000, bill_shared: true, bill_due_on: Date.new(2027, 4, 15),
      payment_notes: "Internal payment note", notes: "Internal staff note",
      fee_line_items: [ { "label" => "Internal fee line", "amount_cents" => 5_000 } ], discount_amount_cents: 5_000,
      discount_reason: "Internal discount reason")
  end
  let!(:taxpayer) { portal_user!("rosa") }
  let!(:helper) { portal_user!("helper") }
  let!(:self_link) { link!(rosa, taxpayer) }

  around do |example|
    previous = %w[TAX_PORTAL_BASE_DOMAIN REQUIRE_MFA CLERK_SECRET_KEY].to_h { |key| [ key, ENV[key] ] }
    ENV["TAX_PORTAL_BASE_DOMAIN"] = base_domain
    ENV["REQUIRE_MFA"] = "false"
    ENV["CLERK_SECRET_KEY"] = nil
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
    example.run
  ensure
    previous.each { |key, value| ENV[key] = value }
    TaxPortalOriginRegistry.invalidate!
    RlsDatabase.reset_isolated_runtime_cache!
  end

  before do
    verifier = ClerkTokenVerifier.new(
      env: { "CLERK_ISSUER" => issuer, "CLERK_AUTHORIZED_PARTIES" => "https://payroll.example.test",
             "TAX_PORTAL_BASE_DOMAIN" => base_domain },
      cache: ActiveSupport::Cache::MemoryStore.new, http_get: jwks_fetch
    )
    allow(ClerkTokenVerifier).to receive(:new).and_return(verifier)
    tax_workspace_on!(org)
    tax_grant!(admin, org, tax_role: "admin")
    tax_grant!(employee, org)
    TenantScope.as_system(reason: "Turn on the client portal in the p2.57 spec") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current, turned_on_by: admin)
    end
    as_tax_staff(org) do
      TaxPracticeSetting.create!(organization: org, payment_instructions: "Pay by check to Palm Tax Services, 1 Demo Street.")
    end
    TaxPortalOriginRegistry.invalidate!
  end

  def client!(first_name, **attributes)
    as_tax_staff(org) { TaxClient.create!(organization: org, first_name: first_name, last_name: "Demo", **attributes) }
  end

  def return!(client, **attributes)
    as_tax_staff(org) do
      TaxReturn.create!({ organization: org, tax_client: client, tax_year: 2026, form_type: "1040", portal_visible: true }.merge(attributes))
    end
  end

  def portal_user!(label)
    create(:user, organization: org, company: nil, role: :tax_client, clerk_id: "user_p257_#{label}", email: "#{label}.p257@example.test")
  end

  def link!(client, user, relationship: "self", basis: nil, consent: nil, document: nil)
    as_tax_staff(org) do
      TaxClientAccountLink.create!(organization: org, tax_client: client, user: user, relationship: relationship,
        authorization_basis: basis, tax_return_consent: consent, authority_document: document, status: "active",
        accepted_at: Time.current)
    end
  end

  def portal(user)
    claims = { sub: user.clerk_id, iss: issuer, azp: portal_origin, exp: 5.minutes.from_now.to_i, iat: Time.current.to_i,
               sid: "sess_p257", fva: [ 0, 0 ], two_factor_enabled: true }
    { "Authorization" => "Bearer #{JWT.encode(claims, signing_key, 'RS256', kid: jwk.kid)}", "Origin" => portal_origin,
      "REMOTE_ADDR" => "192.0.2.57", "User-Agent" => "p2.57 spec" }
  end

  def shown_bill(user = taxpayer, id: tax_return.id)
    get "/api/v1/tax_portal/returns/#{id}", headers: portal(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("return").fetch("bill")
  end

  def linked_invoice!
    book = org.finance_books.find_by!(is_default: true)
    profile = create(:invoice_billing_profile, organization: org, finance_book: book, is_default: true)
    recipient = create(:invoice_recipient, company: nil, organization: org, finance_book: book, tax_practice_origin: true)
    create(:invoice, company: nil, organization: org, finance_book: book, tax_practice_origin: true,
      invoice_billing_profile: profile, invoice_recipient: recipient, invoice_date: Date.new(2027, 1, 5), due_date: Date.new(2027, 2, 4),
      line_items: [ InvoiceLineItem.new(line_kind: "service_fee", item_name: "Tax preparation", description: "Tax preparation",
        quantity: 1, rate: 400, position: 0) ]).tap { |invoice| update!(amount_paid_cents: 0, linked_invoice_id: invoice.id) }
  end

  def invite!(request, email: request.fetch("email"))
    post "/api/v1/tax_practice/clients/#{rosa.id}/portal_access/invitations", headers: tax_sign_in(admin), as: :json,
      params: { invitation: { relationship: "authorized_representative", authorization_basis: "sec_7216_disclosure_consent",
        invited_email: email, tax_return_consent_id: request.fetch("tax_return_consent_id") } }
  end

  def update!(**attributes)
    as_tax_staff(org) { TaxReturn.find(tax_return.id).update!(**attributes) }
  end

  def sign!(user = taxpayer, **body)
    template = TaxComplianceTemplate::DEFAULTS.fetch("portal_third_party_access")
    post "/api/v1/tax_portal/consents/portal_third_party_access/sign", headers: portal(user), as: :json, params: {
      typed_signature_name: "Rosa Demo", affirmative_consent: true, disclosure_version: template.fetch(:version),
      template_sha256: template.fetch(:body_sha256), recipient_name: "Tomas Demo", recipient_email: " Tomas@Example.test ",
      recipient_relationship: "relative" }.merge(body)
  end

  def staff_requests(user = admin, **params)
    get "/api/v1/tax_practice/portal_share_requests", headers: tax_sign_in(user), params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  describe "the bill" do
    it "shows the fee, paid, balance, due date and how to pay, and nothing internal" do
      enforce_as_runtime_role!
      expect(shown_bill).to eq("fee_cents" => 40_000, "paid_cents" => 25_000, "credit_cents" => 0, "overpaid_cents" => 0,
        "balance_cents" => 15_000, "status" => "partially_paid", "due_on" => "2027-04-15", "how_to_pay" => "Pay by check to Palm Tax Services, 1 Demo Street.")
      expect(response.body).not_to include("Internal")

      get "/api/v1/tax_portal/returns", headers: portal(taxpayer)
      expect(response.parsed_body.fetch("returns").sole.fetch("bill")).to include("balance_cents" => 15_000)
      expect(response.body).not_to include("Internal")
    end

    it "is nothing at all until staff share it, and says a waived fee is waived without an amount" do
      update!(bill_shared: false)
      expect(shown_bill).to be_nil

      update!(bill_shared: true, payment_status: "waived")
      expect(shown_bill).to eq("status" => "waived")

      update!(payment_status: "unpaid", base_fee_cents: 0, fee_line_items: [], discount_amount_cents: 0, amount_paid_cents: 0)
      expect(shown_bill).to be_nil
    end

    it "tells a real overpayment on the return apart from a credit" do
      update!(amount_paid_cents: 45_000)
      expect(shown_bill).to include("paid_cents" => 45_000, "credit_cents" => 0, "overpaid_cents" => 5_000, "balance_cents" => 0,
        "status" => "paid")
    end

    it "uses the sent invoice's live amounts, never the invoice and the return together" do
      invoice = linked_invoice!

      # A draft isn't a bill yet: the return's own amounts show.
      expect(shown_bill).to include("fee_cents" => 40_000, "paid_cents" => 0, "due_on" => "2027-04-15")

      invoice.issue!(actor: admin)
      InvoicePayment.create!(invoice: invoice, organization: org, amount: 100, received_on: Date.new(2027, 1, 6),
        payment_method: "check", recorded_by: admin)
      InvoiceCreditNote.create!(invoice: invoice, organization: org, credit_number: "CN-1", total_amount: 50,
        issue_date: Date.new(2027, 1, 7), reason: "Sample credit", status: "issued")
      # Changing the return's fee doesn't change a bill that went out. Not
      # copied to the return yet, and still right for the client.
      update!(base_fee_cents: 90_000)
      enforce_as_runtime_role!
      expect(shown_bill).to include("fee_cents" => 40_000, "paid_cents" => 10_000, "credit_cents" => 5_000, "overpaid_cents" => 0,
        "balance_cents" => 25_000, "due_on" => "2027-02-04", "status" => "partially_paid")
    end

    it "shows no bill once the linked invoice is voided" do
      invoice = linked_invoice!
      invoice.issue!(actor: admin)
      invoice.void!(actor: admin, reason: "Sample void")
      enforce_as_runtime_role!
      expect(shown_bill).to be_nil
    end

    it "never shows to a link without the taxpayer's own authority" do
      evidence = clean_tax_document!(tax_return)
      consent = tax_consent!(rosa, evidence, purpose: "portal_third_party_access", recipient_name: "Helper Demo")
      link!(rosa, helper, relationship: "authorized_representative", basis: "sec_7216_disclosure_consent", consent: consent)
      enforce_as_runtime_role!

      get "/api/v1/tax_portal/returns/#{tax_return.id}", headers: portal(helper)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("return").fetch("bill")).to be_nil
      expect(response.body).not_to match(/40000|25000|15000|Palm Tax Services, 1 Demo/)
    end

    it "is never reached from another client, a hidden return or an archived client" do
      foreign = return!(neighbor, base_fee_cents: 77_700, bill_shared: true)
      hidden = return!(rosa, tax_year: 2025, base_fee_cents: 88_800, bill_shared: true, portal_visible: false)
      enforce_as_runtime_role!

      [ foreign, hidden ].each do |target|
        get "/api/v1/tax_portal/returns/#{target.id}", headers: portal(taxpayer)
        expect(response).to have_http_status(:not_found)
      end
      get "/api/v1/tax_portal/returns", headers: portal(taxpayer)
      expect(response.parsed_body.fetch("returns").pluck("id")).to eq([ tax_return.id ])
      expect(response.body).not_to match(/77700|88800/)

      as_tax_staff(org) { TaxClient.find(rosa.id).archive!(admin) }
      get "/api/v1/tax_portal/returns/#{tax_return.id}", headers: portal(taxpayer)
      expect(response.body).not_to match(/40000|25000|15000/)
    end
  end

  describe "asking to share" do
    it "records who, their email and how they're related, outside the signed text, and waits for the firm" do
      enforce_as_runtime_role!
      sign!
      expect(response).to have_http_status(:created), response.body
      consent = response.parsed_body.fetch("consent")
      expect(consent.fetch("disclosure_text")).to include("Tomas Demo")
      expect(consent.fetch("disclosure_text")).not_to match(/tomas@example/i)
      expect(Digest::SHA256.hexdigest(consent.fetch("disclosure_text"))).to eq(consent.fetch("disclosure_text_sha256"))

      get "/api/v1/tax_portal/account_links", headers: portal(taxpayer)
      expect(response.parsed_body.fetch("share_requests").sole).to include("person_name" => "Tomas Demo",
        "email" => "tomas@example.test", "relationship" => "relative", "status" => "waiting", "consent_id" => consent.fetch("id"))

      body = staff_requests
      expect(body).to include("can_invite" => true)
      expect(body.fetch("share_requests").sole).to include("tax_client_id" => rosa.id, "client_name" => "Demo, Rosa",
        "email" => "tomas@example.test", "link_relationship" => "authorized_representative",
        "tax_return_consent_id" => consent.fetch("id"))
      # A Tax employee sees there is something to do, not the email.
      expect(staff_requests(employee)).to include("can_invite" => false, "share_requests" => [ include("email" => nil) ])
      expect(tax_audit_entries.map { |entry| entry.metadata.to_json }.join).not_to match(/tomas/i)
    end

    it "needs an email and a relationship, and records nothing without them" do
      { { recipient_email: "not-an-email" } => "tax_consent_recipient_email_invalid",
        { recipient_email: nil } => "tax_consent_recipient_email_invalid",
        { recipient_relationship: "boss" } => "tax_consent_recipient_relationship_invalid" }.each do |body, code|
        sign!(**body)
        expect(response).to have_http_status(:unprocessable_content), body.inspect
        expect(response.parsed_body).to include("code" => code)
      end
      expect(as_tax_staff(org) { [ TaxReturnConsent.count, TaxPortalShareRequest.count ] }).to eq([ 0, 0 ])
    end

    it "closes when staff invite the person from the signed form, and stays closed" do
      sign!
      request = staff_requests.fetch("share_requests").sole
      post "/api/v1/tax_practice/clients/#{rosa.id}/portal_access/invitations", headers: tax_sign_in(admin), as: :json,
        params: { invitation: { relationship: request.fetch("link_relationship"), authorization_basis: "sec_7216_disclosure_consent",
          invited_email: request.fetch("email"), tax_return_consent_id: request.fetch("tax_return_consent_id") } }
      expect(response).to have_http_status(:created), response.body
      link_id = response.parsed_body.dig("link", "id")

      expect(staff_requests.fetch("share_requests")).to eq([])
      stored = as_tax_staff(org) { TaxPortalShareRequest.find(request.fetch("id")) }
      expect(stored).to have_attributes(status: "invited", tax_client_account_link_id: link_id, closed_by_id: admin.id)
      get "/api/v1/tax_portal/account_links", headers: portal(taxpayer)
      expect(response.parsed_body.fetch("share_requests")).to eq([])
      expect(response.parsed_body.fetch("links").pluck("status")).to contain_exactly("active", "invited")
    end

    it "invites only the address the client named, whatever has become of their request" do
      sign!
      request = staff_requests.fetch("share_requests").sole
      invite!(request, email: "someone.else@example.test")
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body).to eq("code" => "share_request_email_mismatch", "error" => "Rosa asked you to invite " \
        "tomas@example.test. To invite a different address, revoke this consent under Client consents, then ask them to sign " \
        "the form again in their portal with the new address.")
      expect(staff_requests.fetch("share_requests").pluck("id")).to eq([ request.fetch("id") ])
      expect(as_tax_staff(org) { TaxClientAccountLink.invited.count }).to eq(0)
      refusal = tax_audit_entries.select { |entry| entry.metadata["code"] == "share_request_email_mismatch" }.sole
      expect([ refusal.reason, refusal.metadata.to_json ].join).not_to match(/tomas|someone|rosa/i)

      invite!(request, email: " TOMAS@Example.test ")
      expect(response).to have_http_status(:created), response.body
      expect(as_tax_staff(org) { TaxPortalShareRequest.find(request.fetch("id")).status }).to eq("invited")

      sign!(recipient_name: "Ana Demo", recipient_email: "ana@example.test")
      second = staff_requests.fetch("share_requests").sole
      post "/api/v1/tax_practice/portal_share_requests/#{second.fetch("id")}/dismiss", headers: tax_sign_in(admin), as: :json
      invite!(second, email: "ana.new@example.test")
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body).to include("code" => "share_request_email_mismatch")
      expect(as_tax_staff(org) { TaxPortalShareRequest.find(second.fetch("id")).status }).to eq("dismissed")
      # Staff may still change their mind about the person the client named.
      invite!(second)
      expect(response).to have_http_status(:created), response.body

      # The steps it names: revoke the consent, and the same person can be shared with again at the new address.
      sign!(recipient_name: "Ana Demo", recipient_email: "ana.new@example.test")
      expect(response).to have_http_status(:conflict), response.body
      post "/api/v1/tax_practice/clients/#{rosa.id}/consents/#{second.fetch("tax_return_consent_id")}/revoke",
        headers: tax_sign_in(admin), as: :json, params: { reason: "Sample new address" }
      expect(response).to have_http_status(:ok), response.body
      sign!(recipient_name: "Ana Demo", recipient_email: "ana.new@example.test")
      expect(response).to have_http_status(:created), response.body
      invite!(staff_requests.fetch("share_requests").sole)
      expect(response).to have_http_status(:created), response.body
    end

    it "keeps to that address when an expired invitation is sent again" do
      sign!
      request = staff_requests.fetch("share_requests").sole
      invite!(request)
      link_id = response.parsed_body.dig("link", "id")
      as_tax_staff(org) { TaxClientAccountLink.where(id: link_id).update_all(invite_expires_at: 1.minute.ago) }

      invite!(request, email: "someone.else@example.test")
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body).to include("code" => "share_request_email_mismatch")
      expect(as_tax_staff(org) { TaxClientAccountLink.where(invited_email: "someone.else@example.test").count }).to eq(0)
      invite!(request)
      expect(response).to have_http_status(:created), response.body
    end

    it "lets a Tax admin say no once; the client sees it, and a revoked consent stops waiting" do
      sign!
      id = staff_requests.fetch("share_requests").sole.fetch("id")
      post "/api/v1/tax_practice/portal_share_requests/#{id}/dismiss", headers: tax_sign_in(employee), as: :json
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/tax_practice/portal_share_requests/#{id}/dismiss", headers: tax_sign_in(admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/tax_practice/portal_share_requests/#{id}/dismiss", headers: tax_sign_in(admin), as: :json
      expect(response.parsed_body).to include("code" => "share_request_closed")
      get "/api/v1/tax_portal/account_links", headers: portal(taxpayer)
      expect(response.parsed_body.fetch("share_requests").sole).to include("status" => "dismissed")

      sign!(recipient_name: "Ana Demo", recipient_email: "ana@example.test")
      consent_id = response.parsed_body.dig("consent", "id")
      expect(staff_requests.fetch("share_requests").size).to eq(1)
      post "/api/v1/tax_portal/consents/#{consent_id}/revoke", headers: portal(taxpayer), as: :json
      expect(staff_requests.fetch("share_requests")).to eq([])
    end

    it "keeps requests from another client, another firm, an archived client and a view-only link" do
      sign!
      evidence = clean_tax_document!(tax_return)
      consent = tax_consent!(rosa, evidence, purpose: "portal_third_party_access", recipient_name: "Helper Demo")
      link!(rosa, helper, relationship: "authorized_representative", basis: "sec_7216_disclosure_consent", consent: consent)
      other_user = portal_user!("neighbor")
      link!(neighbor, other_user)
      other_admin = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_p257_reef")
      tax_workspace_on!(other_org)
      tax_grant!(other_admin, other_org, tax_role: "admin")
      enforce_as_runtime_role!

      [ helper, other_user ].each do |user|
        get "/api/v1/tax_portal/account_links", headers: portal(user)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.fetch("share_requests")).to eq([])
        expect(response.body).not_to match(/tomas/i)
      end
      sign!(helper)
      expect(response).to have_http_status(:forbidden)
      expect(staff_requests(other_admin).fetch("share_requests")).to eq([])
      expect(staff_requests(admin, client_id: neighbor.id).fetch("share_requests")).to eq([])

      as_tax_staff(org) { TaxClient.find(rosa.id).archive!(admin) }
      expect(staff_requests.fetch("share_requests")).to eq([])
    end
  end

  describe "what a shared person sees" do
    let!(:last_year) { return!(rosa, tax_year: 2025) }

    def shared!(**scope)
      consent = tax_consent!(rosa, clean_tax_document!(tax_return), purpose: "portal_third_party_access", recipient_name: "Helper Demo", **scope)
      link!(rosa, helper, relationship: "authorized_representative", basis: "sec_7216_disclosure_consent", consent: consent)
      consent
    end

    def file!(on)
      clean_tax_document!(on).tap do |document|
        TenantScope.as_tax_system(reason: "Show a spec file", actor: "spec") { TaxReturnDocument.where(id: document.id).update_all(client_visible: true) }
      end
    end

    def statuses(on, file)
      [ "returns/#{on.id}", "returns/#{on.id}/documents", "returns/#{on.id}/documents/#{file.id}/download" ].map do |path|
        get "/api/v1/tax_portal/#{path}", headers: portal(helper)
        response.status
      end
    end

    before do
      allow_any_instance_of(TaxDocumentStorage).to receive(:signed_url).and_return("https://files.example.test/sample")
    end

    { "one year" => -> { { tax_year: 2026 } }, "one return" => -> { { tax_return: tax_return } } }.each do |label, scope|
      it "is only what a consent for #{label} covers: list, return, files and downloads" do
        shared!(**instance_exec(&scope))
        files = [ tax_return, last_year ].map { |row| file!(row) }
        enforce_as_runtime_role!

        get "/api/v1/tax_portal/returns", headers: portal(helper)
        expect(response.parsed_body.fetch("returns").pluck("id")).to eq([ tax_return.id ])
        expect(statuses(tax_return, files.first)).to eq([ 200, 200, 200 ])
        expect(statuses(last_year, files.last)).to eq([ 404, 404, 404 ])

        # The taxpayer still sees everything.
        get "/api/v1/tax_portal/returns", headers: portal(taxpayer)
        expect(response.parsed_body.fetch("returns").pluck("id")).to contain_exactly(tax_return.id, last_year.id)
      end
    end

    it "is every published return when the consent names no year" do
      shared!
      enforce_as_runtime_role!
      get "/api/v1/tax_portal/returns", headers: portal(helper)
      expect(response.parsed_body.fetch("returns").pluck("id")).to contain_exactly(tax_return.id, last_year.id)
    end

    it "never opens another year's file through a consent's signed copy" do
      shared!(tax_year: 2026)
      other = tax_consent!(rosa, file!(last_year), purpose: "third_party_disclosure", recipient_name: "Sample Bank", tax_year: 2026)
      enforce_as_runtime_role!
      get "/api/v1/tax_portal/consents/#{other.id}/download", headers: portal(helper)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/tax_portal/consents/#{other.id}", headers: portal(helper)
      expect(response.parsed_body.fetch("consent")).to include("signed_document_id" => nil)
      get "/api/v1/tax_portal/consents/#{other.id}/download", headers: portal(taxpayer)
      expect(response).to have_http_status(:ok), response.body
    end

    describe "of the client's consents" do
      let!(:other_year) { tax_consent!(rosa, clean_tax_document!(last_year), purpose: "third_party_disclosure", recipient_name: "Sample Bank", tax_year: 2025) }
      let!(:other_return) { tax_consent!(rosa, clean_tax_document!(last_year), purpose: "third_party_disclosure", recipient_name: "Sample Lender", tax_return: last_year) }
      let!(:whole_client) { tax_consent!(rosa, clean_tax_document!(tax_return), purpose: "third_party_disclosure", recipient_name: "Sample Trust") }
      let!(:this_return) { tax_consent!(rosa, clean_tax_document!(tax_return), purpose: "third_party_disclosure", recipient_name: "Sample Insurer", tax_return: tax_return) }

      # A consent signed in the portal downloads its text, with no document behind it.
      def portal_signed!(**scope)
        sign!(recipient_name: "Ana Demo", recipient_email: "ana@example.test", **scope)
        expect(response).to have_http_status(:created), response.body
        response.parsed_body.dig("consent", "id")
      end

      def listed(user)
        get "/api/v1/tax_portal/consents", headers: portal(user)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.fetch("consents").pluck("id")
      end

      { "one year" => -> { { tax_year: 2026 } }, "one return" => -> { { tax_return: tax_return } } }.each do |label, scope|
        it "is only what a consent for #{label} covers: list, detail and download" do
          signed = portal_signed!(tax_year: 2025)
          own = shared!(**instance_exec(&scope))
          enforce_as_runtime_role!

          expect(listed(helper)).to contain_exactly(own.id, this_return.id)
          [ signed, other_year.id, other_return.id, whole_client.id ].each do |id|
            [ "", "/download" ].each do |action|
              get "/api/v1/tax_portal/consents/#{id}#{action}", headers: portal(helper)
              expect(response).to have_http_status(:not_found), "#{id}#{action}: #{response.body}"
              expect(response.body).not_to match(/Ana Demo|Sample Bank|Sample Lender|Sample Trust/)
            end
          end
          get "/api/v1/tax_portal/consents/#{own.id}", headers: portal(helper)
          expect(response).to have_http_status(:ok), response.body

          expect(listed(taxpayer)).to contain_exactly(signed, own.id, this_return.id, other_year.id, other_return.id, whole_client.id)
          get "/api/v1/tax_portal/consents/#{signed}/download", headers: portal(taxpayer)
          expect(response).to have_http_status(:ok)
          expect(response.body).to include("Ana Demo")
        end
      end

      it "is all of them when the consent covers every return" do
        own = shared!
        enforce_as_runtime_role!
        expect(listed(helper)).to contain_exactly(own.id, this_return.id, other_year.id, other_return.id, whole_client.id)
      end

      it "is none when the consent behind the link can't be read" do
        shared!(tax_year: 2026)
        allow(TaxPortal::VisibleReturns).to receive(:consent_for).and_return(nil)
        expect(listed(helper)).to eq([])
      end
    end

    it "is nothing when the consent behind the link can't be read" do
      shared!(tax_year: 2026)
      link = TaxClientAccountLink.active_links_for_user(helper.id).sole
      as_tax_staff(org) do
        expect(TaxPortal::VisibleReturns.for(link).pluck(:id)).to eq([ tax_return.id ])
        allow(TaxPortal::VisibleReturns).to receive(:consent_for).and_return(nil)
        expect(TaxPortal::VisibleReturns.for(link)).to be_empty
      end
    end
  end
end
