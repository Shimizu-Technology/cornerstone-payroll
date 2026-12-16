# frozen_string_literal: true

require "rails_helper"

# The runtime role reads the Guam CCPWR schedule but never writes it: new
# biennial schedules arrive by migration as the owner role (CertifiedPayrollGuards).
RSpec.describe "guam_ccpwr_schedules privileges" do
  let(:connection) { ApplicationRecord.connection }

  def privilege?(role, privilege)
    connection.select_value(
      "SELECT has_table_privilege(#{connection.quote(role)}, 'guam_ccpwr_schedules', #{connection.quote(privilege)})"
    )
  end

  it "leaves payroll_app with SELECT only after the runtime role's blanket grant, and PUBLIC with nothing" do
    unless connection.select_value("SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app')")
      connection.execute("CREATE ROLE payroll_app NOLOGIN NOSUPERUSER NOBYPASSRLS")
    end
    # What db/rls_runtime_role.sql and its default privileges give every table.
    connection.execute("GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE ON guam_ccpwr_schedules TO payroll_app, PUBLIC")
    connection.execute(CertifiedPayrollGuards.ccpwr_schema_sql(connection.select_value("SELECT current_schema()")))

    expect(privilege?("payroll_app", "SELECT")).to be(true)
    %w[INSERT UPDATE DELETE TRUNCATE].each { |privilege| expect(privilege?("payroll_app", privilege)).to be(false), privilege }
    expect(connection.select_value(<<~SQL)).to be(false)
      SELECT EXISTS (
        SELECT FROM pg_class c, aclexplode(c.relacl) acl
        WHERE c.oid = 'guam_ccpwr_schedules'::regclass AND acl.grantee = 0
      )
    SQL
  end

  it "re-revokes writes in rls_runtime_role.sql after the blanket grant" do
    sql = File.read(Rails.root.join("db/rls_runtime_role.sql"))
    blanket = sql.index("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO payroll_app;")
    revoke = sql.index("REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.guam_ccpwr_schedules FROM payroll_app;")
    expect(blanket).to be_present
    expect(revoke).to be > blanket
  end
end
