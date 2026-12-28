require "rails_helper"

RSpec.describe "Api::V1::Admin::Companies", type: :request do
  let!(:organization) { create(:organization, name: "Staff Firm") }
  let!(:staff_company) { create(:company, organization: organization, name: "Staff HQ") }
  let!(:client_company) { create(:company, organization: organization, name: "Client A") }
  let!(:inactive_client_company) { create(:company, organization: organization, name: "Inactive Client", active: false) }

  let!(:admin_user) do
    User.create!(
      company: staff_company,
      organization: organization,
      email: "companies-admin@example.com",
      name: "Companies Admin",
      role: "admin",
      active: true
    )
  end

  let!(:client_assignment) { CompanyAssignment.create!(user: admin_user, company: client_company) }
  let!(:inactive_assignment) { CompanyAssignment.create!(user: admin_user, company: inactive_client_company) }

  let!(:active_staff_employee) { create(:employee, company: staff_company, department: nil, status: "active") }
  let!(:inactive_staff_employee) { create(:employee, company: staff_company, department: nil, status: "inactive") }
  let!(:active_client_employee) { create(:employee, company: client_company, department: nil, status: "active") }

  before do
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id).and_return(admin_user.id)
  end

  describe "GET /api/v1/admin/companies" do
    it "returns accessible companies with active and total employee counts" do
      get "/api/v1/admin/companies"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "can_manage_clients" => true,
        "can_switch_company" => true
      )
      companies = response.parsed_body.fetch("companies")

      staff_payload = companies.find { |row| row.fetch("id") == staff_company.id }
      client_payload = companies.find { |row| row.fetch("id") == client_company.id }

      expect(staff_payload).to include(
        "active_employees" => 1,
        "total_employees" => 2
      )
      expect(client_payload).to include(
        "active_employees" => 1,
        "total_employees" => 1
      )
    end

    it "filters inactive companies when active=true" do
      get "/api/v1/admin/companies", params: { active: true }

      expect(response).to have_http_status(:ok)
      company_ids = response.parsed_body.fetch("companies").map { |row| row.fetch("id") }

      expect(company_ids).to include(staff_company.id, client_company.id)
      expect(company_ids).not_to include(inactive_client_company.id)
    end
  end

  describe "PATCH /api/v1/admin/companies/:id" do
    it "keeps sealed backup workspaces read-only even when a production client is active" do
      backup = create(
        :company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "backup_snapshot",
        test_workspace_sealed_at: Time.current,
        migration_source_company: client_company,
        migration_rehearsal_status: "ready",
        name: "Client A — Backup"
      )

      patch "/api/v1/admin/companies/#{backup.id}", params: {
        company: { name: "Changed backup" }
      }

      expect(response).to have_http_status(:forbidden)
      expect(backup.reload.name).to eq("Client A — Backup")

      get "/api/v1/admin/companies/#{backup.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("company", "can_update")).to be(false)
      expect(response.parsed_body.dig("company", "editable_fields")).to eq([])
    end

    it "lets organization admins configure the simple payroll register" do
      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: {
          simple_payroll_register_enabled: true
        }
      }

      expect(response).to have_http_status(:ok)
      expect(client_company.reload.simple_payroll_register_enabled).to be(true)
      expect(response.parsed_body.dig("company", "simple_payroll_register_enabled")).to be(true)
      expect(response.parsed_body.dig("company", "editable_fields")).to include("simple_payroll_register_enabled")
    end

    it "lets organization admins deliberately enable the historical payroll workspace" do
      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: { historical_payroll_enabled: true }
      }

      expect(response).to have_http_status(:ok)
      expect(client_company.reload.historical_payroll_enabled).to be(true)
      expect(response.parsed_body.dig("company", "historical_payroll_enabled")).to be(true)
      expect(response.parsed_body.dig("company", "editable_fields")).to include("historical_payroll_enabled")
    end

    it "resets field-level check layout overrides when stock type changes from client management" do
      client_company.update!(
        check_stock_type: "top_check",
        check_layout_config: {
          "check_face" => {
            "payee" => { "x" => 72.0, "y" => 205.0 }
          }
        }
      )

      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: {
          check_stock_type: "first_hawaiian_4up",
          check_layout_config: {
            check_face: {
              date: { x: 474, y: 245 }
            }
          }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(client_company.reload.check_stock_type).to eq("first_hawaiian_4up")
      expect(client_company.check_layout_config).to eq({})
    end

    it "preserves valid First Hawaiian drift calibration from client management" do
      client_company.update!(check_stock_type: "first_hawaiian_4up")

      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: {
          check_layout_config: {
            calibration: { slot_pitch_adjustment: 7.2 },
            check_face: {
              memo: { x: 285.6, y: 58 }
            }
          }
        }
      }

      expect(response).to have_http_status(:ok)
      client_company.reload
      expect(client_company.check_layout_config.dig("calibration", "slot_pitch_adjustment")).to eq(7.2)
      expect(client_company.check_layout_config.dig("check_face", "memo", "x")).to eq(285.6)
    end

    it "clears the active printer profile when calibration settings change" do
      profile = PrinterProfile.create!(
        organization: organization,
        name: "Office Printer",
        check_stock_type: client_company.check_stock_type,
        check_offset_x: client_company.check_offset_x,
        check_offset_y: client_company.check_offset_y,
        check_layout_config: client_company.check_layout_config
      )
      client_company.update!(active_printer_profile: profile)

      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: {
          check_offset_x: 0.125
        }
      }

      expect(response).to have_http_status(:ok)
      expect(client_company.reload.active_printer_profile_id).to be_nil
    end
  end

  describe "POST /api/v1/admin/companies" do
    it "associates one creation audit with the new client rather than the selected client" do
      organization.update!(client_limit: nil)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id).and_return(client_company.id)
      audits = AuditLog.where(action: "companies#create")
      original_ids = audits.pluck(:id)

      expect {
        post "/api/v1/admin/companies", params: {
          company: { name: "New Audit Client", pay_frequency: "biweekly" }
        }
      }.to change(audits, :count).by(1)

      expect(response).to have_http_status(:created)
      created_id = response.parsed_body.fetch("company").fetch("id")
      expect(created_id).not_to eq(client_company.id)
      audit = audits.where.not(id: original_ids).sole
      expect(audit).to have_attributes(
        company_id: created_id, organization_id: organization.id,
        record_id: created_id, record_type: "companies",
        user_id: admin_user.id, subject_name: "New Audit Client"
      )
      expect(audits.where.not(id: original_ids).where(company_id: client_company.id)).to be_empty
    end

    it "does not record a company creation audit when normal validation rejects the client" do
      organization.update!(client_limit: nil)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id).and_return(client_company.id)

      expect {
        post "/api/v1/admin/companies", params: {
          company: { name: "", pay_frequency: "biweekly" }
        }
      }.not_to change(AuditLog, :count)

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "blocks client creation when the organization active live client limit is reached" do
      organization.update!(client_limit: 2)
      audit_count = AuditLog.count

      expect {
        post "/api/v1/admin/companies", params: {
          company: {
            name: "Client Over Limit",
            pay_frequency: "biweekly"
          }
        }
      }.not_to change(Company, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "client_limit_reached")
      # The refusal says what the New client form says before anything is typed.
      expect(response.parsed_body.fetch("error")).to start_with("Client limit reached: your firm has 2 of 2 clients")
      expect(response.parsed_body.dig("client_capacity", "at_limit")).to be(true)
      expect(response.parsed_body.fetch("errors")).to include("Client limit reached for this organization")
      expect(AuditLog.count).to eq(audit_count)
    end

    it "allows client creation when inactive companies exist below the active live client limit" do
      organization.update!(client_limit: 3)

      expect {
        post "/api/v1/admin/companies", params: {
          company: {
            name: "Third Active Client",
            pay_frequency: "biweekly"
          }
        }
      }.to change(Company, :count).by(1)

      expect(response).to have_http_status(:created)
    end

    it "allows client creation when the organization has unlimited clients" do
      organization.update!(client_limit: nil)

      expect {
        post "/api/v1/admin/companies", params: {
          company: {
            name: "Client Unlimited",
            pay_frequency: "biweekly"
          }
        }
      }.to change(Company, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(Company.find_by!(name: "Client Unlimited").organization_id).to eq(organization.id)
    end

    it "returns validation errors when no organization can be assigned" do
      platform_admin = instance_double(
        User,
        role: "super_admin",
        staff_member?: true,
        organization_admin?: true,
        super_admin?: true,
        organization: nil
      )
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user).and_return(platform_admin)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:enforce_company_access!)

      expect {
        post "/api/v1/admin/companies", params: {
          company: {
            name: "Client Without Org",
            pay_frequency: "biweekly"
          }
        }
      }.not_to change(Company, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors")).to include("Organization must exist")
    end
  end

  describe "assigned staff access" do
    let!(:accountant_user) do
      User.create!(
        company: staff_company,
        email: "assigned-accountant@example.com",
        name: "Assigned Accountant",
        role: "accountant",
        active: true
      )
    end

    before do
      CompanyAssignment.create!(user: accountant_user, company: client_company)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user).and_return(accountant_user)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id).and_return(accountant_user.id)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id).and_return(client_company.id)
    end

    it "lets assigned accountants view assigned client details" do
      get "/api/v1/admin/companies/#{client_company.id}"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("company")).to include(
        "id" => client_company.id,
        "can_update" => true,
        "editable_fields" => contain_exactly("address_line1", "address_line2", "ssa_address_line1", "ssa_address_line2", "city", "state", "zip", "phone", "email", "filing_contact_name")
      )
      expect(response.parsed_body.fetch("company")).not_to have_key("payroll_file_format_options")
    end

    it "requires client configuration access to write payroll file formats" do
      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: { payroll_intake_source_types: [ "cornerstone_workbook" ], payroll_intake_primary_portal_source: "cornerstone_workbook" }
      }, as: :json

      expect(response).to have_http_status(:forbidden)
      expect(client_company.reload.payroll_intake_source_types).to be_empty
    end

    it "lets assigned accountants update contact details but not admin-only fields" do
      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: {
          name: "Should Not Change",
          ein: "99-9999999",
          address_line1: "123 Marine Corps Drive",
          phone: "671-555-0100"
        }
      }

      expect(response).to have_http_status(:ok)
      client_company.reload
      expect(client_company.name).to eq("Client A")
      expect(client_company.ein).not_to eq("99-9999999")
      expect(client_company.address_line1).to eq("123 Marine Corps Drive")
      expect(client_company.phone).to eq("671-555-0100")
    end

    it "lets assigned accountants save and clear the Address for SSA filing without changing the stored address" do
      client_company.update!(address_line1: "1234 Chalan Pale Duenas Tamuning")
      patch "/api/v1/admin/companies/#{client_company.id}", params: { company: { ssa_address_line1: "1234 Chalan P Duenas", ssa_address_line2: "Attn Payroll" } }, as: :json

      expect(response).to have_http_status(:ok)
      expect(client_company.reload).to have_attributes(address_line1: "1234 Chalan Pale Duenas Tamuning", ssa_address_line1: "1234 Chalan P Duenas", ssa_address_line2: "Attn Payroll")
      get "/api/v1/admin/companies/#{client_company.id}"
      expect(response.parsed_body.fetch("company")).to include("ssa_address_line1" => "1234 Chalan P Duenas", "ssa_address_line2" => "Attn Payroll")

      patch "/api/v1/admin/companies/#{client_company.id}", params: { company: { ssa_address_line1: "1234 Chalan Pale Duenas Tamuning" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("22 characters or fewer")

      patch "/api/v1/admin/companies/#{client_company.id}", params: { company: { ssa_address_line1: "", ssa_address_line2: "" } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(client_company.reload).to have_attributes(ssa_address_line1: nil, ssa_address_line2: nil)
    end

    it "prevents assigned accountants from updating unassigned clients" do
      patch "/api/v1/admin/companies/#{inactive_client_company.id}", params: {
        company: { address_line1: "Nope" }
      }

      expect(response).to have_http_status(:forbidden)
    end

    it "prevents non-staff users from updating company details even when they can access the company" do
      client_user = User.create!(
        company: client_company,
        email: "assigned-client@example.com",
        name: "Assigned Client",
        role: "client",
        active: true
      )
      CompanyAssignment.create!(user: client_user, company: client_company)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:require_staff_access!)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user).and_return(client_user)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id).and_return(client_user.id)

      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: { address_line1: "Should Not Save" }
      }

      expect(response).to have_http_status(:forbidden)
      expect(client_company.reload.address_line1).not_to eq("Should Not Save")
    end

    it "does not let an accountant without Client management require client approval" do
      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: { client_payroll_approval_required: true, phone: "671-555-0101" }
      }

      expect(response).to have_http_status(:ok)
      expect(client_company.reload.client_payroll_approval_required).to be(false)
    end

    it "does not let a client user require client approval" do
      client_user = User.create!(
        company: client_company, email: "approval-client@example.com", name: "Approval Client", role: "client", active: true
      )
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user).and_return(client_user)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id).and_return(client_user.id)

      patch "/api/v1/admin/companies/#{client_company.id}", params: { company: { client_payroll_approval_required: true } }

      expect(response).to have_http_status(:forbidden)
      expect(client_company.reload.client_payroll_approval_required).to be(false)
    end
  end

  describe "turning off client payroll approval" do
    let!(:calculated) { create(:pay_period, :calculated, company: client_company) }
    let(:reason) { "Client requested a change for future payroll." }

    before do
      client_company.update!(client_payroll_approval_required: true)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:require_recent_verification!)
    end

    def disable_approval(reason, headers: {})
      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: { client_payroll_approval_required: false, client_approval_disable_reason: reason }
      }, headers: headers
    end

    context "with signed authentication claims" do
      include EmployeeLinkHelpers

      it "requires fresh direct sign-in to disable approval" do
        admin_user.update!(clerk_id: "user_disable_approval_fixture")
        allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:require_recent_verification!).and_call_original
        disable_approval(reason, headers: bearer(admin_user.clerk_id, fva: [ 45, 45 ], two_factor_enabled: true))
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")

        disable_approval(reason, headers: bearer(admin_user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true,
          act: { sub: "user_actor_fixture" }))
        expect(response).to have_http_status(:forbidden)
        expect(client_company.reload).to be_client_payroll_approval_required

        disable_approval(reason, headers: bearer(admin_user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true))
        expect(response).to have_http_status(:ok)
        expect(client_company.reload).not_to be_client_payroll_approval_required
      end
    end

    it "preserves the calculated run's gate and records the reason" do
      disable_approval(reason)
      expect(response).to have_http_status(:ok)
      expect(client_company.reload).not_to be_client_payroll_approval_required
      expect(calculated.reload).to be_client_payroll_approval_required
      expect(AuditLog.find_by!(action: "companies#update", record_id: client_company.id).metadata)
        .to include("client_approval_disable_reason" => reason)
      expect do
        PayrollReview::RevisionService.new(pay_period: calculated).verify_required_approval!
      end.to raise_error(PayrollReview::RevisionService::Error, /current client payroll review/)
    end

    it "refuses missing reasons and managers" do
      disable_approval(nil)
      expect(response).to have_http_status(:unprocessable_entity)
      admin_user.update!(role: "manager")
      disable_approval(reason)
      expect(response).to have_http_status(:forbidden)
      expect(client_company.reload).to be_client_payroll_approval_required
      expect(calculated.reload).not_to be_client_approval_retained
    end

    it "rolls back both the setting and retained flag if auditing fails" do
      allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::RecordInvalid.new(AuditLog.new))
      disable_approval(reason)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(client_company.reload).to be_client_payroll_approval_required
      expect(calculated.reload).not_to be_client_approval_retained
    end
  end

  describe "assigned manager access" do
    let!(:manager_user) do
      User.create!(
        company: staff_company, organization: organization, email: "assigned-manager@example.com",
        name: "Assigned Manager", role: "manager", active: true
      )
    end

    before do
      CompanyAssignment.create!(user: manager_user, company: client_company)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user).and_return(manager_user)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id).and_return(manager_user.id)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id).and_return(client_company.id)
    end

    it "offers managers the full client edit, including client approval" do
      get "/api/v1/admin/companies/#{client_company.id}"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("company", "editable_fields"))
        .to match_array(Api::V1::Admin::CompaniesController::ADMIN_EDITABLE_COMPANY_FIELDS.map(&:to_s))
      expect(response.parsed_body.dig("company", "client_capabilities")).to include("manage_client_administration")
    end

    it "saves and audits the explicit portal format independently of staff format order" do
      client_company.update!(payroll_intake_source_types: [ "mosa_revel" ])
      get "/api/v1/admin/companies/#{client_company.id}"
      expect(response.parsed_body.dig("company", "payroll_file_format_options")).to include(
        include("key" => "spike_email", "portal_submittable" => false),
        include("key" => "cornerstone_workbook", "portal_submittable" => true)
      )

      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: { payroll_intake_source_types: %w[mosa_revel cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook" }
      }, as: :json

      expect(response).to have_http_status(:ok)
      expect(client_company.reload.portal_submittable_intake_descriptor.key).to eq("cornerstone_workbook")
      audit = AuditLog.where(action: "companies#update", record_id: client_company.id).last
      expect(audit.metadata).to include(
        "before_values" => include("payroll_intake_primary_portal_source" => "mosa_revel"),
        "after_values" => include("payroll_intake_source_types" => %w[mosa_revel cornerstone_workbook], "payroll_intake_primary_portal_source" => "cornerstone_workbook")
      )

      patch "/api/v1/admin/companies/#{client_company.id}", params: {
        company: { payroll_intake_source_types: [], payroll_intake_primary_portal_source: nil }
      }, as: :json

      expect(response).to have_http_status(:ok)
      expect(client_company.reload).not_to be_portal_payroll_files_enabled
      expect(client_company.payroll_intake_source_types).to be_empty
    end

    it "rejects a missing, staff-only, or disabled primary format" do
      [ nil, "spike_email", "mosa_revel" ].each do |primary|
        patch "/api/v1/admin/companies/#{client_company.id}", params: {
          company: { payroll_intake_source_types: %w[spike_email cornerstone_workbook], payroll_intake_primary_portal_source: primary }
        }, as: :json
        expect(response).to have_http_status(:unprocessable_entity)
      end
      expect(client_company.reload.payroll_intake_source_types).to be_empty
    end

    it "lets managers require client approval before commit and audits the change" do
      patch "/api/v1/admin/companies/#{client_company.id}", params: { company: { client_payroll_approval_required: true } }

      expect(response).to have_http_status(:ok)
      expect(client_company.reload.client_payroll_approval_required).to be(true)
      audit = AuditLog.where(action: "companies#update", record_id: client_company.id).last
      expect(audit.user_id).to eq(manager_user.id)
      expect(audit.metadata).to include("changed_fields" => [ "client_payroll_approval_required" ])
    end

    it "keeps a test workspace's identity and status with organization admins, even for a workspace admin manager" do
      workspace = create(
        :company, organization: organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: client_company,
        migration_rehearsal_status: "ready", test_workspace_expires_at: 10.days.from_now, name: "Client A — Practice"
      )
      CompanyAssignment.create!(user: manager_user, company: workspace, workspace_access_level: "workspace_admin")
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id).and_return(workspace.id)

      get "/api/v1/admin/companies/#{workspace.id}"
      expect(response.parsed_body.dig("company", "editable_fields"))
        .to match_array(Api::V1::Admin::CompaniesController::STAFF_EDITABLE_COMPANY_FIELDS.map(&:to_s))

      patch "/api/v1/admin/companies/#{workspace.id}", params: {
        company: { active: false, name: "Renamed practice", client_payroll_approval_required: true, phone: "671-555-0199" }
      }

      expect(response).to have_http_status(:ok), response.body
      workspace.reload
      expect(workspace).to have_attributes(active: true, name: "Client A — Practice", client_payroll_approval_required: false, phone: "671-555-0199")
    end

    it "still keeps managers out of unassigned clients" do
      patch "/api/v1/admin/companies/#{inactive_client_company.id}", params: { company: { client_payroll_approval_required: true } }

      expect(response).to have_http_status(:forbidden)
      expect(inactive_client_company.reload.client_payroll_approval_required).to be(false)
    end
  end
end
