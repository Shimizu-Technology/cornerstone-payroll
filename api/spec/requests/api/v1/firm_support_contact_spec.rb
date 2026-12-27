# frozen_string_literal: true

require "rails_helper"

# Piece 2e: the phone number and email a firm's clients see. The firm's own
# owner or admin reads and changes it, for their own firm only, through
# /admin/organizations/:id/support_contact. Clients read it, for the company
# they have open, through /client/firm_contact. One table covers every role,
# own firm or another firm, read or write, and both, one or no value set.
RSpec.describe "Firm support contact", type: :request do
  include EmployeeLinkHelpers

  let(:firm) { create(:organization, name: "Harbor Books Example") }
  let(:other_firm) { create(:organization, name: "Reef Ledger Example") }
  let(:company) { create(:company, organization: firm, name: "Example Noodle House") }
  let(:other_company) { create(:company, organization: other_firm, name: "Example Taco Stand") }

  contact_states = {
    "both set" => { support_phone: "671-555-0100", support_email: "help@harbor-books.example" },
    "phone only" => { support_phone: "671-555-0100", support_email: nil },
    "email only" => { support_phone: nil, support_email: "help@harbor-books.example" },
    "none set" => { support_phone: nil, support_email: nil }
  }.freeze
  other_contact = { support_phone: "671-555-0199", support_email: "desk@reef-ledger.example" }

  def staff(role, organization: firm, home: company, clerk: "user_fsc_#{role}_#{organization.id}")
    create(:user, role: role, organization: organization, company: home, clerk_id: clerk)
  end

  def client_login(level, home: company, clerk: "user_fsc_client_#{level}_#{home.id}")
    create(:user, role: :client, client_access_level: level, organization: home.organization, company: home, clerk_id: clerk).tap do |user|
      CompanyAssignment.create!(user: user, company: home)
    end
  end

  let(:roles) do
    {
      "firm owner" => staff(:admin),
      "firm admin" => staff(:org_admin),
      "platform admin" => staff(:super_admin),
      "staff manager" => staff(:manager),
      "accountant" => staff(:accountant),
      "client manager" => client_login("manager"),
      "view-only client" => client_login("viewer"),
      "worker" => create(:user, role: :portal_employee, organization: firm, company: company, clerk_id: "user_fsc_worker")
    }
  end

  def headers(user, company_id: company.id, **claims)
    bearer(user.clerk_id, **claims).merge("X-Company-Id" => company_id.to_s)
  end

  # A support person viewing as a client: the platform admin opens a View As
  # session for the client login and sends its token.
  def view_as_headers(target, home: company)
    support = create(:user, role: :super_admin, view_as_allowed: true, organization: home.organization, company: home,
      clerk_id: "user_fsc_support_#{target.id}")
    post "/api/v1/auth/view_as", params: { target_type: "client", target_id: target.id, reason: "Support check" },
      as: :json, headers: headers(support, company_id: home.id, fva: [ 1, 1 ])
    expect(response).to have_http_status(:created).or have_http_status(:ok)
    headers(support, company_id: home.id, fva: [ 1, 1 ]).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
  end

  def settings_path(organization = firm) = "/api/v1/admin/organizations/#{organization.id}/support_contact"
  def client_path = "/api/v1/client/firm_contact"

  def set_contact!(organization, values)
    organization.update_columns(values)
  end

  def contact_of(organization)
    organization.reload.slice(:support_phone, :support_email).symbolize_keys
  end

  new_contact = { support_phone: "(671) 555-0123", support_email: "Front.Desk@Harbor-Books.example" }

  describe "the firm's settings endpoint" do
    # role => may it read and change its own firm's contact?
    settings_access = {
      "firm owner" => true, "firm admin" => true, "platform admin" => true,
      "staff manager" => false, "accountant" => false,
      "client manager" => false, "view-only client" => false, "worker" => false
    }.freeze

    contact_states.each do |state, values|
      context "with #{state}" do
        before do
          set_contact!(firm, values)
          set_contact!(other_firm, other_contact)
        end

        settings_access.each do |role, allowed|
          it "#{allowed ? 'lets' : 'refuses'} a #{role} read their own firm's contact" do
            get settings_path, headers: headers(roles.fetch(role))
            if allowed
              expect(response).to have_http_status(:ok), response.body
              expect(response.headers["Cache-Control"]).to include("no-store")
              expect(response.parsed_body).to eq(
                "organization_id" => firm.id, "organization_name" => firm.name,
                "support_phone" => values[:support_phone], "support_email" => values[:support_email]
              )
            else
              expect(response).to have_http_status(:forbidden)
              expect(response.body).not_to include("671-555-0100", "harbor-books.example")
            end
          end

          it "#{allowed ? 'lets' : 'refuses'} a #{role} change their own firm's contact" do
            expect {
              patch settings_path, params: new_contact.merge(expected: values), as: :json, headers: headers(roles.fetch(role))
            }.to change { AuditLog.where(action: "organization_support_contact#update").count }.by(allowed ? 1 : 0)

            if allowed
              expect(response).to have_http_status(:ok), response.body
              expect(contact_of(firm)).to eq(support_phone: "(671) 555-0123", support_email: "front.desk@harbor-books.example")
              log = AuditLog.where(action: "organization_support_contact#update").last
              expect(log).to have_attributes(organization_id: firm.id, record_type: "Organization", record_id: firm.id,
                user_id: roles.fetch(role).id, event_category: "configuration")
              expect(log.metadata["before_values"]).to eq(values.transform_keys(&:to_s))
              expect(log.metadata["after_values"]).to eq(contact_of(firm).transform_keys(&:to_s))
            else
              expect(response).to have_http_status(:forbidden)
              expect(contact_of(firm)).to eq(values)
            end
          end

          it "refuses a #{role} reading or changing another firm's contact" do
            user = roles.fetch(role)
            get settings_path(other_firm), headers: headers(user)
            expect(response).to have_http_status(:forbidden)
            expect(response.body).not_to include("reef-ledger", "0199")

            patch settings_path(other_firm), params: new_contact.merge(expected: other_contact), as: :json, headers: headers(user)
            expect(response).to have_http_status(:forbidden)
            expect(contact_of(other_firm)).to eq(other_contact)
          end
        end

        it "refuses View As, reading or writing, whoever is viewed" do
          [ "client manager", "view-only client" ].each do |role|
            session = view_as_headers(roles.fetch(role))
            get settings_path, headers: session
            # View As stops this before the controller (404 "support view is
            # unavailable"); the controller would refuse it anyway (403).
            expect(response.status).to be_in([ 403, 404 ])
            expect(response.body).not_to include("0100", "harbor-books")
            patch settings_path, params: new_contact.merge(expected: values), as: :json, headers: session
            expect(response.status).to be_in([ 403, 404 ])
          end
          expect(contact_of(firm)).to eq(values)
        end
      end
    end

    it "clears a value sent empty, and saves nothing when nothing changed" do
      set_contact!(firm, contact_states.fetch("both set"))
      owner = roles.fetch("firm owner")

      # The form opened with the email in another case and the phone padded:
      # still the same values.
      opened = { support_phone: " 671-555-0100 ", support_email: "Help@Harbor-Books.example" }
      patch settings_path, params: { support_phone: "  ", support_email: "help@harbor-books.example", expected: opened }, as: :json, headers: headers(owner)
      expect(response).to have_http_status(:ok), response.body
      expect(contact_of(firm)).to eq(support_phone: nil, support_email: "help@harbor-books.example")

      expect {
        patch settings_path, params: { support_phone: "", support_email: "help@harbor-books.example", expected: { support_phone: "", support_email: "help@harbor-books.example" } },
          as: :json, headers: headers(owner)
      }.not_to change(AuditLog, :count)
      expect(response).to have_http_status(:ok)
    end

    it "checks the phone number and email, and takes only one plain address" do
      owner = roles.fetch("firm owner")
      none = { support_phone: nil, support_email: nil }
      email_rule = "Support email can use only letters, digits and . _ + - before the @"
      {
        { support_phone: "call us", support_email: nil } => "Support phone can use only digits",
        { support_phone: "12345", support_email: nil } => "Support phone needs 7 to 15 digits",
        { support_phone: "6#{'-' * 39}7", support_email: nil } => "Support phone is too long (maximum is 40 characters)",
        { support_phone: nil, support_email: "not an address" } => email_rule,
        # Anything that would add a recipient, subject or body to the mailto: link.
        { support_phone: nil, support_email: "help@harbor-books.example?bcc=someone@stranger.example" } => email_rule,
        { support_phone: nil, support_email: "help@harbor-books.example&subject=hi" } => email_rule,
        { support_phone: nil, support_email: "help@harbor-books.example#x" } => email_rule,
        { support_phone: nil, support_email: "help@harbor-books.example,someone@stranger.example" } => email_rule,
        { support_phone: nil, support_email: "help;x@harbor-books.example" } => email_rule,
        { support_phone: nil, support_email: "help%3F@harbor-books.example" } => email_rule,
        { support_phone: nil, support_email: "help=x@harbor-books.example" } => email_rule,
        { support_phone: nil, support_email: "he\nlp@harbor-books.example" } => email_rule,
        { support_phone: nil, support_email: "he\u0007lp@harbor-books.example" } => email_rule,
        { support_phone: nil, support_email: "help@harbor_books.example" } => email_rule,
        { support_phone: nil, support_email: "help@localhost" } => email_rule
      }.each do |params, message|
        patch settings_path, params: params.merge(expected: none), as: :json, headers: headers(owner)
        expect(response).to have_http_status(:unprocessable_content), params.inspect
        expect(response.parsed_body["error"]).to include(message)
        expect(response.parsed_body.dig("details", params[:support_phone] ? "support_phone" : "support_email")).to be_present
      end
      patch settings_path, params: { support_phone: 6715550100, support_email: nil, expected: none }, as: :json, headers: headers(owner)
      expect(response).to have_http_status(:unprocessable_content)
      patch settings_path, params: { support_phone: "671-555-0100", expected: none }, as: :json, headers: headers(owner)
      expect(response).to have_http_status(:unprocessable_content)
      # The values the form opened with are required, so a stale form can't save blind.
      patch settings_path, params: { support_phone: "671-555-0100", support_email: nil }, as: :json, headers: headers(owner)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("the form opened with")
      expect(contact_of(firm)).to eq(none)

      patch settings_path, params: { support_phone: "+1 (671) 555-0100", support_email: "first.last+payroll_desk-2@mail.harbor-books.example", expected: none },
        as: :json, headers: headers(owner)
      expect(response).to have_http_status(:ok), response.body
      expect(contact_of(firm)).to eq(support_phone: "+1 (671) 555-0100", support_email: "first.last+payroll_desk-2@mail.harbor-books.example")
    end

    it "refuses a Clerk Sign in as session, reading or writing, even as the firm's own owner" do
      set_contact!(firm, contact_states.fetch("both set"))
      impersonator = { "sub" => "user_fsc_support" }
      [ "firm owner", "firm admin" ].each do |role|
        session = headers(roles.fetch(role), act: impersonator)
        get settings_path, headers: session
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
        expect(response.body).not_to include("0100", "harbor-books")

        expect {
          patch settings_path, params: new_contact.merge(expected: contact_states.fetch("both set")), as: :json, headers: session
        }.not_to change { AuditLog.where(action: "organization_support_contact#update").count }
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("impersonation_forbidden")
      end
      # Another firm's contact is no closer.
      patch settings_path(other_firm), params: new_contact.merge(expected: { support_phone: nil, support_email: nil }), as: :json,
        headers: headers(roles.fetch("firm owner"), act: impersonator)
      expect(response).to have_http_status(:forbidden)
      expect(contact_of(firm)).to eq(contact_states.fetch("both set"))
      expect(contact_of(other_firm)).to eq(support_phone: nil, support_email: nil)

      # The service refuses it too, whatever calls it.
      Current.set(clerk_impersonated: true) do
        expect {
          FirmSupportContact.update!(firm, actor: roles.fetch("firm owner"), **new_contact, expected: contact_states.fetch("both set").transform_keys(&:to_s))
        }.to raise_error(FirmSupportContact::Forbidden, /signed in as someone else/)
      end
      expect(contact_of(firm)).to eq(contact_states.fetch("both set"))
    end

    it "keeps another admin's change: a form opened before it answers 409 with what is saved now" do
      set_contact!(firm, support_phone: "671-555-0100", support_email: nil)
      opened = { support_phone: "671-555-0100", support_email: nil }

      # Admin A adds the email.
      patch settings_path, params: { support_phone: "671-555-0100", support_email: "help@harbor-books.example", expected: opened },
        as: :json, headers: headers(roles.fetch("firm owner"))
      expect(response).to have_http_status(:ok), response.body

      # Admin B's form still shows no email; saving it would wipe A's.
      expect {
        patch settings_path, params: { support_phone: "671-555-0177", support_email: "", expected: opened }, as: :json, headers: headers(roles.fetch("firm admin"))
      }.not_to change { AuditLog.where(action: "organization_support_contact#update").count }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "support_contact_changed")
      expect(response.parsed_body["error"]).to include("Someone else just changed")
      expect(response.parsed_body["current"]).to include("support_phone" => "671-555-0100", "support_email" => "help@harbor-books.example")
      expect(contact_of(firm)).to eq(support_phone: "671-555-0100", support_email: "help@harbor-books.example")
    end

    it "answers 409, not 500, when the row is locked too long or Postgres breaks a deadlock" do
      owner = roles.fetch("firm owner")
      none = { support_phone: nil, support_email: nil }
      [ ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked ].each do |error|
        allow(OrganizationLock).to receive(:acquire!).and_raise(error)
        patch settings_path, params: new_contact.merge(expected: none), as: :json, headers: headers(owner)
        expect(response).to have_http_status(:conflict), error.name
        expect(response.parsed_body).to include("code" => "support_contact_busy")
        expect(response.parsed_body["error"]).to include("Try again in a moment")
      end
      expect(contact_of(firm)).to eq(none)
    end
  end

  describe "what a client reads" do
    # role => may it read the contact of the firm running its company?
    client_read = {
      "client manager" => true, "view-only client" => true,
      "firm owner" => false, "firm admin" => false, "platform admin" => false,
      "staff manager" => false, "accountant" => false, "worker" => false
    }.freeze

    contact_states.each do |state, values|
      context "with #{state}" do
        before do
          set_contact!(firm, values)
          set_contact!(other_firm, other_contact)
        end

        client_read.each do |role, allowed|
          it "#{allowed ? 'shows' : 'refuses'} a #{role} the contact of their company's firm" do
            get client_path, headers: headers(roles.fetch(role))
            if allowed
              expect(response).to have_http_status(:ok), response.body
              expect(response.headers["Cache-Control"]).to include("no-store")
              expect(response.parsed_body).to eq(
                "firm_name" => firm.name, "company_name" => company.name,
                "support_phone" => values[:support_phone], "support_email" => values[:support_email]
              )
            else
              expect(response).to have_http_status(:forbidden)
            end
            expect(response.body).not_to include("reef-ledger", "0199")
          end

          it "refuses a #{role} the contact of another firm's company" do
            get client_path, headers: headers(roles.fetch(role), company_id: other_company.id)
            expect(response).to have_http_status(:forbidden)
            expect(response.body).not_to include("reef-ledger", "0199")
          end

          it "gives a #{role} nothing to write" do
            %i[post patch put delete].each do |verb|
              send(verb, client_path, params: new_contact, as: :json, headers: headers(roles.fetch(role)))
              expect(response).to have_http_status(:not_found)
            end
            expect(contact_of(firm)).to eq(values)
          end
        end

        it "shows View As the viewed client's firm, and nothing to write" do
          session = view_as_headers(roles.fetch("view-only client"))
          get client_path, headers: session
          expect(response).to have_http_status(:ok), response.body
          expect(response.parsed_body).to include("firm_name" => firm.name, "support_phone" => values[:support_phone],
            "support_email" => values[:support_email])
          patch client_path, params: new_contact, as: :json, headers: session
          expect(response).to have_http_status(:not_found)
          expect(contact_of(firm)).to eq(values)
        end
      end
    end

    it "never shows one firm's contact to a client of another, even with access reaching both firms" do
      set_contact!(firm, contact_states.fetch("both set"))
      set_contact!(other_firm, other_contact)
      viewer = roles.fetch("view-only client")
      # An assignment that slipped across firms (validations skipped) still
      # opens nothing at the other firm.
      CompanyAssignment.new(user: viewer, company: other_company).save!(validate: false)

      get client_path, headers: headers(viewer)
      expect(response.parsed_body).to include("firm_name" => firm.name, "support_phone" => "671-555-0100")
      get client_path, headers: headers(viewer, company_id: other_company.id)
      expect(response).to have_http_status(:forbidden)
      expect(response.body).not_to include("reef-ledger", "0199")

      # A support person can view as clients at both firms; each session reads
      # only the firm of the company it opened.
      other_viewer = client_login("viewer", home: other_company)
      get client_path, headers: view_as_headers(other_viewer, home: other_company)
      expect(response.parsed_body).to include("firm_name" => other_firm.name, "support_phone" => "671-555-0199",
        "support_email" => "desk@reef-ledger.example")
      get client_path, headers: view_as_headers(roles.fetch("client manager"))
      expect(response.parsed_body).to include("firm_name" => firm.name, "support_phone" => "671-555-0100")
    end
  end
end
