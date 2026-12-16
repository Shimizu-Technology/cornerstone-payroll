# frozen_string_literal: true

require "digest"

module LocalProd
  # Demo-shape guards for the local production copy only: BEFORE INSERT OR
  # UPDATE row triggers that refuse any organization without demo = true and
  # any company outside the two valid demo shapes, so nothing an audit does
  # can turn mirror data into a live tenant.
  #
  # The triggers live only in the mirror's database. They are never in a
  # migration, never in db/schema.rb and never part of DatabaseIntegrity's
  # snapshot (db/integrity.sql); spec/lib/local_prod/demo_guards_spec.rb
  # keeps it that way. ops/local-prod/up.sh installs them through
  # local_prod:synthetic:install_guards after cluster identity (both stages)
  # has passed, and smoke.sh reads them back with local_prod:synthetic:guards.
  # install! repeats both stages itself (ClusterIdentity) before its first
  # statement, so the task called directly can't write to another database.
  #
  # The functions sit in an owner-owned schema that payroll_app can't use,
  # with EXECUTE revoked from PUBLIC and payroll_app. PostgreSQL checks
  # EXECUTE only when a trigger is created, so the triggers still fire for
  # payroll_app's writes.
  module DemoGuards
    class Refused < StandardError; end

    SCHEMA = "local_prod_guard"
    RUNTIME_ROLE = "payroll_app"
    MESSAGE = "local_prod_guard"

    ORGANIZATION_BODY = <<~PLPGSQL
      BEGIN
        IF NEW.demo IS TRUE THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION '#{MESSAGE}: an organization in the local production copy must have demo = true'
          USING ERRCODE = 'check_violation';
      END;
    PLPGSQL

    # The two valid demo shapes, written so a NULL in any column is refused:
    # the converted shape (demo, live payroll, no test-workspace purpose) and
    # the test-workspace demo shape DemoCompany::Seed builds before
    # DemoCompany::ConvertToFlag converts it.
    COMPANY_BODY = <<~PLPGSQL
      BEGIN
        IF (NEW.demo IS TRUE AND NEW.payroll_environment IS NOT DISTINCT FROM 'live' AND NEW.test_workspace_purpose IS NULL)
          OR (NEW.demo IS FALSE AND NEW.payroll_environment IS NOT DISTINCT FROM 'migration_rehearsal'
            AND NEW.test_workspace_purpose IS NOT DISTINCT FROM 'demo') THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION '#{MESSAGE}: a company in the local production copy must have a demo shape'
          USING ERRCODE = 'check_violation';
      END;
    PLPGSQL

    Trigger = Data.define(:name, :table, :function, :body) do
      def qualified_function = "#{SCHEMA}.#{function}"
      def body_sha256 = Digest::SHA256.hexdigest(body)
    end

    # PostgreSQL fires a table's BEFORE row triggers in name order. The a_
    # prefix puts these ahead of the app's own guards (companies_demo_shape_
    # immutable, organizations_demo_immutable), so a refusal here never
    # depends on them, and any later error means these let the row through.
    TRIGGERS = [
      Trigger.new(name: "a_local_prod_require_demo_organization", table: "organizations",
        function: "require_demo_organization", body: ORGANIZATION_BODY),
      Trigger.new(name: "a_local_prod_require_demo_company_shape", table: "companies",
        function: "require_demo_company_shape", body: COMPANY_BODY)
    ].freeze

    # pg_trigger.tgtype bits.
    TYPE_ROW = 1
    TYPE_BEFORE = 2
    TYPE_INSERT = 4
    TYPE_DELETE = 8
    TYPE_UPDATE = 16
    TYPE_TRUNCATE = 32
    TYPE_INSTEAD = 64

    module_function

    def local_production? = SyntheticSeed.local_production?

    # Installs (or reinstalls) both triggers in one transaction, then reads
    # them back. Refuses before any statement outside a local production copy,
    # and before any write unless the two-stage cluster identity check passes
    # (read-only: files and SELECTs).
    def install!(connection: ActiveRecord::Base.connection, allowed: -> { local_production? },
                 identity: -> { ClusterIdentity.verify!(connection: connection) })
      raise Refused, "local_prod:synthetic:install_guards runs only in a local production copy (DEPLOYMENT_ENV=local)" unless allowed.call

      begin
        identity.call
      rescue ClusterIdentity::Refused => error
        raise Refused, "refusing to install the demo-shape guards: #{error.message}"
      end

      connection.transaction do
        connection.execute(install_sql(connection))
        failed = status(connection: connection).reject { |check| check[:ok] }
        raise Refused, "the demo-shape guards did not read back: #{failed.map { |check| check[:name] }.join(', ')}" if failed.any?
      end
      true
    end

    def install_sql(connection)
      runtime = connection.select_value("SELECT 1 FROM pg_roles WHERE rolname = #{connection.quote(RUNTIME_ROLE)}")
      statements = [
        "CREATE SCHEMA IF NOT EXISTS #{SCHEMA} AUTHORIZATION CURRENT_USER",
        "REVOKE ALL ON SCHEMA #{SCHEMA} FROM PUBLIC"
      ]
      TRIGGERS.each do |trigger|
        statements << <<~SQL.strip
          CREATE OR REPLACE FUNCTION #{trigger.qualified_function}() RETURNS trigger
            LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog, pg_temp
            AS $guard$#{trigger.body}$guard$
        SQL
        statements << "REVOKE ALL ON FUNCTION #{trigger.qualified_function}() FROM PUBLIC"
        statements << "REVOKE ALL ON FUNCTION #{trigger.qualified_function}() FROM #{RUNTIME_ROLE}" if runtime
        statements << "DROP TRIGGER IF EXISTS #{trigger.name} ON public.#{trigger.table}"
        statements << "CREATE TRIGGER #{trigger.name} BEFORE INSERT OR UPDATE ON public.#{trigger.table} " \
                      "FOR EACH ROW EXECUTE FUNCTION #{trigger.qualified_function}()"
        # ALWAYS: session_replication_role = replica can't skip it either.
        statements << "ALTER TABLE public.#{trigger.table} ENABLE ALWAYS TRIGGER #{trigger.name}"
      end
      statements.map { |statement| "#{statement};" }.join("\n")
    end

    # One check per property of each trigger: its table, events (INSERT and
    # UPDATE only), timing BEFORE, row level, no column list or WHEN clause,
    # always enabled, the function it calls (schema, owner, language,
    # SECURITY INVOKER, pinned search_path, SHA-256 of its body) and that
    # payroll_app can't execute it. Read-only.
    def status(connection: ActiveRecord::Base.connection)
      rows = connection.select_all(<<~SQL).to_a.index_by { |row| row["tgname"] }
        SELECT t.tgname, c.relname, tn.nspname AS table_schema, t.tgtype, t.tgenabled, t.tgattr::text AS tgattr,
               t.tgqual IS NULL AS no_when, p.proname, pn.nspname AS function_schema, p.prosrc, p.prosecdef,
               pg_get_userbyid(p.proowner) AS function_owner, pg_get_userbyid(c.relowner) AS table_owner,
               pg_get_userbyid(pn.nspowner) AS schema_owner, l.lanname, p.proconfig::text AS proconfig,
               (SELECT count(*) FROM pg_trigger other WHERE other.tgfoid = p.oid) AS bindings,
               CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = #{connection.quote(RUNTIME_ROLE)})
                 THEN has_function_privilege(#{connection.quote(RUNTIME_ROLE)}, p.oid, 'EXECUTE') END AS runtime_execute,
               has_function_privilege('public', p.oid, 'EXECUTE') AS public_execute
        FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace tn ON tn.oid = c.relnamespace
        JOIN pg_proc p ON p.oid = t.tgfoid
        JOIN pg_namespace pn ON pn.oid = p.pronamespace
        JOIN pg_language l ON l.oid = p.prolang
        WHERE NOT t.tgisinternal AND t.tgname IN (#{TRIGGERS.map { |trigger| connection.quote(trigger.name) }.join(', ')})
      SQL
      TRIGGERS.flat_map { |trigger| checks_for(trigger, rows[trigger.name]) }
    end

    def checks_for(trigger, row)
      return [ { name: "#{trigger.name} exists", ok: false } ] unless row

      type = row["tgtype"].to_i
      bit = ->(flag) { type.anybits?(flag) }
      [
        [ "exists on public.#{trigger.table}", row["relname"] == trigger.table && row["table_schema"] == "public" ],
        [ "fires on INSERT and UPDATE only", bit.(TYPE_INSERT) && bit.(TYPE_UPDATE) && !bit.(TYPE_DELETE) && !bit.(TYPE_TRUNCATE) ],
        [ "fires BEFORE", bit.(TYPE_BEFORE) && !bit.(TYPE_INSTEAD) ],
        [ "fires for each row", bit.(TYPE_ROW) ],
        [ "has no column list or WHEN clause", row["tgattr"].to_s.strip.empty? && truthy?(row["no_when"]) ],
        [ "is enabled always", row["tgenabled"] == "A" ],
        [ "calls #{trigger.qualified_function}", row["function_schema"] == SCHEMA && row["proname"] == trigger.function ],
        [ "its function is the only binding of that function", row["bindings"].to_i == 1 ],
        [ "its function body has SHA-256 #{trigger.body_sha256[0, 12]}", Digest::SHA256.hexdigest(row["prosrc"].to_s) == trigger.body_sha256 ],
        [ "its function is plpgsql, SECURITY INVOKER, search_path pinned",
          row["lanname"] == "plpgsql" && !truthy?(row["prosecdef"]) && row["proconfig"].to_s.include?("search_path=pg_catalog, pg_temp") ],
        [ "its function and schema belong to the table's owner",
          row["function_owner"] == row["table_owner"] && row["schema_owner"] == row["table_owner"] ],
        [ "#{RUNTIME_ROLE} and PUBLIC can't execute its function", !truthy?(row["runtime_execute"]) && !truthy?(row["public_execute"]) ]
      ].map { |name, ok| { name: "#{trigger.name} #{name}", ok: ok ? true : false } }
    end

    def truthy?(value) = [ true, "t", "true" ].include?(value)

    # Tries every valid and invalid shape, as inserts and updates, inside one
    # transaction that is always rolled back, as whoever the connection is.
    # Each case reports :accepted, :refused (by these guards) or, when a later
    # trigger or constraint refused a row these guards let through,
    # "passed guard, then <error class>". Needs one valid demo organization and
    # company to copy (the ids given); writes nothing that survives.
    def self_test(organization_id:, company_id:, connection: ActiveRecord::Base.connection,
                  identity: -> { ClusterIdentity.verify_connection!(connection: connection) })
      identity.call
      results = []
      connection.transaction(requires_new: true) do
        SelfTest.new(connection, organization_id, company_id, results).run
        raise ActiveRecord::Rollback
      end
      results
    end

    class SelfTest
      COMPANY_INVALID = {
        "live non-demo company" => { demo: false, payroll_environment: "live", test_workspace_purpose: nil },
        "sandbox" => { demo: false, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox" },
        "backup snapshot" => { demo: false, payroll_environment: "migration_rehearsal", test_workspace_purpose: "backup_snapshot" },
        "migration rehearsal" => { demo: false, payroll_environment: "migration_rehearsal", test_workspace_purpose: "migration_rehearsal" },
        "demo flag with a test-workspace purpose" => { demo: true, payroll_environment: "live", test_workspace_purpose: "demo" },
        "demo flag on a migration rehearsal" => { demo: true, payroll_environment: "migration_rehearsal", test_workspace_purpose: "demo" },
        "test-workspace demo without its purpose (NULL)" => { demo: false, payroll_environment: "migration_rehearsal", test_workspace_purpose: nil },
        "demo NULL" => { demo: nil, payroll_environment: "live", test_workspace_purpose: nil },
        "payroll_environment NULL" => { demo: true, payroll_environment: nil, test_workspace_purpose: nil },
        "every shape column NULL" => { demo: nil, payroll_environment: nil, test_workspace_purpose: nil }
      }.freeze
      SHAPE_A = { demo: true, payroll_environment: "live", test_workspace_purpose: nil, migration_rehearsal_status: nil }.freeze
      SHAPE_B = { demo: false, payroll_environment: "migration_rehearsal", test_workspace_purpose: "demo", migration_rehearsal_status: "ready" }.freeze
      # What DemoCompany::ConvertToFlag writes, under its owner-only switch.
      CONVERTED = SHAPE_A.merge(migration_rehearsal_created_by_id: nil, migration_rehearsal_created_at: nil,
        migration_rehearsal_completed_at: nil, migration_rehearsal_error: nil).freeze

      def initialize(connection, organization_id, company_id, results)
        @connection = connection
        @organization_id = organization_id
        @company_id = company_id
        @results = results
      end

      def run
        tag = SecureRandom.hex(4)
        attempt("organization insert demo = true", :accepted) { insert_organization(tag, demo: true) }
        attempt("organization insert demo = false", :refused) { insert_organization(tag, demo: false) }
        attempt("organization insert demo = NULL", :refused) { insert_organization(tag, demo: nil) }
        attempt("organization update demo = false", :refused) { update(:organizations, @organization_id, demo: false) }
        attempt("organization update demo = NULL", :refused) { update(:organizations, @organization_id, demo: nil) }

        attempt("company insert, converted demo shape", :accepted) { insert_company(tag, "a", SHAPE_A) }
        attempt("company insert, test-workspace demo shape", :accepted) { insert_company(tag, "b", SHAPE_B) }
        COMPANY_INVALID.each do |label, shape|
          attempt("company insert, #{label}", :refused) { insert_company(tag, "x", shape) }
          attempt("company update, #{label}", :refused) { update(:companies, @company_id, **shape) }
        end
        # DemoCompany::ConvertToFlag's conversion, row by row.
        attempt("company update, test-workspace demo shape to converted (ConvertToFlag)", :accepted) do
          converting = insert_company(tag, "c", SHAPE_B)
          @connection.select_value("SELECT set_config('app.demo_shape_migration_op', 'convert', true)")
          update(:companies, converting, **CONVERTED)
        end
        attempt("company update of a valid company that keeps its shape", :accepted) do
          update(:companies, @company_id, name: "Guard self-test #{tag}")
        end
      end

      private

      def attempt(label, expected)
        outcome = begin
          @connection.transaction(requires_new: true) do
            yield
            raise ActiveRecord::Rollback
          end
          :accepted
        rescue ActiveRecord::StatementInvalid => error
          error.message.include?("#{MESSAGE}:") ? :refused : "passed guard, then #{error.cause&.class&.name || error.class.name}"
        end
        ok = expected == :refused ? outcome == :refused : outcome != :refused
        @results << { case: label, expected: expected, outcome: outcome, ok: ok }
      end

      def insert_organization(tag, demo:)
        insert_copy(:organizations, @organization_id,
          name: "Guard self-test #{tag}", slug: "guard-self-test-#{tag}", demo: demo, primary_company_id: nil, portal_host_label: nil)
      end

      def insert_company(tag, suffix, shape)
        insert_copy(:companies, @company_id, **shape, name: "Guard self-test #{tag} #{suffix}", subdomain_slug: nil,
          ein: nil, test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "guard-self-test-#{tag}-#{suffix}" }.to_json)
      end

      # Copies a row with overrides, so every other NOT NULL column is valid.
      def insert_copy(table, id, **overrides)
        columns = @connection.columns(table).reject { |column| column.name == "id" || column.virtual? }
        select = columns.map do |column|
          next column.name unless overrides.key?(column.name.to_sym)

          "CAST(#{literal(overrides[column.name.to_sym])} AS #{column.sql_type}) AS #{column.name}"
        end
        @connection.select_value(<<~SQL)
          INSERT INTO public.#{table} (#{columns.map(&:name).join(', ')})
          SELECT #{select.join(', ')} FROM public.#{table} WHERE id = #{Integer(id)} RETURNING id
        SQL
      end

      def update(table, id, **values)
        set = values.map { |column, value| "#{column} = #{literal(value)}" }.join(", ")
        count = @connection.update("UPDATE public.#{table} SET #{set} WHERE id = #{Integer(id)}")
        # Not an outcome: a row this role can't see proves nothing, so stop.
        raise Refused, "the self-test updated no row in #{table} (is it visible to this role?)" unless count == 1
      end

      def literal(value) = value.nil? ? "NULL" : @connection.quote(value)
    end
  end
end
