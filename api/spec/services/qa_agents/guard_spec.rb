# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe QaAgents::Guard, :rls do
  let(:pattern) { "qa-owner+qa-%@example.test" }
  let(:organization) { create(:organization) }
  let(:demo_company) do
    create(:company, organization: organization, payroll_environment: "live", demo: true,
      subdomain_slug: "qa-guard-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "qa-guard-demo" })
  end
  let(:live_company) { create(:company, organization: organization, payroll_environment: "live") }

  # A demo company's client, employee-app and supervisor logins need a listed
  # address, just as the real QA Agent logins do.
  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[client worker].map { |name| qa_email(name) }.join(",")
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  def qa_email(name)
    "qa-owner+qa-#{name}@example.test"
  end

  def qa_user(role:, company: demo_company, name: role)
    create(:user, role: role, organization: organization, company: company, email: qa_email(name))
  end

  def demo_manager(name: "manager")
    qa_user(role: :manager, name: name).tap do |user|
      CompanyAssignment.create!(user: user, company: demo_company)
    end
  end

  def link_employee(user, company, status: "active")
    TenantScope.with_company(company.id) do
      department = create(:department, company: company)
      employee = create(:employee, company: company, department: department)
      EmployeeAccountLink.create!(user: user, company: company, employee: employee, status: status)
    end
  end

  def guard
    described_class.call(pattern)
  end

  it "fails closed when no login has a matching email, as a phone login never does" do
    create(:user, role: :portal_employee, organization: organization, company: live_company, email: nil, sign_in_phone_e164: "+16715550123")

    expect(guard).not_to be_ok
    expect(guard.reasons).to eq([ "pattern matches no users" ])
    expect(described_class.call("%")).not_to be_ok
  end

  it "passes a demo-only manager with explicit assignments and a portal employee linked to a demo employee" do
    manager = demo_manager
    worker = qa_user(role: :portal_employee, name: "worker")
    link_employee(worker, demo_company)
    link_employee(worker, live_company, status: "revoked")

    result = guard

    expect(result.reasons).to eq([])
    expect(result).to be_ok
    expect(result.lines).to eq([
      "user=#{manager.id} role=manager active=yes companies=#{demo_company.id}",
      "user=#{worker.id} role=portal_employee active=yes companies=#{demo_company.id}"
    ])
  end

  it "matches the pattern case-insensitively and ignores users outside it" do
    manager = demo_manager
    create(:user, role: :super_admin, organization: organization, company: live_company, email: "owner@example.test")
    User.where(id: manager.id).update_all("email = UPPER(email)")

    expect(guard).to be_ok
    expect(guard.lines.size).to eq(1)
  end

  describe "pattern checks" do
    it "fails a blank pattern" do
      expect(described_class.call("  ").reasons).to eq([ "pattern is blank" ])
      expect(described_class.call(nil)).not_to be_ok
    end

    it "fails a pattern without the QA marker, such as % alone" do
      demo_manager
      expect(described_class.call("%").reasons).to eq([ "pattern must contain +qa-" ])
    end

    it "fails a pattern that matches no users, so a typo can't pass" do
      expect(guard.reasons).to eq([ "pattern matches no users" ])
    end
  end

  it "fails an admin or other disallowed role" do
    %i[super_admin org_admin admin accountant tax_only employee].each do |role|
      qa_user(role: role, company: live_company, name: role.to_s)
    end

    reasons = guard.reasons.join("\n")
    %w[super_admin org_admin admin accountant tax_only employee].each do |role|
      expect(reasons).to include("role #{role} is not allowed")
    end
  end

  it "fails a manager assigned to a non-demo company" do
    manager = demo_manager
    CompanyAssignment.create!(user: manager, company: live_company)

    expect(guard.reasons).to eq([ "user=#{manager.id} reaches non-demo companies #{live_company.id}" ])
  end

  it "fails a manager that still falls back to its home company" do
    manager = qa_user(role: :manager)

    expect(manager.reload.explicit_company_assignments).to be(false)
    expect(guard.reasons).to eq([ "user=#{manager.id} manager without explicit company assignments falls back to its home company" ])
  end

  it "fails a client holding a grant to a non-demo company, even while its access is closed" do
    client = qa_user(role: :client, name: "client")
    CompanyAssignment.new(user: client, company: live_company).save!(validate: false)

    expect(guard.reasons).to eq([ "user=#{client.id} reaches non-demo companies #{live_company.id}" ])
  end

  it "fails a portal employee linked to an employee of a non-demo company" do
    worker = qa_user(role: :portal_employee, name: "worker")
    link_employee(worker, live_company, status: "former")

    expect(guard.reasons).to eq([ "user=#{worker.id} reaches non-demo companies #{live_company.id}" ])
  end

  it "fails a user with an active Tax staff access grant" do
    manager = demo_manager
    TenantScope.as_system(reason: "Grant Tax access for the QA guard spec") do
      TaxStaffAccessGrant.create!(organization: organization, user: manager, tax_role: "employee", status: "active",
        granted_at: Time.current)
    end

    expect(guard.reasons).to eq([ "user=#{manager.id} holds an active Tax staff access grant" ])
  end

  describe "Tax Client Portal links" do
    def portal_link(user, org, status: "active")
      TenantScope.with_tax_staff(org.id) do
        client = TaxClient.create!(organization: org, first_name: "Qa", last_name: "Taxpayer", email: "qa.taxpayer@example.test")
        TaxClientAccountLink.create!(organization: org, tax_client: client, user: user, relationship: "self",
          status: status, accepted_at: Time.current)
      end
    end

    it "fails a link to a real client's organization, even one the portal can't serve today" do
      manager = demo_manager
      portal_link(manager, organization)

      expect(guard.reasons).to eq([ "user=#{manager.id} has Tax portal links to non-demo organizations #{organization.id}" ])
    end

    def portal_invite(org, invited_email)
      TenantScope.with_tax_staff(org.id) do
        client = TaxClient.create!(organization: org, first_name: "Qa", last_name: "Invitee", email: "qa.invitee@example.test")
        _, digest = TaxClientAccountLink.generate_invite_token
        TaxClientAccountLink.create!(organization: org, tax_client: client, relationship: "self", status: "invited",
          invited_email: invited_email, invite_token_digest: digest, invite_expires_at: 14.days.from_now)
      end
    end

    it "fails an invitation to a real client's organization addressed to a QA login, which has no user until redeemed" do
      manager = demo_manager
      invite = portal_invite(organization, manager.email.upcase)

      expect(invite.user_id).to be_nil
      expect(guard.reasons).to eq([ "user=#{manager.id} has Tax portal links to non-demo organizations #{organization.id}" ])
    end

    it "ignores an invitation to a real client's organization addressed to someone else" do
      demo_manager
      portal_invite(organization, "someone.else@example.test")

      expect(guard.reasons).to eq([])
    end

    it "passes a link to a demo organization and a revoked link to a real one" do
      manager = demo_manager
      portal_link(manager, create(:organization, demo: true))
      other_organization = create(:organization)
      link = portal_link(manager, other_organization)
      TenantScope.with_tax_staff(other_organization.id) do
        link.update_columns(status: "revoked", revoked_at: Time.current, revocation_reason: "QA guard spec")
      end

      expect(guard.reasons).to eq([])
    end
  end

  it "writes nothing" do
    demo_manager
    allow(AuditLog).to receive(:record!)
    allow(TaxAuditLog).to receive(:append!)

    expect { guard }.not_to(change { TenantScope.as_system(reason: "QA guard spec count") { AuditLog.count } })
    expect(AuditLog).not_to have_received(:record!)
    expect(TaxAuditLog).not_to have_received(:append!)
  end

  describe "qa_agents:verify rake task" do
    before(:all) do
      Rails.application.load_tasks unless Rake::Task.task_defined?("qa_agents:verify")
    end

    def run_task(task_pattern)
      task = Rake::Task["qa_agents:verify"]
      task.reenable
      task.invoke(task_pattern)
    end

    it "prints one line per user and QA_AGENTS_OK=yes, never the email" do
      manager = demo_manager

      expect { run_task(pattern) }.to output(
        "user=#{manager.id} role=manager active=yes companies=#{demo_company.id}\nQA_AGENTS_OK=yes\n"
      ).to_stdout
    end

    it "prints QA_AGENTS_OK=no with reasons and exits non-zero" do
      admin = qa_user(role: :admin, company: live_company, name: "admin")

      expect { run_task(pattern) }
        .to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
        .and output(/QA_AGENTS_OK=no\nFAIL  user=#{admin.id} role admin is not allowed/).to_stdout
      expect { expect { run_task(pattern) }.to raise_error(SystemExit) }.not_to output(/example\.test/).to_stdout
    end

    context "with PATTERN set or cleared" do
      around do |example|
        saved = ENV.fetch("PATTERN", nil)
        ENV.delete("PATTERN")
        example.run
      ensure
        saved.nil? ? ENV.delete("PATTERN") : ENV["PATTERN"] = saved
      end

      it "fails closed with no pattern" do
        expect { run_task(nil) }
          .to raise_error(SystemExit)
          .and output("QA_AGENTS_OK=no\nFAIL  pattern is blank\n").to_stdout
      end

      it "reads the pattern from PATTERN when no argument is given" do
        manager = demo_manager
        ENV["PATTERN"] = pattern

        expect { run_task(nil) }.to output(
          "user=#{manager.id} role=manager active=yes companies=#{demo_company.id}\nQA_AGENTS_OK=yes\n"
        ).to_stdout
      end
    end
  end
end
