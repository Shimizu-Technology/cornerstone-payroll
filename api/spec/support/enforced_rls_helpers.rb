# frozen_string_literal: true

require "stringio"

module EnforcedRlsHelpers
  def enforce_as_runtime_role!(role: "payroll_app")
    quoted_role = connection.quote_column_name(role)
    TenantScope.as_system(reason: "Rehearse phase 3 enforcement") do
      # Enforce RLS before GRANT ... ON ALL TABLES. GRANT updates pg_class for
      # every table without locking the tables themselves; doing it first inside
      # an open transaction lets autovacuum/autoanalyze hold
      # ShareUpdateExclusiveLock on a table while waiting for ShareLock on our
      # transaction to update pg_class, deadlocking when ALTER TABLE later
      # requests AccessExclusiveLock on that table.
      previous_lock_timeout = connection.select_value("SHOW lock_timeout")
      failed = RlsEnforcement.enforce!(connection, RlsEnforcement.ordered_tables, out: StringIO.new)
      connection.execute("SET LOCAL lock_timeout = #{connection.quote(previous_lock_timeout)}")
      expect(failed).to be_empty

      role_exists = connection.select_value("SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = #{connection.quote(role)})")
      if role_exists
        raise "Test role already exists: #{role}" unless role == "payroll_app"
      else
        connection.execute("CREATE ROLE #{quoted_role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      end
      connection.execute("GRANT USAGE ON SCHEMA public, rls_admin TO #{quoted_role}")
      connection.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO #{quoted_role}")
      connection.execute("REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs FROM #{quoted_role}")
      connection.execute("REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.tax_audit_logs FROM #{quoted_role}")
      connection.execute("REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.website_audit_logs FROM #{quoted_role}")
      connection.execute("REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.certified_payroll_rule_sets FROM #{quoted_role}")
      connection.execute("REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.guam_ccpwr_schedules FROM #{quoted_role}")
      connection.execute("REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.tax_return_workflow_events FROM #{quoted_role}")
      connection.execute("REVOKE DELETE ON TABLE public.tax_return_consents FROM #{quoted_role}")
      connection.execute("REVOKE DELETE ON TABLE public.tax_client_account_links FROM #{quoted_role}")
      connection.execute("REVOKE DELETE ON TABLE public.companies FROM #{quoted_role}")
      connection.execute("GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO #{quoted_role}")
      connection.execute("GRANT EXECUTE ON FUNCTION #{RlsDatabase::LOGIN_LINK_DECISION} TO #{quoted_role}")
      connection.execute("GRANT EXECUTE ON FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} TO #{quoted_role}")
      connection.execute("GRANT EXECUTE ON FUNCTION #{DemoEmailApproval::FUNCTION} TO #{quoted_role}")
      connection.execute("GRANT EXECUTE ON FUNCTION #{DemoOrganizationEmailApproval::FUNCTION} TO #{quoted_role}")
      connection.execute("GRANT EXECUTE ON FUNCTION #{CertifiedPayrollRetentionGuards::HELD_KEY_SIGNATURE} TO #{quoted_role}")
      RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.each_key do |signature|
        connection.execute("GRANT EXECUTE ON FUNCTION #{signature} TO #{quoted_role}")
      end
      connection.execute("GRANT SELECT ON #{RlsDatabase::SWITCH} TO #{quoted_role}")
    end
    expect(RlsDatabase.enforcement_summary(connection)).to include("phase" => "enforced", "enforced_tables" => RlsTables::PROTECTED_TABLES.size)
    connection.execute("SET LOCAL ROLE #{quoted_role}")
    if role == "payroll_app"
      expect(RlsDatabase.verify_runtime!(connection)).to be(true)
    else
      role_check = RlsDatabase::ROLE_CHECK.sub("'payroll_app'", connection.quote(role))
      expect(connection.select_value(role_check)).to be(true)
    end
  end
end
