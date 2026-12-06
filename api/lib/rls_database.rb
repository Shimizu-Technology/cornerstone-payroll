# frozen_string_literal: true

require_relative "rls_tables"

module RlsDatabase
  class InvalidRuntimeRoleError < RuntimeError; end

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
