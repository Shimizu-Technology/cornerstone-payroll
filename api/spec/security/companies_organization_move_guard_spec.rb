# frozen_string_literal: true

require "rails_helper"

# Issue #950: payroll_app may only move a company between organizations through
# the SECURITY DEFINER rehome_company_audit_logs(...) function, which leaves an
# audit_logs#rehomed trace row. The table owner and migrations are unaffected.
RSpec.describe "companies.organization_id move guard", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:source_org) { create(:organization, slug: "move-guard-source-#{SecureRandom.hex(4)}") }
  let!(:other_org) { create(:organization, slug: "move-guard-other-#{SecureRandom.hex(4)}") }
  let!(:company) { create(:company, organization: source_org, name: "Move Guard Co") }

  def expect_move_refused(&block)
    expect { connection.transaction(requires_new: true, &block) }
      .to raise_error(ActiveRecord::StatementInvalid, /companies\.organization_id can only change through rehome_company_audit_logs/) do |error|
        expect(error.cause).to be_a(PG::InsufficientPrivilege)
      end
  end

  def stored_organization_id
    connection.select_value("SELECT organization_id FROM companies WHERE id = #{company.id}")
  end

  context "as payroll_app" do
    before { enforce_as_runtime_role! }

    it "refuses direct organization_id changes even in system mode" do
      expect(connection.select_value("SELECT current_user")).to eq("payroll_app")

      TenantScope.as_system(reason: "Attempt a direct company move as payroll_app") do
        expect_move_refused { Company.where(id: company.id).update_all(organization_id: other_org.id) }
        expect_move_refused { connection.execute("UPDATE companies SET organization_id = #{other_org.id} WHERE id = #{company.id}") }
        expect_move_refused { company.update_columns(organization_id: other_org.id) }
        expect_move_refused { company.reload.update!(organization: other_org) }
        expect_move_refused do
          connection.execute(<<~SQL)
            INSERT INTO companies SELECT * FROM companies WHERE id = #{company.id}
            ON CONFLICT (id) DO UPDATE SET organization_id = #{other_org.id}
          SQL
        end
        # A GUC can't stand in for the owner: the guard checks current_user only.
        expect_move_refused do
          connection.execute("SET LOCAL app.audit_log_maintenance_op = 'rehome_company_organization'")
          connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
          Company.where(id: company.id).update_all(organization_id: other_org.id)
        end

        expect(stored_organization_id).to eq(source_org.id)
      end
    end

    it "still updates other company columns, including a same-value organization_id write" do
      TenantScope.as_system(reason: "Update company columns as payroll_app") do
        expect(Company.where(id: company.id).update_all(name: "Renamed Move Guard Co", organization_id: source_org.id)).to eq(1)
        company.reload.update!(city: "Hagatna")
      end

      TenantScope.with_company(company.id) do
        company.reload.update!(phone: "671-555-0100")
      end

      company.reload
      expect([ company.name, company.city, company.phone ]).to eq([ "Renamed Move Guard Co", "Hagatna", "671-555-0100" ])
      expect(company.organization_id).to eq(source_org.id)
    end

    it "still inserts companies with an organization_id" do
      created = TenantScope.as_system(reason: "Create a company as payroll_app") do
        create(:company, organization: other_org, name: "Inserted Move Guard Co")
      end

      expect(created.reload.organization_id).to eq(other_org.id)
    end

    it "moves the company through rehome_company_audit_logs and appends the trace row" do
      TenantScope.as_system(reason: "Move a company through the rehome function as payroll_app") do
        connection.select_value("SELECT rehome_company_audit_logs(#{company.id}, #{source_org.id}, #{other_org.id})")

        expect(stored_organization_id).to eq(other_org.id)
        trace = AuditLog.find_by!(action: "audit_logs#rehomed", company_id: company.id)
        expect(trace.organization_id).to eq(other_org.id)
        expect(trace.metadata).to include("source_organization_id" => source_org.id,
                                          "destination_organization_id" => other_org.id,
                                          "session_user" => connection.select_value("SELECT session_user"))
      end
    end
  end

  context "as the table owner" do
    it "changes organization_id directly, as migrations do" do
      expect(connection.select_value("SELECT current_user")).not_to eq("payroll_app")

      TenantScope.as_system(reason: "Move a company as the table owner") do
        expect(Company.where(id: company.id).update_all(organization_id: other_org.id)).to eq(1)
        expect(stored_organization_id).to eq(other_org.id)
        expect(AuditLog.where(action: "audit_logs#rehomed", company_id: company.id)).not_to exist
      end
    end
  end
end
