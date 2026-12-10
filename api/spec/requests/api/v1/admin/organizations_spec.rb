# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Organizations", type: :request do
  let!(:platform_org) { create(:organization, name: "Platform Org") }
  let!(:platform_company) { create(:company, organization: platform_org, name: "Platform HQ") }
  let!(:super_admin) do
    create(
      :user,
      organization: platform_org,
      company: platform_company,
      role: "super_admin",
      email: "platform-admin@example.com",
      name: "Platform Admin"
    )
  end
  let!(:org_admin) do
    create(
      :user,
      organization: platform_org,
      company: platform_company,
      role: "admin",
      email: "org-admin@example.com",
      name: "Org Admin"
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::OrganizationsController).to receive(:current_user).and_return(super_admin)
    allow_any_instance_of(Api::V1::Admin::OrganizationsController).to receive(:current_user_id).and_return(super_admin.id)
  end

  describe "GET /api/v1/admin/organizations" do
    it "lists organizations for super admins" do
      create(:organization, name: "Second Firm")

      get "/api/v1/admin/organizations"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("meta")).to include(
        "current_page" => 1,
        "page" => 1,
        "per_page" => 50,
        "total_count" => 2,
        "total_pages" => 1
      )
      names = response.parsed_body.fetch("data").map { |row| row.fetch("name") }
      expect(names).to include("Platform Org", "Second Firm")
    end

    it "rejects org admins" do
      allow_any_instance_of(Api::V1::Admin::OrganizationsController).to receive(:current_user).and_return(org_admin)
      allow_any_instance_of(Api::V1::Admin::OrganizationsController).to receive(:current_user_id).and_return(org_admin.id)

      get "/api/v1/admin/organizations"

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to eq("Super admin access required")
    end
  end

  describe "POST /api/v1/admin/organizations" do
    before do
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_return({ success: false, error: "Clerk API not configured" })
    end

    it "creates an organization and primary company without inviting an admin" do
      expect {
        post "/api/v1/admin/organizations", params: {
          organization: { name: "Shimizu Technology", primary_company_name: "Shimizu Technology" }
        }
      }.to change(Organization, :count).by(1)
        .and change(Company, :count).by(1)
        .and change(User, :count).by(0)

      expect(response).to have_http_status(:created)
      organization = Organization.find_by!(name: "Shimizu Technology")
      expect(organization.primary_company).to have_attributes(name: "Shimizu Technology")
      expect(response.parsed_body).to include("admin_user" => nil, "invitation_sent" => false,
                                               "invitation_error" => nil)
    end


    it "creates an organization, primary company, and first org admin" do
      expect {
        post "/api/v1/admin/organizations",
          params: {
            organization: {
              name: "Acme Guam CPAs",
              primary_company_name: "Acme Payroll HQ",
              admin: {
                email: "owner@acme.example",
                name: "Acme Owner"
              }
            }
          }
      }.to change(Organization, :count).by(1)
        .and change(Company, :count).by(1)
        .and change(User, :count).by(1)

      expect(response).to have_http_status(:created)
      organization = Organization.find_by!(slug: "acme-guam-cpas")
      company = organization.companies.find_by!(name: "Acme Payroll HQ")
      admin = User.find_by!(email: "owner@acme.example")

      expect(organization).to have_attributes(
        primary_company_id: company.id,
        client_limit: 3
      )
      expect(admin).to have_attributes(
        organization_id: organization.id,
        company_id: company.id,
        role: "org_admin",
        invitation_status: "pending"
      )
      expect(response.parsed_body.fetch("data")).to include(
        "name" => "Acme Guam CPAs",
        "companies_count" => 1,
        "client_limit" => 3,
        "unlimited_clients" => false,
        "users_count" => 1
      )
      expect(response.parsed_body.dig("data", "org_admins")).to contain_exactly(
        include("email" => "owner@acme.example", "role" => "org_admin")
      )
      expect(response.parsed_body.fetch("admin_user")).to include(
        "email" => "owner@acme.example",
        "role" => "org_admin"
      )
    end

    it "returns validation errors without partial org creation" do
      expect {
        post "/api/v1/admin/organizations",
          params: {
            organization: {
              name: "",
              primary_company_name: "Invalid HQ",
              admin: {
                email: "bad@example.com",
                name: "Bad Admin"
              }
            }
          }
      }.not_to change(Organization, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Name can't be blank")
    end

    it "returns created when the post-commit invitation metadata save fails" do
      failed_user = User.new
      failed_user.errors.add(:base, "Clerk invitation id could not be saved")
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_raise(ActiveRecord::RecordInvalid.new(failed_user))
      platform_org.update!(primary_company: platform_company)

      expect {
        post "/api/v1/admin/organizations",
          params: {
            organization: {
              name: "Invite Failure Firm",
              primary_company_name: "Invite Failure HQ",
              admin: {
                email: "invite-failure@example.com",
                name: "Invite Failure Admin"
              }
            }
          }
      }.to change(Organization, :count).by(1)
        .and change(Company, :count).by(1)
        .and change(User, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include(
        "invitation_sent" => false,
        "invitation_error" => include("Clerk invitation id could not be saved")
      )
    end
  end

  describe "moving an existing company into a new organization" do
    let!(:payroll_company) { create(:company, organization: platform_org, name: "Shimizu Technology") }
    let!(:profile) { create(:invoice_billing_profile, organization: platform_org, name: "Shimizu Technology", is_default: true) }
    let!(:recipient) { create(:invoice_recipient, organization: platform_org, company: payroll_company) }
    let!(:invoice) do
      create(:invoice, :with_line_item, company: payroll_company, organization: platform_org,
             invoice_billing_profile: profile, invoice_recipient: recipient)
    end
    let!(:client_user) { create(:user, organization: platform_org, company: payroll_company, role: :client) }
    let!(:client_assignment_expiry) { 30.days.from_now.change(usec: 0) }
    let!(:client_assignment) do
      CompanyAssignment.create!(user: client_user, company: payroll_company, expires_at: client_assignment_expiry)
    end

    before do
      platform_org.update!(primary_company: platform_company)
      CompanyAssignment.create!(user: org_admin, company: payroll_company)
    end

    it "previews blockers and moves the company without replacing its payroll or invoice ids" do
      pay_period = create(:pay_period, company: payroll_company)
      original_audit = AuditLog.record!(user: super_admin, organization_id: platform_org.id,
                                        company_id: payroll_company.id, action: "payroll#reviewed",
                                        record_type: "pay_periods", record_id: pay_period.id)

      get "/api/v1/admin/organizations/company_transfer_preview",
          params: { company_id: payroll_company.id, billing_profile_id: profile.id }
      expect(response).to have_http_status(:ok)
      preview = response.parsed_body.fetch("transfer")
      expect(preview.fetch("blockers")).to be_empty
      expect(preview.fetch("selected_invoice_numbers")).to eq([ invoice.invoice_number ])
      expect(preview.fetch("assignments_to_remove")).to eq(1)

      expect do
        post "/api/v1/admin/organizations/transfer_company", params: { transfer: {
          company_id: payroll_company.id, billing_profile_id: profile.id,
          source_organization_id: platform_org.id, name: "Shimizu Technology LLC",
          slug: "shimizu-technology", issuer_legal_name: "Shimizu Technology LLC"
        } }
      end.to change(Organization, :count).by(1).and change(Company, :count).by(0)
      expect(response).to have_http_status(:created), response.body

      destination = Organization.find_by!(slug: "shimizu-technology")
      destination_book = destination.finance_books.find_by!(is_default: true)
      expect(destination.primary_company_id).to eq(payroll_company.id)
      expect(destination_book.company_id).to eq(payroll_company.id)
      expect(payroll_company.reload.organization_id).to eq(destination.id)
      expect(pay_period.reload.company_id).to eq(payroll_company.id)
      expect(invoice.reload.organization_id).to eq(destination.id)
      expect(invoice.finance_book_id).to eq(destination_book.id)
      expect(invoice.invoice_recipient.reload.organization_id).to eq(destination.id)
      expect(invoice.invoice_recipient.finance_book_id).to eq(destination_book.id)
      expect(profile.reload.organization_id).to eq(destination.id)
      expect(profile.finance_book_id).to eq(destination_book.id)
      expect(profile.legal_name).to eq("Shimizu Technology LLC")
      expect(client_user.reload.organization_id).to eq(destination.id)
      expect(CompanyAssignment.where(company_id: payroll_company.id, user_id: org_admin.id)).to be_empty
      preserved = CompanyAssignment.find_by(company_id: payroll_company.id, user_id: client_user.id)
      expect(preserved).to be_present
      expect(preserved.expires_at).to eq(client_assignment_expiry)
      expect(preserved).to be_valid
      expect(client_user.can_access_company?(payroll_company.id)).to be(true)

      allow_any_instance_of(Api::V1::Client::EmployeesController).to receive(:current_user).and_return(client_user)
      allow_any_instance_of(Api::V1::Client::EmployeesController).to receive(:current_user_id).and_return(client_user.id)
      get "/api/v1/client/employees"
      expect(response).to have_http_status(:ok), response.body

      expect(original_audit.reload.organization_id).to eq(destination.id)
      rehomed_audit = AuditLog.find_by!(organization_id: destination.id, company_id: payroll_company.id, action: "audit_logs#rehomed")
      expect(rehomed_audit.metadata).to include(
        "company_id" => payroll_company.id,
        "source_organization_id" => platform_org.id,
        "destination_organization_id" => destination.id,
        "rehomed_count" => 1
      )
      expect(AuditLog.where(organization_id: platform_org.id, action: "organizations#company_transferred_out")).to exist
    end

    it "removes source-only and expired grants while preserving moved clients' valid grants" do
      source_only_client = create(:user, organization: platform_org, company: platform_company, role: :client)
      CompanyAssignment.create!(user: source_only_client, company: platform_company)
      CompanyAssignment.create!(user: source_only_client, company: payroll_company)

      expired_moving_client = create(:user, organization: platform_org, company: payroll_company, role: :client, active: false)
      CompanyAssignment.create!(user: expired_moving_client, company: payroll_company, expires_at: 1.day.ago)

      post "/api/v1/admin/organizations/transfer_company", params: { transfer: {
        company_id: payroll_company.id, billing_profile_id: profile.id,
        source_organization_id: platform_org.id, name: "Shimizu Technology LLC",
        slug: "shimizu-technology", issuer_legal_name: "Shimizu Technology LLC"
      } }
      expect(response).to have_http_status(:created), response.body

      expect(CompanyAssignment.where(company_id: payroll_company.id, user_id: source_only_client.id)).to be_empty
      expect(CompanyAssignment.where(company_id: payroll_company.id, user_id: expired_moving_client.id)).to be_empty
      expect(CompanyAssignment.where(company_id: payroll_company.id, user_id: client_user.id).count).to eq(1)
      expect(client_user.reload.accessible_company_ids).to eq([ payroll_company.id ])
    end

    it "moves a company whose operating profiles inherit firm defaults with a copy of the firm-default timeline (p1.12)" do
      base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(payroll_company, effective_on: Date.new(2026, 1, 1))
      ClientOperatingProfile.create!(base.merge(version: 1, legacy_pinned: false))
      OrganizationConfigDefault.create!(organization: platform_org, effective_on: Date.new(2026, 1, 1), version: 1,
        options: { "tips.default" => "already_paid_out" }, reason: "Synthetic firm default", allow_historical_effective_on: true)
      transfer = { company_id: payroll_company.id, billing_profile_id: profile.id, source_organization_id: platform_org.id,
        name: "Shimizu Technology LLC", slug: "shimizu-technology", issuer_legal_name: "Shimizu Technology LLC" }

      get "/api/v1/admin/organizations/company_transfer_preview",
          params: { company_id: payroll_company.id, billing_profile_id: profile.id }
      expect(response.parsed_body.fetch("transfer")).to include("blockers" => [], "firm_default_versions_to_copy" => 1,
        "destination_enforcement_mode" => "advisory")

      post "/api/v1/admin/organizations/transfer_company", params: { transfer: transfer }
      expect(response).to have_http_status(:created), response.body
      destination = Organization.find_by!(slug: "shimizu-technology")
      expect(OrganizationConfigDefault.where(organization_id: destination.id).sole)
        .to have_attributes(effective_on: Date.new(2026, 1, 1), version: 1, options: { "tips.default" => "already_paid_out" })
      expect(CompanyFeatures.for(payroll_company.reload).tips_default).to eq("already_paid_out")
      expect(PlatformEntitlements.for_organization(destination)).to have_attributes(enforcement_mode: "advisory", module_keys: [])
    end

    it "refuses an explicit enforced mode while a billing profile moves" do
      post "/api/v1/admin/organizations/transfer_company", params: { transfer: {
        company_id: payroll_company.id, billing_profile_id: profile.id, source_organization_id: platform_org.id,
        name: "Shimizu Technology LLC", slug: "shimizu-technology", issuer_legal_name: "Shimizu Technology LLC",
        enforcement_mode: "enforced"
      } }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/starts advisory while invoices move/)
      expect(payroll_company.reload.organization_id).to eq(platform_org.id)
    end

    it "refuses a stale source or a company that is the source primary" do
      post "/api/v1/admin/organizations/transfer_company", params: { transfer: {
        company_id: payroll_company.id, billing_profile_id: profile.id,
        source_organization_id: 999_999, name: "Shimizu Technology LLC", slug: "shimizu-technology"
      } }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(Organization.find_by(slug: "shimizu-technology")).to be_nil

      get "/api/v1/admin/organizations/company_transfer_preview", params: { company_id: platform_company.id }
      expect(response.parsed_body.dig("transfer", "blockers")).to include("Company is the source organization's primary company")
    end

    it "keeps a shared recipient in the source organization and rehomes source staff" do
      corner_profile = create(:invoice_billing_profile, organization: platform_org, name: "Cornerstone")
      corner_invoice = create(:invoice, company: platform_company, organization: platform_org,
                              invoice_billing_profile: corner_profile, invoice_recipient: recipient)
      staff = create(:user, organization: platform_org, company: payroll_company, role: :manager)

      post "/api/v1/admin/organizations/transfer_company", params: { transfer: {
        company_id: payroll_company.id, billing_profile_id: profile.id,
        source_organization_id: platform_org.id, name: "Shimizu Technology LLC",
        slug: "shimizu-technology", issuer_legal_name: "Shimizu Technology LLC"
      } }
      expect(response).to have_http_status(:created), response.body
      expect(staff.reload.company_id).to eq(platform_company.id)
      expect(staff.organization_id).to eq(platform_org.id)
      expect(corner_invoice.reload.invoice_recipient_id).to eq(recipient.id)
      expect(recipient.reload.organization_id).to eq(platform_org.id)
      expect(recipient.company_id).to be_nil
      expect(invoice.reload.invoice_recipient_id).not_to eq(recipient.id)
      expect(invoice.invoice_recipient.organization_id).to eq(payroll_company.reload.organization_id)
    end

    it "preserves source-sender invoices and routes linked assistant sessions with their invoices" do
      corner_profile = create(:invoice_billing_profile, organization: platform_org, name: "Cornerstone")
      corner_invoice = create(:invoice, company: payroll_company, organization: platform_org,
                              invoice_billing_profile: corner_profile, invoice_recipient: recipient)
      shimizu_session = create(:invoice_chat_session, organization: platform_org,
                               company: payroll_company, invoice: invoice, invoice_recipient: recipient)
      corner_session = create(:invoice_chat_session, organization: platform_org,
                              company: payroll_company, invoice: corner_invoice, invoice_recipient: recipient)

      get "/api/v1/admin/organizations/company_transfer_preview",
          params: { company_id: payroll_company.id, billing_profile_id: profile.id }
      preview = response.parsed_body.fetch("transfer")
      expect(preview.fetch("blockers")).to be_empty
      expect(preview.fetch("source_invoice_numbers_to_unlink")).to eq([ corner_invoice.invoice_number ])
      expect(preview.fetch("assistant_sessions_to_move")).to eq(1)
      expect(preview.fetch("assistant_sessions_to_unlink")).to eq(1)

      post "/api/v1/admin/organizations/transfer_company", params: { transfer: {
        company_id: payroll_company.id, billing_profile_id: profile.id,
        source_organization_id: platform_org.id, name: "Shimizu Technology LLC",
        slug: "shimizu-technology", issuer_legal_name: "Shimizu Technology LLC"
      } }
      expect(response).to have_http_status(:created), response.body

      destination = Organization.find_by!(slug: "shimizu-technology")
      expect(corner_invoice.reload).to have_attributes(organization_id: platform_org.id, company_id: nil)
      expect(corner_session.reload).to have_attributes(organization_id: platform_org.id, company_id: nil,
                                                       invoice_recipient_id: recipient.id)
      expect(recipient.reload).to have_attributes(organization_id: platform_org.id, company_id: nil)
      expect(invoice.reload.organization_id).to eq(destination.id)
      expect(shimizu_session.reload).to have_attributes(organization_id: destination.id,
                                                        company_id: payroll_company.id,
                                                        invoice_recipient_id: invoice.invoice_recipient_id)
      expect(invoice.invoice_recipient_id).not_to eq(recipient.id)
    end

    it "blocks an unlinked company invoice assistant session until it is assigned" do
      create(:invoice_chat_session, organization: platform_org, company: payroll_company)
      get "/api/v1/admin/organizations/company_transfer_preview",
          params: { company_id: payroll_company.id, billing_profile_id: profile.id }
      expect(response.parsed_body.dig("transfer", "blockers")).to include(
        "Unlinked invoice assistant sessions need manual assignment first"
      )
    end

    it "shows a blocker when selected invoices have agent request history" do
      token, = FinanceApiToken.issue!(finance_book: invoice.finance_book, actor: org_admin, name: "Draft agent")
      FinanceApiRequest.create!(organization: platform_org, finance_book: invoice.finance_book,
                                finance_api_token: token, invoice: invoice, idempotency_key: "transfer-test-001",
                                request_digest: "a" * 64)

      get "/api/v1/admin/organizations/company_transfer_preview",
          params: { company_id: payroll_company.id, billing_profile_id: profile.id }
      expect(response.parsed_body.dig("transfer", "blockers")).to include(
        "Agent-created invoice drafts need manual review before transfer"
      )
    end

    it "blocks an invoice assistant session in another organization" do
      other_organization = create(:organization)
      create(:invoice_chat_session, organization: other_organization, company: payroll_company)

      get "/api/v1/admin/organizations/company_transfer_preview",
          params: { company_id: payroll_company.id, billing_profile_id: profile.id }
      expect(response.parsed_body.dig("transfer", "blockers")).to include(
        "Company has an invoice assistant session in another organization"
      )
    end

    it "limits both transfer actions to platform admins" do
      allow_any_instance_of(Api::V1::Admin::OrganizationsController).to receive(:current_user).and_return(org_admin)
      get "/api/v1/admin/organizations/company_transfer_preview", params: { company_id: payroll_company.id }
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/admin/organizations/transfer_company", params: { transfer: {
        company_id: payroll_company.id, source_organization_id: platform_org.id,
        name: "Wrong Tenant", slug: "wrong-tenant"
      } }
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "PATCH /api/v1/admin/organizations/:id" do
    it "updates organization metadata" do
      patch "/api/v1/admin/organizations/#{platform_org.id}",
        params: {
          organization: {
            name: "Platform Organization",
            status: "inactive",
            unlimited_clients: true
          }
        }

      expect(response).to have_http_status(:ok)
      expect(platform_org.reload).to have_attributes(
        name: "Platform Organization",
        status: "inactive",
        client_limit: nil
      )
    end

    it "updates a finite client limit" do
      patch "/api/v1/admin/organizations/#{platform_org.id}",
        params: {
          organization: {
            client_limit: 8
          }
        }

      expect(response).to have_http_status(:ok)
      expect(platform_org.reload.client_limit).to eq(8)
      expect(response.parsed_body.fetch("data")).to include(
        "client_limit" => 8,
        "unlimited_clients" => false
      )
    end

    it "does not treat a null client limit as unlimited without the explicit flag" do
      platform_org.update!(client_limit: 6)

      patch "/api/v1/admin/organizations/#{platform_org.id}",
        params: {
          organization: {
            client_limit: nil
          }
        }

      expect(response).to have_http_status(:ok)
      expect(platform_org.reload.client_limit).to eq(6)
    end

    it "allows renaming an entitlement-managed org with unchanged client_limit and refuses changes to client_limit or unlimited_clients" do
      PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Assign org entitlements")
        .assign_organization!(organization: platform_org, enforcement_mode: "enforced", limits: { client_limit: 10 })

      # Unchanged client_limit + unlimited_clients: false (as Organizations page sends on every save) -> 200
      patch "/api/v1/admin/organizations/#{platform_org.id}",
        params: { organization: { name: "Renamed Platform Org", client_limit: 10, unlimited_clients: false } },
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(platform_org.reload).to have_attributes(name: "Renamed Platform Org", client_limit: 10)

      # Attempting to change finite client_limit, send malformed limit, or flip to unlimited -> 422
      [
        { name: "Blocked", client_limit: 15, unlimited_clients: false },
        { name: "Blocked", client_limit: "not-a-number", unlimited_clients: false },
        { name: "Blocked", client_limit: nil, unlimited_clients: true },
        { name: "Blocked", unlimited_clients: true }
      ].each do |payload|
        patch "/api/v1/admin/organizations/#{platform_org.id}",
          params: { organization: payload },
          as: :json
        expect(response).to have_http_status(:unprocessable_entity), payload.inspect
        expect(response.parsed_body).to include("code" => "client_limit_managed_by_entitlements")
        expect(platform_org.reload).to have_attributes(name: "Renamed Platform Org", client_limit: 10)
      end
    end

    it "allows renaming an entitlement-managed unlimited org with unchanged unlimited_clients and refuses changing to a finite limit" do
      PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Assign unlimited org entitlements")
        .assign_organization!(organization: platform_org, enforcement_mode: "enforced", limits: { client_limit: nil })

      patch "/api/v1/admin/organizations/#{platform_org.id}",
        params: { organization: { name: "Unlimited Org Renamed", client_limit: nil, unlimited_clients: true } },
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(platform_org.reload).to have_attributes(name: "Unlimited Org Renamed", client_limit: nil)

      patch "/api/v1/admin/organizations/#{platform_org.id}",
        params: { organization: { name: "Unlimited Org Renamed Again", unlimited_clients: true } },
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(platform_org.reload).to have_attributes(name: "Unlimited Org Renamed Again", client_limit: nil)

      [
        { name: "Blocked", client_limit: 5, unlimited_clients: false },
        { name: "Blocked", client_limit: 5 },
        { name: "Blocked", unlimited_clients: false }
      ].each do |payload|
        patch "/api/v1/admin/organizations/#{platform_org.id}",
          params: { organization: payload },
          as: :json
        expect(response).to have_http_status(:unprocessable_entity), payload.inspect
        expect(response.parsed_body).to include("code" => "client_limit_managed_by_entitlements")
        expect(platform_org.reload).to have_attributes(name: "Unlimited Org Renamed Again", client_limit: nil)
      end
    end
  end

  describe "POST /api/v1/admin/organizations/:id/admin_users" do
    before do
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_return({ success: false, error: "Clerk API not configured" })
      allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)
    end

    it "requires a fresh second factor before adding an org admin" do
      allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(false)
      allow(MfaPolicy).to receive(:second_factor_enrolled?).and_return(true)
      platform_org.update!(primary_company: platform_company)

      post "/api/v1/admin/organizations/#{platform_org.id}/admin_users",
        params: { user: { email: "needs-mfa@example.com", name: "Needs MFA" } }, as: :json

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
      expect(User.where(email: "needs-mfa@example.com")).to be_empty
    end

    it "creates an additional org admin in the target organization's primary company and audits it" do
      secondary_company = create(:company, organization: platform_org, name: "Secondary Client")
      platform_org.update!(primary_company: secondary_company)

      expect {
        post "/api/v1/admin/organizations/#{platform_org.id}/admin_users",
          params: {
            user: {
              email: "second-admin@example.com",
              name: "Second Admin"
            }
          }
      }.to change(User, :count).by(1)

      expect(response).to have_http_status(:created)
      created = User.find_by!(email: "second-admin@example.com")
      expect(created).to have_attributes(
        organization_id: platform_org.id,
        company_id: secondary_company.id,
        role: "org_admin"
      )
      audit = TenantScope.as_system(reason: "Read org admin audit") do
        AuditLog.find_by!(action: "organizations#admin_user_created", record_id: created.id)
      end
      expect(audit).to have_attributes(organization_id: platform_org.id, event_category: "security")
    end

    it "returns created when the post-commit invitation metadata save fails" do
      failed_user = User.new
      failed_user.errors.add(:base, "Clerk invitation id could not be saved")
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_raise(ActiveRecord::RecordInvalid.new(failed_user))
      platform_org.update!(primary_company: platform_company)

      expect {
        post "/api/v1/admin/organizations/#{platform_org.id}/admin_users",
          params: {
            user: {
              email: "late-invite-failure@example.com",
              name: "Late Invite Failure"
            }
          }
      }.to change(User, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include(
        "invitation_sent" => false,
        "invitation_error" => include("Clerk invitation id could not be saved")
      )
    end
  end

  describe "Organization admin management (update, resend, remove)" do
    let!(:managed_org) { create(:organization, name: "Managed Firm") }
    let!(:managed_company) { create(:company, organization: managed_org, name: "Managed HQ") }
    let!(:first_admin) do
      create(
        :user,
        organization: managed_org,
        company: managed_company,
        role: "org_admin",
        email: "first-managed@example.com",
        name: "First Managed",
        clerk_id: "pending_#{SecureRandom.uuid}",
        invitation_status: "pending",
        invite_email_status: "failed"
      )
    end

    before do
      managed_org.update!(primary_company: managed_company)
      allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)
    end

    it "edits an org admin name and pending email, re-invites, and refuses email edits after acceptance" do
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_return({ success: true, invitation_id: "inv_new_1", url: "https://clerk.example/accept/new" })
      allow(UserInviteEmailService).to receive(:configured?).and_return(true)
      allow(SendUserInviteEmailJob).to receive(:perform_later).and_return(true)

      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { name: "Updated Managed", email: "updated-managed@example.com" } }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(first_admin.reload).to have_attributes(name: "Updated Managed", email: "updated-managed@example.com")
      expect(response.parsed_body["invitation_delivery_status"]).to eq("queued")

      first_admin.update!(clerk_id: "user_accepted_123", invitation_status: "accepted")
      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { email: "too-late@example.com" } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("email_locked_after_acceptance")
      expect(first_admin.reload.email).to eq("updated-managed@example.com")
    end

    it "blocks removing or deactivating the last active organization admin, and allows removing when another active admin exists" do
      delete "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("last_active_admin")

      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { active: false } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("last_active_admin")

      second_admin = create(
        :user,
        organization: managed_org,
        company: managed_company,
        role: "org_admin",
        email: "second-managed@example.com",
        name: "Second Managed"
      )

      delete "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("removed_mode" => "deleted", "deleted_user_id" => first_admin.id)
      expect(User.exists?(first_admin.id)).to be(false)
      expect(User.exists?(second_admin.id)).to be(true)

      audit = TenantScope.as_system(reason: "Read org admin delete audit") do
        AuditLog.find_by!(action: "organizations#admin_user_deleted", record_id: first_admin.id)
      end
      expect(audit).to have_attributes(organization_id: managed_org.id, event_category: "security")
    end

    it "resends a pending org admin invitation and records a security audit" do
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_return({ success: true, invitation_id: "inv_resent_1", url: "https://clerk.example/accept/resent" })
      allow(UserInviteEmailService).to receive(:configured?).and_return(true)
      allow(SendUserInviteEmailJob).to receive(:perform_later).and_return(true)

      post "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}/resend_invitation", as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["invitation_delivery_status"]).to eq("queued")
      audit = TenantScope.as_system(reason: "Read resend audit") do
        AuditLog.find_by!(action: "organizations#admin_user_invitation_resent", record_id: first_admin.id)
      end
      expect(audit).to have_attributes(organization_id: managed_org.id, event_category: "security")
    end

    it "lands a resent org admin invitation on that admin's own invite page" do
      redirect_urls = []
      allow_any_instance_of(PayrollInvitation).to receive(:send_invite) do |_invitation, user, redirect_url:, **|
        redirect_urls << [ user.id, redirect_url ]
        { success: true, invitation_id: "inv_resent_2", url: "https://clerk.example/accept/resent" }
      end
      allow(UserInviteEmailService).to receive(:configured?).and_return(true)
      allow(SendUserInviteEmailJob).to receive(:perform_later).and_return(true)

      post "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}/resend_invitation", as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(redirect_urls.map(&:first)).to eq([ first_admin.id ])
      expect(redirect_urls.first.last).to end_with("/login/invite/#{first_admin.id}")
    end

    it "requires a fresh second factor for update, resend, and remove" do
      allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(false)
      allow(MfaPolicy).to receive(:second_factor_enrolled?).and_return(true)

      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { name: "Blocked" } }, as: :json
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}/resend_invitation", as: :json
      expect(response).to have_http_status(:forbidden)

      delete "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it "protects platform owners, blocks self-deactivation/removal, and isolates cross-org admin URLs" do
      other_org = create(:organization, name: "Other Org")
      other_company = create(:company, organization: other_org, name: "Other HQ")
      other_admin = create(:user, organization: other_org, company: other_company, role: "org_admin", email: "other-org@example.com")
      # Cross-organization URL returns 404 on every org-admin mutation.
      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{other_admin.id}", params: { user: { name: "Wrong Org" } }, as: :json
      expect(response).to have_http_status(:not_found)
      post "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{other_admin.id}/resend_invitation", as: :json
      expect(response).to have_http_status(:not_found)
      delete "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{other_admin.id}", as: :json
      expect(response).to have_http_status(:not_found)

      # Platform owner cannot be edited or removed.
      allow_any_instance_of(User).to receive(:platform_owner?).and_wrap_original do |orig, *args|
        orig.receiver.id == first_admin.id ? true : orig.call(*args)
      end
      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", params: { user: { name: "Blocked" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("platform_owner_protected")
      delete "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("platform_owner_protected")

      # Self-deactivation and self-removal are refused.
      allow_any_instance_of(User).to receive(:platform_owner?).and_return(false)
      allow_any_instance_of(Api::V1::Admin::OrganizationsController).to receive(:current_user_id).and_return(first_admin.id)
      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", params: { user: { active: false } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("self_deactivation")
      delete "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("self_removal")
    end

    it "protects the last active accepted admin, rejects non-boolean active, and fences sessions/revokes invites on deactivation" do
      accepted_admin = create(
        :user,
        organization: managed_org,
        company: managed_company,
        role: "org_admin",
        email: "accepted-managed@example.com",
        name: "Accepted Managed",
        clerk_id: "user_accepted_only",
        invitation_status: "accepted"
      )
      # Non-boolean active value is rejected.
      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{accepted_admin.id}",
        params: { user: { active: "" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_active_value")

      # Cannot deactivate the only accepted active admin when the only peer is still pending.
      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{accepted_admin.id}",
        params: { user: { active: false } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("last_active_admin")

      # Deactivating the pending peer fences sessions and revokes its pending Clerk invitation.
      first_admin.update!(clerk_invitation_id: "inv_pending_revoke")
      clerk_double = instance_double(ClerkInvitationService, configured?: true)
      allow(ClerkInvitationService).to receive(:new).and_return(clerk_double)
      expect(clerk_double).to receive(:revoke_invitation).with("inv_pending_revoke", email: first_admin.email).and_return({ success: true })
      expect(PayrollAccess::RevocationDispatcher).to receive(:call).with(first_admin)
      expect(RevokeEmployeeSessionsJob).to receive(:perform_later).with(first_admin.id, kind_of(String))

      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { active: false } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(first_admin.reload).to have_attributes(active: false, deactivation_reason: "deactivated")
      expect(first_admin.deactivated_at).to be_present

      # Combined reactivation + email change is rejected so reactivation stays atomic.
      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { active: true, email: "reactivate-swap@example.com" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("admin_inactive")
    end

    it "replaces an open pending Clerk invitation on email edit and refuses when already accepted in Clerk" do
      first_admin.update!(clerk_invitation_id: "inv_open_1")
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_return({ success: false, error: PayrollInvitation::ACCEPTED_MESSAGE, previous_invitation: :accepted })

      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { email: "replaced@example.com" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invitation_already_accepted")
      expect(first_admin.reload.email).to eq("first-managed@example.com")

      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user) do |_, target, **opts|
          target.update!(opts[:attributes].merge(clerk_invitation_id: "inv_open_2"))
          { success: true, invitation_id: "inv_open_2", url: "https://clerk.example/accept/open2" }
        end
      allow(UserInviteEmailService).to receive(:configured?).and_return(true)
      allow(SendUserInviteEmailJob).to receive(:perform_later).and_return(true)

      patch "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}",
        params: { user: { email: "replaced@example.com", name: "Replaced Managed" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(first_admin.reload).to have_attributes(email: "replaced@example.com", name: "Replaced Managed", clerk_invitation_id: "inv_open_2")
      expect(response.parsed_body["invitation_delivery_status"]).to eq("queued")
    end

    it "falls back to deactivating when an org admin has retained history on DELETE" do
      create(
        :user,
        organization: managed_org,
        company: managed_company,
        role: "org_admin",
        email: "peer-retained@example.com",
        name: "Peer Retained"
      )
      allow_any_instance_of(User).to receive(:destroy!).and_raise(ActiveRecord::InvalidForeignKey.new("retained history"))
      expect(PayrollAccess::RevocationDispatcher).to receive(:call).with(first_admin)
      expect(RevokeEmployeeSessionsJob).to receive(:perform_later).with(first_admin.id, kind_of(String))

      delete "/api/v1/admin/organizations/#{managed_org.id}/admin_users/#{first_admin.id}", as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("removed_mode" => "deactivated")
      expect(first_admin.reload).to have_attributes(active: false, deactivation_reason: "deactivated")
      audit = TenantScope.as_system(reason: "Read fallback deactivate audit") do
        AuditLog.find_by!(action: "organizations#admin_user_deactivated", record_id: first_admin.id)
      end
      expect(audit.metadata).to include("reason" => "retained_history")
    end

    it "revokes stale demo organization email approvals when a pending email changes or an admin is deleted" do
      demo_org = create(:organization, demo: true, name: "Cleanup Demo Firm")
      demo_company = create(:company, organization: demo_org, name: "Cleanup Demo HQ")
      demo_org.update!(primary_company: demo_company)
      first_demo = create(
        :user,
        organization: demo_org,
        company: demo_company,
        role: "org_admin",
        email: "old-demo-admin@example.com",
        clerk_id: "pending_#{SecureRandom.uuid}",
        invitation_status: "pending"
      )
      second_demo = create(
        :user,
        organization: demo_org,
        company: demo_company,
        role: "org_admin",
        email: "keep-demo-admin@example.com"
      )
      DemoAccess.authorize_organization_invite!(organization: demo_org, email: first_demo.email, actor: super_admin)
      DemoAccess.authorize_organization_invite!(organization: demo_org, email: second_demo.email, actor: super_admin)
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_return({ success: false, error: "Clerk API not configured" })

      patch "/api/v1/admin/organizations/#{demo_org.id}/admin_users/#{first_demo.id}",
        params: { user: { email: "new-demo-admin@example.com" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(DemoOutbound.organization_listed?(demo_org, "old-demo-admin@example.com")).to be(false)
      expect(DemoOutbound.organization_listed?(demo_org, "new-demo-admin@example.com")).to be(true)

      delete "/api/v1/admin/organizations/#{demo_org.id}/admin_users/#{first_demo.id}", as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(DemoOutbound.organization_listed?(demo_org, "new-demo-admin@example.com")).to be(false)
      expect(DemoOutbound.organization_listed?(demo_org, "keep-demo-admin@example.com")).to be(true)
    end

    it "revokes the newly approved demo organization email when Clerk invitation replacement fails" do
      demo_org = create(:organization, demo: true, name: "Failed Replace Demo")
      demo_company = create(:company, organization: demo_org, name: "Failed Replace HQ")
      demo_org.update!(primary_company: demo_company)
      pending_demo = create(
        :user,
        organization: demo_org,
        company: demo_company,
        role: "org_admin",
        email: "stay-demo-admin@example.com",
        clerk_id: "pending_#{SecureRandom.uuid}",
        clerk_invitation_id: "inv_demo_stay",
        invitation_status: "pending"
      )
      DemoAccess.authorize_organization_invite!(organization: demo_org, email: pending_demo.email, actor: super_admin)
      allow_any_instance_of(Api::V1::Admin::OrganizationsController)
        .to receive(:invite_user)
        .and_return({ success: false, error: "Clerk rejected replacement" })

      patch "/api/v1/admin/organizations/#{demo_org.id}/admin_users/#{pending_demo.id}",
        params: { user: { email: "aborted-demo-admin@example.com" } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(DemoOutbound.organization_listed?(demo_org, "aborted-demo-admin@example.com")).to be(false)
      expect(DemoOutbound.organization_listed?(demo_org, "stay-demo-admin@example.com")).to be(true)
    end

    it "returns 422 cleanly when admin email is an empty mailto link" do
      post "/api/v1/admin/organizations/#{managed_org.id}/admin_users",
        params: { user: { email: "mailto:" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end
end
