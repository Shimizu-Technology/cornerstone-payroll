# frozen_string_literal: true

require_relative "rls_tables"
require_relative "../db/migrate/support/isolated_tax_rls_runtime_functions"
require_relative "../db/migrate/support/tax_audit_log_guards"
require_relative "../db/migrate/support/tax_practice_access_guards"
require_relative "../db/migrate/support/tax_client_master_guards"
require_relative "../db/migrate/support/tax_client_portal_guards"
require_relative "../db/migrate/support/tax_return_workflow_guards"
require_relative "../db/migrate/support/tax_return_review_guards"
require_relative "../db/migrate/support/tax_compliance_template_guards"
require_relative "../db/migrate/support/website_module_guards"
require_relative "../db/migrate/support/legacy_tax_redirect_guards"
require_relative "../db/migrate/support/tax_bill_sharing_guards"

module RlsDatabase
  class InvalidRuntimeRoleError < RuntimeError; end
  class IsolatedRuntimeNotReadyError < RuntimeError; end

  POLICY_FILE = File.expand_path("../db/rls_policies.sql", __dir__)
  SWITCH = "rls_admin.rls_kill_switch"
  ROLE_CHECK = <<~SQL.squish.freeze
    SELECT current_user = 'payroll_app' AND NOT rolbypassrls AND NOT rolsuper
      AND has_table_privilege(current_user, '#{SWITCH}', 'SELECT')
      AND NOT has_table_privilege(current_user, '#{SWITCH}', 'INSERT,UPDATE,DELETE,TRUNCATE')
    FROM pg_roles WHERE rolname = current_user
  SQL

  SWITCH_CACHE = Concurrent::AtomicReference.new

  LOGIN_LINK_DECISION = "payroll_employee_login_link_decision(bigint, bigint, bigint[])"
  REHOME_AUDIT_LOGS = "rehome_company_audit_logs(bigint, bigint, bigint)"
  AUDIT_LOGS_APPEND_ONLY_STATUS = <<~SQL.squish.freeze
    SELECT
      EXISTS (
        SELECT 1 FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = 'audit_logs'
          AND t.tgname = 'audit_logs_append_only' AND NOT t.tgisinternal AND t.tgenabled IN ('O', 'A')
      ) AS append_only_trigger_enabled,
      EXISTS (
        SELECT 1 FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = 'audit_logs'
          AND t.tgname = 'audit_logs_no_truncate' AND NOT t.tgisinternal AND t.tgenabled IN ('O', 'A')
      ) AS no_truncate_trigger_enabled,
      EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'payroll_app') AS runtime_role_present,
      current_user = 'payroll_app' AS current_user_is_runtime,
      has_table_privilege('public', to_regclass('audit_logs'), 'UPDATE,DELETE,TRUNCATE') AS public_can_mutate,
      (SELECT has_table_privilege(r.oid, to_regclass('audit_logs'), 'SELECT') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_select,
      (SELECT has_table_privilege(r.oid, to_regclass('audit_logs'), 'INSERT') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_insert,
      (SELECT has_table_privilege(r.oid, to_regclass('audit_logs'), 'UPDATE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_update,
      (SELECT has_table_privilege(r.oid, to_regclass('audit_logs'), 'DELETE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_delete,
      (SELECT has_table_privilege(r.oid, to_regclass('audit_logs'), 'TRUNCATE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_truncate
  SQL
  REHOME_AUDIT_LOGS_STATUS = <<~SQL.squish.freeze
    WITH fn AS (
      SELECT p.*, coalesce(p.proacl, acldefault('f', p.proowner)) AS acl
      FROM pg_proc p WHERE p.oid = to_regprocedure('#{REHOME_AUDIT_LOGS}')
    )
    SELECT fn.prosecdef AS security_definer,
           coalesce('search_path=pg_catalog, pg_temp' = ANY (fn.proconfig), false) AS search_path_pinned,
           coalesce('row_security=off' = ANY (fn.proconfig), false) AS row_security_off,
           o.rolname AS owner, (o.rolbypassrls OR o.rolsuper) AS owner_bypasses_rls,
           (SELECT string_agg(g, ',' ORDER BY g) FROM (
              SELECT DISTINCT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END AS g
              FROM aclexplode(fn.acl) a WHERE a.privilege_type = 'EXECUTE') grantees) AS execute_grantees,
           EXISTS (SELECT FROM aclexplode(fn.acl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE') AS public_can_execute,
           EXISTS (SELECT FROM aclexplode(fn.acl) a WHERE a.is_grantable AND a.grantee <> fn.proowner) AS grant_option_granted,
           (SELECT has_function_privilege(r.oid, fn.oid, 'EXECUTE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_execute
    FROM fn JOIN pg_roles o ON o.oid = fn.proowner
  SQL
  # Read-only facts about the companies.organization_id move guard (#950). The
  # guard must be SECURITY INVOKER with a pinned search_path, the rehome
  # function's owner must hold the companies owner role (or the guard refuses
  # every transfer), and payroll_app must not DELETE companies or be a member
  # of the companies owner role, even without INHERIT, since SET ROLE would
  # make it the owner the guard admits. The trigger must stay a
  # BEFORE UPDATE row trigger with no column list and the organization_id
  # WHEN predicate, so it can't be kept in place but made inert.
  COMPANY_MOVE_GUARD = "protect_companies_organization_move()"
  COMPANY_MOVE_GUARD_WHEN = "WHEN ((old.organization_id IS DISTINCT FROM new.organization_id)) EXECUTE FUNCTION"
  COMPANY_MOVE_GUARD_STATUS = <<~SQL.squish.freeze
    WITH fn AS (
      SELECT p.*, coalesce(p.proacl, acldefault('f', p.proowner)) AS acl
      FROM pg_proc p WHERE p.oid = to_regprocedure('#{COMPANY_MOVE_GUARD}')
    )
    SELECT
      EXISTS (
        SELECT 1 FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = 'companies'
          AND t.tgname = 'companies_organization_move_guard' AND NOT t.tgisinternal AND t.tgenabled IN ('O', 'A')
          AND t.tgfoid = to_regprocedure('#{COMPANY_MOVE_GUARD}')
          AND t.tgtype = 19 AND cardinality(t.tgattr::int2[]) = 0
          AND strpos(pg_get_triggerdef(t.oid), '#{COMPANY_MOVE_GUARD_WHEN}') > 0
      ) AS trigger_enabled,
      (SELECT fn.oid IS NOT NULL FROM fn) IS TRUE AS function_installed,
      (SELECT fn.prosecdef FROM fn) AS security_definer,
      (SELECT coalesce('search_path=pg_catalog, pg_temp' = ANY (fn.proconfig), false) FROM fn) AS search_path_pinned,
      (SELECT EXISTS (SELECT FROM aclexplode(fn.acl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE') FROM fn) AS public_can_execute,
      (SELECT pg_has_role(p.proowner, c.relowner, 'USAGE') FROM pg_proc p, pg_class c
       WHERE p.oid = to_regprocedure('#{REHOME_AUDIT_LOGS}') AND c.oid = to_regclass('companies')) AS rehome_owner_owns_companies,
      (SELECT has_table_privilege(r.oid, to_regclass('companies'), 'DELETE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_delete,
      (SELECT pg_has_role(r.oid, c.relowner, 'MEMBER') FROM pg_roles r, pg_class c
       WHERE r.rolname = 'payroll_app' AND c.oid = to_regclass('companies')) AS runtime_has_owner_role
  SQL
  # Read-only facts about the cross-company login link decision function.
  # The owner must bypass RLS to see every company; only the owner and the
  # runtime role may execute it, and nobody else may hold a grant option.
  LOGIN_LINK_DECISION_STATUS = <<~SQL.squish.freeze
    WITH fn AS (
      SELECT p.*, coalesce(p.proacl, acldefault('f', p.proowner)) AS acl
      FROM pg_proc p WHERE p.oid = to_regprocedure('#{LOGIN_LINK_DECISION}')
    )
    SELECT fn.prosecdef AS security_definer, fn.provolatile = 's' AS stable,
           coalesce('search_path=pg_catalog, pg_temp' = ANY (fn.proconfig), false) AS search_path_pinned,
           coalesce('row_security=off' = ANY (fn.proconfig), false) AS row_security_off,
           o.rolname AS owner, (o.rolbypassrls OR o.rolsuper) AS owner_bypasses_rls,
           (SELECT string_agg(g, ',' ORDER BY g) FROM (
              SELECT DISTINCT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END AS g
              FROM aclexplode(fn.acl) a WHERE a.privilege_type = 'EXECUTE') grantees) AS execute_grantees,
           EXISTS (SELECT FROM aclexplode(fn.acl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE') AS public_can_execute,
           EXISTS (SELECT FROM aclexplode(fn.acl) a WHERE a.is_grantable AND a.grantee <> fn.proowner) AS grant_option_granted,
           (SELECT has_function_privilege(r.oid, fn.oid, 'EXECUTE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_execute
    FROM fn JOIN pg_roles o ON o.oid = fn.proowner
  SQL

  def self.install!(connection)
    schema = connection.select_value("SELECT current_schema()")
    connection.transaction do
      connection.execute("SET LOCAL lock_timeout = '3s'")
      connection.execute(File.read(POLICY_FILE))
    end
    RlsTables::PROTECTED_TABLES.each do |table|
      connection.transaction do
        connection.execute("SET LOCAL lock_timeout = '3s'")
        connection.execute(install_policy_sql(connection, schema, table))
      end
    end
    install_tax_policies!(connection)
    install_website_policies!(connection)
  end

  # Reinstalls the registered Tax policies (always enabled and forced) on every
  # Tax table that exists, so a schema load restores them with Payroll's.
  def self.install_tax_policies!(connection)
    RlsTables::RLS_TAX_PROTECTED_TABLES.each do |table|
      next unless connection.select_value("SELECT to_regclass(#{connection.quote(table)}) IS NOT NULL")

      connection.transaction do
        connection.execute("SET LOCAL lock_timeout = '3s'")
        install_tax_policy!(connection, table)
      end
    end
  end

  # Reinstalls the registered dual-scope Website policies (always enabled and
  # forced) on every Website table that exists, so a schema load restores them.
  def self.install_website_policies!(connection)
    RlsTables::RLS_WEBSITE_PROTECTED_TABLES.each do |table|
      next unless connection.select_value("SELECT to_regclass(#{connection.quote(table)}) IS NOT NULL")

      connection.transaction do
        connection.execute("SET LOCAL lock_timeout = '3s'")
        install_website_policy!(connection, table)
      end
    end
  end

  def self.install_policy_sql(connection, schema, table, policy_schema: nil)
    parent, foreign_key = RlsTables::RLS_PARENT_PROTECTED_TABLES[table]
    shared_read = RlsTables::RLS_SHARED_READ_TABLES.include?(table)
    org_scoped = RlsTables::RLS_ORG_PROTECTED_TABLES.include?(table)
    args = [ schema, table, parent, foreign_key, shared_read, policy_schema, org_scoped ].map { |value| connection.quote(value) }.join(", ")
    "SELECT pg_temp.install_company_policy(#{args})"
  end

  # Every policy on a relation as Postgres stores it: name, command,
  # permissive, roles and the deparsed USING and WITH CHECK expressions.
  def self.policy_definitions(connection, relation)
    connection.select_all(<<~SQL).to_a
      SELECT polname::text AS name, polcmd::text AS cmd, polpermissive AS permissive,
             (SELECT string_agg(CASE WHEN r = 0 THEN 'public' ELSE pg_get_userbyid(r)::text END, ',' ORDER BY 1)
              FROM unnest(polroles) AS r) AS roles,
             pg_get_expr(polqual, polrelid) AS qual, pg_get_expr(polwithcheck, polrelid) AS with_check
      FROM pg_policy WHERE polrelid = to_regclass(#{connection.quote(relation)})
      ORDER BY polname
    SQL
  end

  COMPARE_LOCK_TIMEOUT = "2s"

  # The protected tables whose policies differ from what rls:install would
  # create now. The installer builds the expected policies on a same-named
  # pg_temp copy of each table, so Postgres normalizes both sides the same
  # way. Each table compares in its own short transaction that rolls back at
  # once, so any lock it takes (pg_get_expr on the live table, a policy that
  # reads a parent table) is held only for that table and never queues
  # behind DDL such as rls:disable for longer than COMPARE_LOCK_TIMEOUT. The
  # copy's columns come from the catalog rather than LIKE, which would lock
  # the live table. Reads the live definitions before the copy exists, while
  # the table name still resolves to the real table.
  def self.policy_mismatches(connection, tables = RlsTables::PROTECTED_TABLES.to_a)
    schema = connection.select_value("SELECT current_schema()")
    function = File.read(POLICY_FILE)[/^-- BEGIN install_company_policy\n(.*)^-- END install_company_policy$/m, 1]
    raise "install_company_policy markers are missing from #{POLICY_FILE}" unless function

    tables.select do |table|
      differs = false
      connection.transaction(requires_new: true) do
        connection.execute("SET LOCAL lock_timeout = '#{COMPARE_LOCK_TIMEOUT}'")
        connection.execute(function)
        actual = policy_definitions(connection, "#{schema}.#{table}")
        connection.execute("CREATE TEMP TABLE #{connection.quote_table_name(table)} (#{column_definitions(connection, schema, table)})")
        connection.execute(install_policy_sql(connection, schema, table, policy_schema: "pg_temp"))
        differs = actual != policy_definitions(connection, "pg_temp.#{table}")
        raise ActiveRecord::Rollback
      end
      differs
    end
  end

  # The live table's columns and types, read from the catalog without
  # locking the table.
  def self.column_definitions(connection, schema, table)
    connection.select_value(<<~SQL)
      SELECT string_agg(format('%I %s', attname, format_type(atttypid, atttypmod)), ', ' ORDER BY attnum)
      FROM pg_attribute
      WHERE attrelid = to_regclass(#{connection.quote("#{schema}.#{table}")}) AND attnum > 0 AND NOT attisdropped
    SQL
  end

  def self.verify_runtime!(connection)
    return true if connection.select_value(ROLE_CHECK) == true

    raise InvalidRuntimeRoleError, "RLS runtime must use the non-bypass payroll_app role with SELECT-only access to #{SWITCH}"
  end

  def self.table_status(connection)
    names = RlsTables::PROTECTED_TABLES.map { |table| connection.quote(table) }.join(", ")
    shared = RlsTables::RLS_SHARED_READ_TABLES.map { |table| connection.quote(table) }.join(", ")
    connection.select_all(<<~SQL).to_a
      SELECT c.relname AS table, c.relrowsecurity AS enabled, c.relforcerowsecurity AS forced,
             (SELECT coalesce(array_agg(polname::text || ':' || polcmd::text ORDER BY polname), ARRAY[]::text[])
              FROM pg_policy WHERE polrelid = c.oid) =
              CASE WHEN c.relname IN (#{shared})
                THEN ARRAY['company_delete:d', 'company_insert:a', 'company_select:r', 'company_update:w']
                WHEN c.relname = 'employee_tax_id_history' THEN ARRAY['company_insert:a', 'company_select:r']
                ELSE ARRAY['company_isolation:*']
              END AS policy
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relname IN (#{names})
      ORDER BY c.relname
    SQL
  end

  def self.expected_phase?(connection, enforced:)
    tables = table_status(connection)
    tables.size == RlsTables::PROTECTED_TABLES.size && tables.all? do |row|
      row.fetch("policy") && row.fetch("enabled") == enforced && row.fetch("forced") == enforced
    end
  end

  # Counts by phase, with the tables that differ from the majority, so a
  # partial enforcement window reads at a glance.
  def self.enforcement_summary(connection)
    rows = table_status(connection)
    enforced = rows.select { |row| row.fetch("enabled") && row.fetch("forced") }.map { |row| row.fetch("table") }
    untouched = rows.reject { |row| row.fetch("enabled") || row.fetch("forced") }.map { |row| row.fetch("table") }
    mixed = rows.map { |row| row.fetch("table") } - enforced - untouched
    phase = if rows.size != RlsTables::PROTECTED_TABLES.size || rows.any? { |row| !row.fetch("policy") } then "not_installed"
    elsif enforced.size == rows.size then "enforced"
    elsif untouched.size == rows.size then "shadow"
    else "partial"
    end
    {
      "phase" => phase, "protected_tables" => RlsTables::PROTECTED_TABLES.size, "enforced_tables" => enforced.size,
      "not_enforced" => (phase == "partial" ? untouched : []), "enabled_xor_forced" => mixed
    }
  end

  # Fresh read of the kill switch: true, false, or nil when it is missing or
  # unreadable. Operators and readiness use this; the guard uses bypass_state.
  def self.kill_switch(connection)
    return nil unless connection.select_value("SELECT to_regclass('#{SWITCH}') IS NOT NULL") == true

    value = connection.select_value("SELECT bypass_enabled FROM #{SWITCH} WHERE singleton")
    [ true, false ].include?(value) ? value : nil
  rescue ActiveRecord::StatementInvalid
    nil
  end

  def self.login_link_decision_status(connection)
    row = connection.select_one(LOGIN_LINK_DECISION_STATUS)
    return { "installed" => false } unless row

    { "installed" => true }.merge(row).merge("execute_grantees" => row["execute_grantees"].to_s.split(","))
  end

  # The EXECUTE ACL must be exactly the owner plus payroll_app (or just the
  # owner where no runtime role exists yet), with no grant options handed out.
  def self.login_link_decision_ready?(connection)
    status = login_link_decision_status(connection)
    expected = [ status["owner"], ("payroll_app" unless status["runtime_can_execute"].nil?) ].compact.uniq.sort
    status.values_at("installed", "security_definer", "stable", "search_path_pinned", "row_security_off", "owner_bypasses_rls").all?(true) &&
      status["execute_grantees"].sort == expected && status["grant_option_granted"] == false &&
      status["runtime_can_execute"] != false
  end

  def self.audit_logs_append_only_status(connection)
    row = connection.select_one(AUDIT_LOGS_APPEND_ONLY_STATUS)
    fn_row = connection.select_one(REHOME_AUDIT_LOGS_STATUS)
    rehome = if fn_row
      { "installed" => true }.merge(fn_row).merge("execute_grantees" => fn_row["execute_grantees"].to_s.split(","))
    else
      { "installed" => false }
    end
    row.merge("rehome_function" => rehome)
  end

  def self.audit_logs_append_only_ready?(connection)
    status = audit_logs_append_only_status(connection)
    return false unless status.values_at("append_only_trigger_enabled", "no_truncate_trigger_enabled").all?(true)
    return false unless status["public_can_mutate"] == false

    if status["runtime_role_present"]
      return false unless status.values_at("runtime_can_update", "runtime_can_delete", "runtime_can_truncate").all?(false)
      if status["current_user_is_runtime"]
        return false unless status["runtime_can_select"] == true && status["runtime_can_insert"] == true
      end
    end

    rehome = status.fetch("rehome_function")
    expected = [ rehome["owner"], ("payroll_app" unless rehome["runtime_can_execute"].nil?) ].compact.uniq.sort
    rehome.values_at("installed", "security_definer", "search_path_pinned", "row_security_off", "owner_bypasses_rls").all?(true) &&
      rehome["execute_grantees"].sort == expected && rehome["public_can_execute"] == false &&
      rehome["grant_option_granted"] == false && rehome["runtime_can_execute"] != false
  end

  def self.company_move_guard_status(connection)
    connection.select_one(COMPANY_MOVE_GUARD_STATUS)
  end

  def self.company_move_guard_ready?(connection)
    status = company_move_guard_status(connection)
    status.values_at("trigger_enabled", "function_installed", "search_path_pinned", "rehome_owner_owns_companies").all?(true) &&
      status["security_definer"] == false && status["public_can_execute"] == false &&
      status["runtime_can_delete"] != true && status["runtime_has_owner_role"] != true
  end

  # Isolated Tax Practice and Website RLS (#968). Nothing below reads or
  # writes a Payroll protected table, the kill switch or Payroll's phase.
  #
  # Tax policies never unlock on Payroll's app.rls_mode = 'system' and never
  # read rls_admin.rls_kill_switch. A restrictive tax_isolation policy pins every
  # non-system row to app.current_organization_id under a Tax scope, and the
  # permissive policies grant one scope each (spec-tax-website §2):
  # - tax_system: app.rls_mode = 'tax_system' AND app.tax_scope = 'system'
  #   (TenantScope.as_tax_system), which Payroll's own policies don't accept.
  # - tax_staff (staff: :all) or tax_staff_select (staff: :select): the
  #   organization under app.tax_scope = 'staff'.
  # - portal: { client_column:, visible_column: nil, condition: nil,
  #   commands: [:select], insert_condition: nil, update_condition: nil,
  #   organization_wide: false }: tax_portal_select/insert/update for that
  #   organization's client, and only rows where visible_column is true and
  #   the trusted SQL condition holds. insert_condition is added to the INSERT
  #   check and update_condition to both UPDATE clauses. organization_wide: true
  #   (no client_column) is for organization configuration a portal may read,
  #   such as workflow stages.
  # - intake: { submission_column:, commands: [:select, :insert], condition: nil,
  #   insert_condition: nil, update_condition: nil }: tax_intake_select/insert/
  #   update for the one submission; the conditions are trusted SQL fragments.
  #   condition applies to every command; insert_condition is added to the
  #   INSERT check and update_condition to both UPDATE clauses, so an update
  #   can't move a row out of its own condition.
  TAX_POLICY_NAMES = %w[
    tax_isolation tax_system tax_staff tax_staff_select tax_portal_select tax_portal_insert tax_portal_update
    tax_intake_select tax_intake_insert tax_intake_update
  ].freeze
  WEBSITE_POLICY_NAMES = %w[
    website_isolation website_system website_org website_org_select website_company website_company_select
    website_public_insert
  ].freeze
  POLICY_COMMANDS = { "ALL" => "*", "SELECT" => "r", "INSERT" => "a", "UPDATE" => "w", "DELETE" => "d" }.freeze
  ISOLATED_GUC_READERS = (
    IsolatedTaxRlsRuntimeFunctions::GUC_READERS.keys.map { |name| "#{name}()" } +
    [ WebsiteModuleGuards::WEBSITE_COMPANY_ID_READER_SIGNATURE ]
  ).freeze
  # Isolated SECURITY DEFINER function => provolatile. Phase 3 registers the
  # portal and Website domain/audit functions here; p4.06 the legacy Tax URL
  # redirect lookup.
  ISOLATED_SECURITY_DEFINER_FUNCTIONS = {
    IsolatedTaxRlsRuntimeFunctions::RUNTIME_STATE_SIGNATURE => "s",
    TaxAuditLogGuards::APPEND_SIGNATURE => "v",
    TaxPracticeAccessGuards::GRANT_LOOKUP_SIGNATURE => "s",
    TaxClientMasterGuards::EMAIL_MATCH_SIGNATURE => "s",
    TaxClientMasterGuards::COMPANY_LINKS_SIGNATURE => "s",
    TaxComplianceTemplateGuards::REGION_POLICY_LOOKUP_SIGNATURE => "s",
    TaxClientPortalGuards::LINKS_FOR_USER_SIGNATURE => "s",
    TaxClientPortalGuards::INVITE_BY_DIGEST_SIGNATURE => "s",
    WebsiteModuleGuards::APPEND_SIGNATURE => "v",
    WebsiteModuleGuards::DOMAIN_RESOLVE_SIGNATURE => "s",
    LegacyTaxRedirectGuards::LOOKUP_SIGNATURE => "s",
    TaxBillSharingGuards::INSTRUCTIONS_SIGNATURE => "s"
  }.freeze
  # Append-only isolated table => [trigger function, { trigger => tgtype }].
  ISOLATED_APPEND_ONLY_TRIGGERS = {
    TaxAuditLogGuards::TABLE => [ TaxAuditLogGuards::TRIGGER_FUNCTION_SIGNATURE, TaxAuditLogGuards::TRIGGERS ].freeze,
    TaxReturnWorkflowGuards::EVENTS_TABLE => [
      TaxReturnWorkflowGuards::APPEND_ONLY_FUNCTION_SIGNATURE, TaxReturnWorkflowGuards::APPEND_ONLY_TRIGGERS
    ].freeze,
    WebsiteModuleGuards::AUDIT_TABLE => [
      WebsiteModuleGuards::AUDIT_TRIGGER_FUNCTION_SIGNATURE, WebsiteModuleGuards::AUDIT_TRIGGERS
    ].freeze
  }.freeze
  # Registered isolated tables payroll_app may only read; writes go through a
  # SECURITY DEFINER function.
  ISOLATED_SELECT_ONLY_TABLES = %w[tax_audit_logs website_audit_logs].freeze
  # Registered isolated tables payroll_app may read and insert into, never
  # update, delete or truncate (#972).
  ISOLATED_INSERT_ONLY_TABLES = [ TaxReturnWorkflowGuards::EVENTS_TABLE ].freeze
  # [current_user, database config name] => [failures, expiry]
  ISOLATED_RUNTIME_CACHE = Concurrent::Map.new
  ISOLATED_RUNTIME_TTL = 5
  ISOLATED_FUNCTION_STATUS = <<~SQL.squish.freeze
    WITH fn AS (
      SELECT p.*, coalesce(p.proacl, acldefault('f', p.proowner)) AS acl
      FROM pg_proc p WHERE p.oid = to_regprocedure(%<signature>s)
    )
    SELECT fn.prosecdef AS security_definer, fn.provolatile::text AS volatility,
           coalesce('search_path=pg_catalog, pg_temp' = ANY (fn.proconfig), false) AS search_path_pinned,
           coalesce('row_security=off' = ANY (fn.proconfig), false) AS row_security_off,
           o.rolname AS owner, (o.rolbypassrls OR o.rolsuper) AS owner_bypasses_rls,
           pg_has_role(current_user, fn.proowner, 'MEMBER') AS current_user_owns,
           (SELECT string_agg(g, ',' ORDER BY g) FROM (
              SELECT DISTINCT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END AS g
              FROM aclexplode(fn.acl) a WHERE a.privilege_type = 'EXECUTE') grantees) AS execute_grantees,
           EXISTS (SELECT FROM aclexplode(fn.acl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE') AS public_can_execute,
           EXISTS (SELECT FROM aclexplode(fn.acl) a WHERE a.is_grantable AND a.grantee <> fn.proowner) AS grant_option_granted,
           (SELECT has_function_privilege(r.oid, fn.oid, 'EXECUTE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_execute
    FROM fn JOIN pg_roles o ON o.oid = fn.proowner
  SQL

  # With no options, installs the registered ones. A registered intake
  # policy waits for its submission column (#987): an earlier migration that
  # reinstalls the registry on a fresh database runs before the column
  # exists, and the column's own migration installs the policy. Leaving it
  # out only withholds access, and verify_isolated_runtime! reports the
  # missing policy until it is installed.
  def self.install_tax_policy!(connection, table, **options)
    if options.empty?
      options = RlsTables::RLS_TAX_POLICY_OPTIONS.fetch(table, {})
      column = options.dig(:intake, :submission_column)
      options = options.except(:intake) if column && !connection.column_exists?(table, column)
    end
    connection.execute(install_tax_policy_sql(connection.select_value("SELECT current_schema()"), table, **options))
  end

  def self.install_tax_policy_sql(schema, table, **options)
    target = "#{PG::Connection.quote_ident(schema)}.#{PG::Connection.quote_ident(table)}"
    statements = [
      "ALTER TABLE #{target} ENABLE ROW LEVEL SECURITY",
      "ALTER TABLE #{target} FORCE ROW LEVEL SECURITY"
    ]
    statements += TAX_POLICY_NAMES.map { |name| "DROP POLICY IF EXISTS #{name} ON #{target}" }
    statements += tax_policies(schema, **options).map do |name, command, permissive, using, check|
      [
        "CREATE POLICY #{name} ON #{target} AS #{permissive ? 'PERMISSIVE' : 'RESTRICTIVE'} FOR #{command}",
        ("USING (#{using})" if using), ("WITH CHECK (#{check})" if check)
      ].compact.join(" ")
    end
    "#{statements.join(";\n")};"
  end

  def self.tax_policy_signatures(**options)
    tax_policies("public", **options).map do |name, command, permissive|
      "#{name}:#{POLICY_COMMANDS.fetch(command)}:#{permissive ? 'permissive' : 'restrictive'}"
    end.sort
  end

  # [name, command, permissive, USING, WITH CHECK] for each Tax policy.
  def self.tax_policies(schema, staff: :all, portal: nil, intake: nil)
    raise ArgumentError, "staff must be :all or :select" unless %i[all select].include?(staff)

    helper = ->(name) { "#{PG::Connection.quote_ident(schema)}.#{name}()" }
    column = ->(name) { PG::Connection.quote_ident(name.to_s) }
    tax_scope = helper.call("app_try_tax_scope")
    organization = "organization_id = #{helper.call('app_try_organization_id')}"
    scoped = ->(scope) { "#{organization} AND #{tax_scope} = '#{scope}'" }
    system = "current_setting('app.rls_mode', true) = 'tax_system' AND #{tax_scope} = 'system'"
    scopes = [ "staff", ("portal" if portal), ("intake_write" if intake) ].compact
    guard = "(#{system}) OR (#{organization} AND #{tax_scope} IN (#{scopes.map { |scope| "'#{scope}'" }.join(', ')}))"

    policies = [ [ "tax_isolation", "ALL", false, guard, guard ], [ "tax_system", "ALL", true, system, system ] ]
    policies << (staff == :all ? [ "tax_staff", "ALL", true, scoped.call("staff"), scoped.call("staff") ] :
      [ "tax_staff_select", "SELECT", true, scoped.call("staff"), nil ])
    if portal
      organization_wide = portal.to_h.symbolize_keys[:organization_wide] == true
      portal = tax_context_options(portal,
        %i[client_column visible_column condition commands insert_condition update_condition organization_wide],
        required: (:client_column unless organization_wide))
      raise ArgumentError, "An organization_wide portal policy has no client_column" if organization_wide && portal[:client_column]
      # An organization's shared, non-client rows (active stages, published
      # templates) are read-only to every portal session.
      if organization_wide && tax_commands(portal.fetch(:commands, [ :select ])) != [ :select ]
        raise ArgumentError, "An organization_wide portal policy is read-only"
      end

      read = scoped.call("portal")
      read += " AND #{column.call(portal[:client_column])} = #{helper.call('app_try_tax_client_id')}" unless organization_wide
      read += " AND #{column.call(portal[:visible_column])} = true" if portal[:visible_column]
      read += " AND (#{portal[:condition]})" if portal[:condition]
      insert = portal[:insert_condition] ? "#{read} AND (#{portal[:insert_condition]})" : read
      update = portal[:update_condition] ? "#{read} AND (#{portal[:update_condition]})" : read
      commands = tax_commands(portal.fetch(:commands, [ :select ]))
      policies << [ "tax_portal_select", "SELECT", true, read, nil ] if commands.include?(:select)
      policies << [ "tax_portal_insert", "INSERT", true, nil, insert ] if commands.include?(:insert)
      policies << [ "tax_portal_update", "UPDATE", true, update, update ] if commands.include?(:update)
    end
    if intake
      intake = tax_context_options(intake, %i[submission_column commands condition insert_condition update_condition],
        required: :submission_column)
      own = "#{scoped.call('intake_write')} AND #{column.call(intake[:submission_column])} = #{helper.call('app_try_tax_intake_submission_id')}"
      own += " AND (#{intake[:condition]})" if intake[:condition]
      commands = tax_commands(intake.fetch(:commands, %i[select insert]))
      insert = [ own, intake[:insert_condition] ].compact.map { |part| "(#{part})" }.join(" AND ")
      update = [ own, intake[:update_condition] ].compact.map { |part| "(#{part})" }.join(" AND ")
      policies << [ "tax_intake_select", "SELECT", true, own, nil ] if commands.include?(:select)
      policies << [ "tax_intake_insert", "INSERT", true, nil, insert ] if commands.include?(:insert)
      policies << [ "tax_intake_update", "UPDATE", true, update, update ] if commands.include?(:update)
    end
    policies
  end

  def self.tax_context_options(options, allowed, required:)
    options = options.to_h.symbolize_keys
    unknown = options.keys - allowed
    raise ArgumentError, "Unknown Tax policy options: #{unknown.join(', ')}" if unknown.any?
    raise ArgumentError, "Tax policy option #{required} is required" if required && options[required].blank?

    options
  end
  private_class_method :tax_context_options

  def self.tax_commands(commands)
    commands = Array(commands).map(&:to_sym)
    unknown = commands - %i[select insert update]
    raise ArgumentError, "Unknown Tax policy commands: #{unknown.join(', ')}" if unknown.any? || commands.empty?

    commands
  end
  private_class_method :tax_commands

  def self.install_website_policy!(connection, table, **options)
    options = RlsTables::RLS_WEBSITE_POLICY_OPTIONS.fetch(table, {}) if options.empty?
    connection.execute(install_website_policy_sql(connection.select_value("SELECT current_schema()"), table, **options))
  end

  def self.install_website_policy_sql(schema, table, **options)
    target = "#{PG::Connection.quote_ident(schema)}.#{PG::Connection.quote_ident(table)}"
    statements = [
      "ALTER TABLE #{target} ENABLE ROW LEVEL SECURITY",
      "ALTER TABLE #{target} FORCE ROW LEVEL SECURITY"
    ]
    statements += WEBSITE_POLICY_NAMES.map { |name| "DROP POLICY IF EXISTS #{name} ON #{target}" }
    statements += website_policies(schema, **options).map do |name, command, permissive, using, check|
      [
        "CREATE POLICY #{name} ON #{target} AS #{permissive ? 'PERMISSIVE' : 'RESTRICTIVE'} FOR #{command}",
        ("USING (#{using})" if using), ("WITH CHECK (#{check})" if check)
      ].compact.join(" ")
    end
    "#{statements.join(";\n")};"
  end

  def self.website_policy_signatures(**options)
    website_policies("public", **options).map do |name, command, permissive|
      "#{name}:#{POLICY_COMMANDS.fetch(command)}:#{permissive ? 'permissive' : 'restrictive'}"
    end.sort
  end

  # [name, command, permissive, USING, WITH CHECK] for each dual-scope Website
  # policy (#986). Never unlocks on Payroll's app.rls_mode = 'system', Tax's
  # app.rls_mode = 'tax_system', or rls_admin.rls_kill_switch.
  def self.website_policies(schema, scope_access: :all, public_write: false)
    raise ArgumentError, "scope_access must be :all or :select" unless %i[all select].include?(scope_access)

    helper = ->(name) { "#{PG::Connection.quote_ident(schema)}.#{name}()" }
    system = "current_setting('app.rls_mode', true) = 'website_system' AND #{helper.call('app_try_website_scope')} = 'system'"
    org = "company_id IS NULL AND organization_id = #{helper.call('app_try_organization_id')} " \
      "AND #{helper.call('app_try_website_org_scope')} = 'true'"
    company = "company_id = #{helper.call('app_try_website_company_id')} AND organization_id = #{helper.call('app_try_organization_id')} " \
      "AND #{helper.call('app_try_website_company_scope')} = 'true'"
    public_insert = "tenant_site_id = #{helper.call('app_try_website_public_site_id')}"
    guards = [ system, org, company, (public_insert if public_write) ].compact.map { |part| "(#{part})" }.join(" OR ")

    policies = [
      [ "website_isolation", "ALL", false, guards, guards ],
      [ "website_system", "ALL", true, system, system ]
    ]
    if scope_access == :all
      policies << [ "website_org", "ALL", true, org, org ]
      policies << [ "website_company", "ALL", true, company, company ]
    else
      policies << [ "website_org_select", "SELECT", true, org, nil ]
      policies << [ "website_company_select", "SELECT", true, company, nil ]
    end
    policies << [ "website_public_insert", "INSERT", true, nil, public_insert ] if public_write
    policies
  end

  def self.isolated_tables
    (RlsTables::RLS_TAX_PROTECTED_TABLES + RlsTables::RLS_WEBSITE_PROTECTED_TABLES).uniq.sort
  end

  def self.expected_isolated_policies(table)
    if RlsTables::RLS_TAX_PROTECTED_TABLES.include?(table)
      tax_policy_signatures(**RlsTables::RLS_TAX_POLICY_OPTIONS.fetch(table, {}))
    else
      RlsTables::RLS_WEBSITE_POLICY_SIGNATURES[table]&.sort
    end
  end

  # One row per registered Tax and Website table, including any that don't
  # exist yet, so a missing table reads as not installed.
  def self.isolated_table_status(connection)
    tables = isolated_tables
    return [] if tables.empty?

    names = tables.map { |table| connection.quote(table) }.join(", ")
    connection.select_all(<<~SQL).to_a.map do |row|
      SELECT t.name AS table, c.oid IS NOT NULL AS installed,
             coalesce(c.relrowsecurity, false) AS enabled, coalesce(c.relforcerowsecurity, false) AS forced,
             (SELECT coalesce(string_agg(p.polname::text || ':' || p.polcmd::text || ':' ||
                CASE WHEN p.polpermissive THEN 'permissive' ELSE 'restrictive' END, ',' ORDER BY p.polname), '')
              FROM pg_policy p WHERE p.polrelid = c.oid) AS policies,
             NOT EXISTS (SELECT FROM pg_policy p WHERE p.polrelid = c.oid AND p.polroles <> '{0}'::oid[]) AS public_roles,
             CASE WHEN c.oid IS NOT NULL THEN pg_has_role(current_user, c.relowner, 'MEMBER') END AS current_user_owns
      FROM unnest(ARRAY[#{names}]::text[]) AS t(name)
      LEFT JOIN pg_class c ON c.relname = t.name AND c.relkind IN ('r', 'p')
        AND c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema())
      ORDER BY t.name
    SQL
      actual = row.fetch("policies").to_s.split(",").sort
      policy = actual == expected_isolated_policies(row.fetch("table")) && row.fetch("public_roles") == true
      row.merge("policies" => actual, "policy" => policy)
    end
  end

  def self.isolated_function_status(connection)
    ISOLATED_SECURITY_DEFINER_FUNCTIONS.keys.to_h do |signature|
      row = connection.select_one(format(ISOLATED_FUNCTION_STATUS, signature: connection.quote(signature)))
      status = row ? { "installed" => true }.merge(row).merge("execute_grantees" => row["execute_grantees"].to_s.split(",")) : { "installed" => false }
      [ signature, status ]
    end
  end

  def self.isolated_function_ready?(status, volatility)
    expected = [ status["owner"], ("payroll_app" unless status["runtime_can_execute"].nil?) ].compact.uniq.sort
    status.values_at("installed", "security_definer", "search_path_pinned", "row_security_off", "owner_bypasses_rls").all?(true) &&
      status["volatility"] == volatility && status["execute_grantees"].sort == expected &&
      status["public_can_execute"] == false && status["grant_option_granted"] == false && status["runtime_can_execute"] != false
  end

  # Production and staging (and specs running as payroll_app) must use the
  # non-owner, non-bypass runtime role. Local development and owner-connected
  # unit specs skip only that check, as RlsConfiguration.verify_boot! does.
  def self.isolated_runtime_role_required?(connection)
    Rails.env.production? || connection.select_value("SELECT current_user = 'payroll_app'") == true
  end

  def self.isolated_runtime_failures(connection, require_runtime_role: isolated_runtime_role_required?(connection),
                                     tables: isolated_table_status(connection))
    failures = []
    if Rails.env.production? && RlsConfiguration.runtime_url.nil?
      failures << "Tax and Website require RLS_DATABASE_URL with RLS_CONTEXT_GUARD_MODE log or raise"
    end
    readers = ISOLATED_GUC_READERS.map { |signature| "to_regprocedure(#{connection.quote(signature)}) IS NULL" }.join(" OR ")
    failures << "app_try_* GUC readers are missing" if connection.select_value("SELECT #{readers}") == true

    if require_runtime_role
      role = connection.select_one("SELECT current_user::text AS name, rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user")
      unless role && role["name"] == "payroll_app" && role["rolsuper"] == false && role["rolbypassrls"] == false
        failures << "runtime role must be the non-superuser, non-bypass payroll_app role"
      end
    end

    tables.each do |row|
      table = row.fetch("table")
      next failures << "#{table} is missing" unless row.fetch("installed")

      failures << "#{table} must ENABLE row level security" unless row.fetch("enabled")
      failures << "#{table} must FORCE row level security" unless row.fetch("forced")
      failures << "#{table} policies differ from the registered isolation policies" unless row.fetch("policy")
      failures << "#{table} is owned by the runtime role" if require_runtime_role && row.fetch("current_user_owns")
    end

    isolated_function_status(connection).each do |signature, status|
      unless isolated_function_ready?(status, ISOLATED_SECURITY_DEFINER_FUNCTIONS.fetch(signature))
        failures << "#{signature} SECURITY DEFINER configuration or EXECUTE grants differ"
      end
      failures << "#{signature} is owned by the runtime role" if require_runtime_role && status["current_user_owns"]
    end

    # Like audit_logs_append_only_ready?: nobody else may write, and the
    # runtime role, where it exists, may never write. SELECT is required only
    # where the runtime role is, so an owner-connected test database on a
    # cluster that already has payroll_app doesn't fail closed.
    (ISOLATED_SELECT_ONLY_TABLES & isolated_tables).each do |table|
      relation = "to_regclass(#{connection.quote(table)})"
      privileges = connection.select_one(<<~SQL)
        SELECT has_table_privilege('public', #{relation}, 'INSERT,UPDATE,DELETE,TRUNCATE') AS public_can_write,
               (SELECT has_table_privilege(r.oid, #{relation}, 'SELECT') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_select,
               (SELECT has_table_privilege(r.oid, #{relation}, 'INSERT,UPDATE,DELETE,TRUNCATE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_write
        WHERE #{relation} IS NOT NULL
      SQL
      next unless privileges

      if privileges["public_can_write"] != false || privileges["runtime_can_write"] == true ||
          (require_runtime_role && privileges["runtime_can_select"] != true)
        failures << "payroll_app must hold SELECT only on #{table}"
      end
    end
    (ISOLATED_INSERT_ONLY_TABLES & isolated_tables).each do |table|
      relation = "to_regclass(#{connection.quote(table)})"
      privileges = connection.select_one(<<~SQL)
        SELECT has_table_privilege('public', #{relation}, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE') AS public_can_access,
               (SELECT has_table_privilege(r.oid, #{relation}, 'SELECT') AND has_table_privilege(r.oid, #{relation}, 'INSERT')
                FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_append,
               (SELECT has_table_privilege(r.oid, #{relation}, 'UPDATE,DELETE,TRUNCATE') FROM pg_roles r WHERE r.rolname = 'payroll_app') AS runtime_can_change
        WHERE #{relation} IS NOT NULL
      SQL
      next unless privileges

      if privileges["public_can_access"] != false || privileges["runtime_can_change"] == true ||
          (require_runtime_role && privileges["runtime_can_append"] != true)
        failures << "payroll_app must hold SELECT and INSERT only on #{table}"
      end
    end
    failures + isolated_append_only_failures(connection) + TaxReturnReviewGuards.runtime_failures(connection)
  end

  # Both immutability triggers must stay enabled with their exact timing and
  # events, call the SECURITY INVOKER guard with a pinned search_path, and have
  # no column list, so a grant drift still can't change a row.
  def self.isolated_append_only_failures(connection)
    ISOLATED_APPEND_ONLY_TRIGGERS.select { |table, _| isolated_tables.include?(table) }
      .flat_map do |table, (function, triggers)|
        guard = "to_regprocedure(#{connection.quote(function)})"
        ready = connection.select_value(<<~SQL)
          SELECT count(*) = #{triggers.size} AND bool_and(NOT p.prosecdef) AND
                 bool_and(coalesce('search_path=pg_catalog, pg_temp' = ANY (p.proconfig), false))
          FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
          WHERE t.tgrelid = to_regclass(#{connection.quote(table)}) AND NOT t.tgisinternal
            AND t.tgenabled IN ('O', 'A') AND t.tgfoid = #{guard} AND cardinality(t.tgattr::int2[]) = 0 AND t.tgqual IS NULL
            AND (t.tgname, t.tgtype) IN (#{triggers.map { |name, type| "(#{connection.quote(name)}, #{Integer(type)})" }.join(', ')})
        SQL
        next [] if ready == true || connection.select_value("SELECT to_regclass(#{connection.quote(table)}) IS NULL")

        [ "#{table} append-only triggers are missing, disabled or changed" ]
      end
  end

  def self.isolated_runtime_status(connection)
    tables = isolated_table_status(connection)
    failures = isolated_runtime_failures(connection, tables: tables)
    {
      "ready" => failures.empty?, "failures" => failures,
      "tax_tables" => RlsTables::RLS_TAX_PROTECTED_TABLES.size, "website_tables" => RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size,
      "tables" => tables, "functions" => isolated_function_status(connection)
    }
  end

  # Every Tax and Website entry point calls this and fails closed (503 or
  # raise) unless it passes. The result, pass or fail, is cached for
  # ISOLATED_RUNTIME_TTL seconds like the kill switch, per database role and
  # database config, so an owner connection's result never answers for the
  # runtime role; errors are not cached.
  def self.verify_isolated_runtime!(connection)
    key = [ connection.select_value("SELECT current_user::text"), connection.pool.db_config.name ].freeze
    cached = ISOLATED_RUNTIME_CACHE[key]
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    failures = if cached && now < cached.last
      cached.first
    else
      isolated_runtime_failures(connection).freeze.tap do |result|
        ISOLATED_RUNTIME_CACHE[key] = [ result, now + ISOLATED_RUNTIME_TTL ].freeze
      end
    end
    return true if failures.empty?

    raise IsolatedRuntimeNotReadyError, "Isolated Tax and Website RLS runtime is not ready: #{failures.join('; ')}"
  end

  def self.reset_isolated_runtime_cache!
    ISOLATED_RUNTIME_CACHE.clear
  end

  # The guard and tenant scope treat only a known bypass as a bypass, so an
  # unreadable switch keeps them enforcing.
  def self.bypass_enabled?(connection)
    bypass_state(connection) == true
  end

  # true, false, or nil when the singleton row is missing (unknown). Callers
  # that open something on "no bypass" must compare with false, so unknown
  # fails closed. Tests can exercise the switch explicitly; production
  # consults the durable switch only after the direct runtime URL has been
  # configured.
  def self.bypass_state(connection)
    return false unless RlsConfiguration.runtime_url

    cached = SWITCH_CACHE.get
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return cached.first if cached && now < cached.last

    value = connection.select_value("SELECT bypass_enabled FROM #{SWITCH} WHERE singleton")
    state = [ true, false ].include?(value) ? value : nil
    SWITCH_CACHE.compare_and_set(cached, [ state, now + 5 ].freeze)
    state
  end
end
