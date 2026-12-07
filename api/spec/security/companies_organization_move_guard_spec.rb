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
        expect_move_refused { connection.execute("UPDATE companies SET organization_id = NULL WHERE id = #{company.id}") }
        # A GUC can't stand in for the owner: the guard checks current_user only.
        expect_move_refused do
          connection.execute("SET LOCAL app.audit_log_maintenance_op = 'rehome_company_organization'")
          connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
          Company.where(id: company.id).update_all(organization_id: other_org.id)
        end

        expect(stored_organization_id).to eq(source_org.id)
      end
    end

    it "can't delete a company, so it can't delete and re-insert one under another organization" do
      TenantScope.as_system(reason: "Attempt a company delete as payroll_app") do
        expect(connection.select_value("SELECT has_table_privilege('companies', 'DELETE')")).to be(false)
        expect { connection.transaction(requires_new: true) { connection.execute("DELETE FROM companies WHERE id = #{company.id}") } }
          .to raise_error(ActiveRecord::StatementInvalid, /permission denied for table companies/) do |error|
            expect(error.cause).to be_a(PG::InsufficientPrivilege)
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

    it "deletes a company with no dependents" do
      TenantScope.as_system(reason: "Delete a company as the table owner") do
        expect(connection.delete("DELETE FROM companies WHERE id = #{company.id}")).to eq(1)
        expect(stored_organization_id).to be_nil
      end
    end
  end

  # Locally and in CI the table owner is a superuser, and pg_has_role is always
  # true for a superuser. Production's owner (neondb_owner) isn't one, so hand
  # the tables and the rehome function to a non-superuser BYPASSRLS role to
  # prove the guard keys on ownership, not superuser. Rolled back with the example.
  context "when a non-superuser role owns companies" do
    let(:owner_role) { "move_guard_owner_#{SecureRandom.hex(4)}" }
    let(:other_role) { "move_guard_other_#{SecureRandom.hex(4)}" }

    def transfer_ownership!(rehome_owner:)
      TenantScope.as_system(reason: "Hand companies to a non-superuser owner") do
        connection.execute("CREATE ROLE #{owner_role} NOLOGIN NOSUPERUSER BYPASSRLS")
        connection.execute("CREATE ROLE #{other_role} NOLOGIN NOSUPERUSER BYPASSRLS")
        connection.execute("GRANT USAGE ON SCHEMA public TO #{owner_role}, #{other_role}")
        %w[companies organizations audit_logs].each { |table| connection.execute("ALTER TABLE #{table} OWNER TO #{owner_role}") }
        connection.execute("GRANT SELECT, INSERT, UPDATE ON companies, organizations, audit_logs TO #{other_role}")
        connection.execute("ALTER FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} OWNER TO #{rehome_owner}")
      end
      expect(connection.select_value("SELECT rolsuper FROM pg_roles WHERE rolname = '#{owner_role}'")).to be(false)
    end

    it "refuses payroll_app, admits the rehome function, and lets the owner move directly" do
      transfer_ownership!(rehome_owner: owner_role)

      TenantScope.as_system(reason: "Move a company as the non-superuser owner") do
        connection.execute("SET LOCAL ROLE #{owner_role}")
        connection.execute("UPDATE companies SET organization_id = #{other_org.id} WHERE id = #{company.id}")
        connection.execute("UPDATE companies SET organization_id = #{source_org.id} WHERE id = #{company.id}")
        connection.execute("RESET ROLE")
      end
      expect(stored_organization_id).to eq(source_org.id)

      enforce_as_runtime_role!
      TenantScope.as_system(reason: "Move a company as payroll_app under a non-superuser owner") do
        expect_move_refused { connection.execute("UPDATE companies SET organization_id = #{other_org.id} WHERE id = #{company.id}") }

        connection.select_value("SELECT rehome_company_audit_logs(#{company.id}, #{source_org.id}, #{other_org.id})")
        expect(stored_organization_id).to eq(other_org.id)
        expect(AuditLog.find_by!(action: "audit_logs#rehomed", company_id: company.id).organization_id).to eq(other_org.id)
      end
    end

    it "refuses the rehome function when its owner doesn't own companies" do
      transfer_ownership!(rehome_owner: other_role)
      enforce_as_runtime_role!

      TenantScope.as_system(reason: "Rehome through a function owned by a non-owner") do
        expect_move_refused do
          connection.select_value("SELECT rehome_company_audit_logs(#{company.id}, #{source_org.id}, #{other_org.id})")
        end
        expect(stored_organization_id).to eq(source_org.id)
      end
    end
  end

  describe "drift detection" do
    def ensure_runtime_role!
      return if connection.select_value("SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app')")

      connection.execute("CREATE ROLE payroll_app NOLOGIN NOSUPERUSER NOBYPASSRLS")
    end

    def companies_owner
      connection.quote_column_name(connection.select_value("SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'companies'::regclass"))
    end

    def restore_trigger
      "CREATE OR REPLACE TRIGGER companies_organization_move_guard BEFORE UPDATE ON companies FOR EACH ROW " \
        "WHEN ((old.organization_id IS DISTINCT FROM new.organization_id)) EXECUTE FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD}"
    end

    it "fails DatabaseIntegrity when the guard function becomes SECURITY DEFINER or loses its search_path" do
      TenantScope.as_system(reason: "Flip move guard function attributes") do
        expect(DatabaseIntegrity.verify!(connection)).to be(true)

        connection.execute("ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} SECURITY DEFINER")
        expect { DatabaseIntegrity.verify!(connection) }
          .to raise_error(/function attributes differ: protect_companies_organization_move/)
        connection.execute("ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} SECURITY INVOKER")
        expect(DatabaseIntegrity.verify!(connection)).to be(true)

        connection.execute("ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} RESET search_path")
        expect { DatabaseIntegrity.verify!(connection) }
          .to raise_error(/function attributes differ: protect_companies_organization_move/)
        connection.execute("ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} SET search_path = pg_catalog, pg_temp")
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
      end
    end

    it "fails readiness when the trigger, function attributes, grants or rehome owner drift" do
      TenantScope.as_system(reason: "Flip move guard readiness inputs") do
        ensure_runtime_role!
        connection.execute("GRANT SELECT, INSERT, UPDATE ON companies TO payroll_app")
        expect(RlsDatabase.company_move_guard_ready?(connection)).to be(true)

        [
          [ "ALTER TABLE companies DISABLE TRIGGER companies_organization_move_guard",
            "ALTER TABLE companies ENABLE TRIGGER companies_organization_move_guard" ],
          [ "ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} SECURITY DEFINER",
            "ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} SECURITY INVOKER" ],
          [ "ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} RESET search_path",
            "ALTER FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} SET search_path = pg_catalog, pg_temp" ],
          [ "GRANT EXECUTE ON FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} TO PUBLIC",
            "REVOKE EXECUTE ON FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD} FROM PUBLIC" ],
          [ "GRANT DELETE ON companies TO payroll_app", "REVOKE DELETE ON companies FROM payroll_app" ],
          [ "GRANT #{companies_owner} TO payroll_app WITH INHERIT FALSE", "REVOKE #{companies_owner} FROM payroll_app" ],
          [ "CREATE OR REPLACE TRIGGER companies_organization_move_guard BEFORE UPDATE ON companies FOR EACH ROW " \
            "WHEN (false) EXECUTE FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD}", restore_trigger ],
          [ "CREATE OR REPLACE TRIGGER companies_organization_move_guard BEFORE UPDATE OF name ON companies FOR EACH ROW " \
            "WHEN ((old.organization_id IS DISTINCT FROM new.organization_id)) EXECUTE FUNCTION #{RlsDatabase::COMPANY_MOVE_GUARD}",
            restore_trigger ]
        ].each do |drift, restore|
          connection.execute(drift)
          expect(RlsDatabase.company_move_guard_ready?(connection)).to be(false), drift
          connection.execute(restore)
          expect(RlsDatabase.company_move_guard_ready?(connection)).to be(true), restore
        end

        bystander = "move_guard_bystander_#{SecureRandom.hex(4)}"
        connection.execute("CREATE ROLE #{bystander} NOLOGIN NOSUPERUSER")
        connection.execute("ALTER FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} OWNER TO #{bystander}")
        expect(RlsDatabase.company_move_guard_ready?(connection)).to be(false)
      end
    end
  end
end
