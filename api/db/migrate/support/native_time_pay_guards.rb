# frozen_string_literal: true

require "pg"

module NativeTimePayGuards
  DEMO_ONLY_TRIGGER = "native_time_pay_authorizations_demo_only"
  OPERATING_COMPANY_TRIGGER = "native_time_pay_authorizations_operating_company"
  AUTHORIZATION_INSERT_FUNCTION_NAME = "guard_native_time_pay_authorization_insert"

  def self.authorization_insert_function_attributes(canonical_schema = "public")
    {
      security_definer: false,
      config: [ "search_path=pg_catalog, #{canonical_schema}" ].freeze
    }.freeze
  end

  def self.schema_sql(allow_real_companies: false, schema: "public")
    <<~SQL
      CREATE OR REPLACE FUNCTION prevent_native_time_pay_application_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Payroll time applications are append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      CREATE OR REPLACE FUNCTION guard_native_time_pay_authorization_change() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'UPDATE' THEN
          IF OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL
            AND (NEW.id, NEW.company_id, NEW.starts_on, NEW.ends_on, NEW.reason, NEW.authorized_by_id,
              NEW.authorized_at, NEW.created_at)
              IS NOT DISTINCT FROM (OLD.id, OLD.company_id, OLD.starts_on, OLD.ends_on, OLD.reason,
              OLD.authorized_by_id, OLD.authorized_at, OLD.created_at) THEN
            RETURN NEW;
          END IF;
        END IF;
        RAISE EXCEPTION 'Payroll time pay authorizations are kept as evidence. Revoke one instead of changing or deleting it'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      CREATE OR REPLACE FUNCTION guard_native_clock_payroll_time_allocation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        -- The referenced day counts too: a native clock day needs both native labels
        -- and an applied Payroll time item, so a raw write cannot relabel it.
        IF NEW.ledger_key = 'native_clock' OR NEW.source = 'native_clock' OR EXISTS (
          SELECT 1 FROM daily_time_records referenced_day
          WHERE referenced_day.id = NEW.daily_time_record_id AND referenced_day.ledger_key = 'native_clock'
        ) THEN
          IF NOT EXISTS (
            SELECT 1 FROM payroll_items item
            JOIN daily_time_records native_day ON native_day.id = NEW.daily_time_record_id
            WHERE item.id = NEW.payroll_item_id
              AND NEW.ledger_key = 'native_clock' AND NEW.source = 'native_clock'
              AND item.company_id = NEW.company_id AND item.employee_id = NEW.employee_id
              AND item.hours_source_key = 'payroll_time' AND item.timekeeping_source = 'native_time'
              AND native_day.company_id = NEW.company_id
              AND native_day.ledger_key = 'native_clock' AND native_day.employee_id = NEW.employee_id AND native_day.work_date = NEW.work_date
          ) THEN
            RAISE EXCEPTION 'Native clock time can be paid only through applied Payroll time'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE FUNCTION guard_payroll_item_keeps_native_payroll_time() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF OLD.hours_source_key = 'payroll_time' AND OLD.timekeeping_source = 'native_time'
          AND (NEW.hours_source_key IS DISTINCT FROM 'payroll_time' OR NEW.timekeeping_source IS DISTINCT FROM 'native_time')
          AND EXISTS (
            SELECT 1 FROM payroll_time_allocations allocation
            WHERE allocation.payroll_item_id = OLD.id AND allocation.ledger_key = 'native_clock'
          ) THEN
          RAISE EXCEPTION 'Payroll time hours cannot change source while native time allocations still back them'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_time_allocations_native_clock_guard ON payroll_time_allocations;
      CREATE TRIGGER payroll_time_allocations_native_clock_guard
        BEFORE INSERT OR UPDATE ON payroll_time_allocations
        FOR EACH ROW EXECUTE FUNCTION guard_native_clock_payroll_time_allocation();

      DROP TRIGGER IF EXISTS payroll_items_keep_native_payroll_time ON payroll_items;
      CREATE TRIGGER payroll_items_keep_native_payroll_time
        BEFORE UPDATE OF hours_source_key, timekeeping_source ON payroll_items
        FOR EACH ROW EXECUTE FUNCTION guard_payroll_item_keeps_native_payroll_time();

      DROP TRIGGER IF EXISTS native_time_pay_applications_append_only ON native_time_pay_applications;
      CREATE TRIGGER native_time_pay_applications_append_only
        BEFORE UPDATE OR DELETE ON native_time_pay_applications
        FOR EACH ROW EXECUTE FUNCTION prevent_native_time_pay_application_mutation();

      DROP TRIGGER IF EXISTS native_time_pay_applications_no_truncate ON native_time_pay_applications;
      CREATE TRIGGER native_time_pay_applications_no_truncate
        BEFORE TRUNCATE ON native_time_pay_applications
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_native_time_pay_application_mutation();

      DROP TRIGGER IF EXISTS native_time_pay_authorizations_revoke_only ON native_time_pay_authorizations;
      CREATE TRIGGER native_time_pay_authorizations_revoke_only
        BEFORE UPDATE OR DELETE ON native_time_pay_authorizations
        FOR EACH ROW EXECUTE FUNCTION guard_native_time_pay_authorization_change();

      DROP TRIGGER IF EXISTS native_time_pay_authorizations_no_truncate ON native_time_pay_authorizations;
      CREATE TRIGGER native_time_pay_authorizations_no_truncate
        BEFORE TRUNCATE ON native_time_pay_authorizations
        FOR EACH STATEMENT EXECUTE FUNCTION guard_native_time_pay_authorization_change();

      #{authorization_insert_guard_sql(allow_real_companies: allow_real_companies, schema: schema)}
    SQL
  end

  def self.authorization_insert_guard_sql(allow_real_companies:, schema: "public")
    quoted_schema = PG::Connection.quote_ident(schema)
    if allow_real_companies
      <<~SQL
        CREATE OR REPLACE FUNCTION #{AUTHORIZATION_INSERT_FUNCTION_NAME}() RETURNS trigger
        LANGUAGE plpgsql
        SET search_path = pg_catalog, #{quoted_schema}
        AS $$
        BEGIN
          -- Active, unarchived live companies (real or Track B demo) and legacy demo
          -- companies qualify; practice copies (non-demo migration_rehearsal / sourced
          -- copies), archived companies, and inactive companies are refused at the
          -- database layer.
          IF NOT EXISTS (
            SELECT 1 FROM #{quoted_schema}.companies
            WHERE id = NEW.company_id
              AND active = TRUE
              AND test_workspace_archived_at IS NULL
              AND (
                (payroll_environment = 'live' AND test_workspace_purpose IS NULL AND migration_source_company_id IS NULL)
                OR (payroll_environment = 'migration_rehearsal' AND test_workspace_purpose = 'demo' AND migration_source_company_id IS NULL)
              )
          ) THEN
            RAISE EXCEPTION 'Payroll time can be authorized only for an active operating company'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN NEW;
        END;
        $$;

        DROP TRIGGER IF EXISTS #{DEMO_ONLY_TRIGGER} ON native_time_pay_authorizations;
        DROP TRIGGER IF EXISTS #{OPERATING_COMPANY_TRIGGER} ON native_time_pay_authorizations;
        CREATE TRIGGER #{OPERATING_COMPANY_TRIGGER}
          BEFORE INSERT ON native_time_pay_authorizations
          FOR EACH ROW EXECUTE FUNCTION guard_native_time_pay_authorization_insert();
      SQL
    else
      <<~SQL
        CREATE OR REPLACE FUNCTION guard_native_time_pay_authorization_insert() RETURNS trigger
        LANGUAGE plpgsql AS $$
        BEGIN
          -- Same predicate as Company::DEMO_SQL, so a legacy demo company qualifies.
          IF NOT EXISTS (
            SELECT 1 FROM #{quoted_schema}.companies
            WHERE id = NEW.company_id
              AND (demo = TRUE OR (payroll_environment = 'migration_rehearsal' AND test_workspace_purpose = 'demo'))
          ) THEN
            RAISE EXCEPTION 'Payroll time can be authorized only for a demo company during Phase 2'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN NEW;
        END;
        $$;

        DROP TRIGGER IF EXISTS #{OPERATING_COMPANY_TRIGGER} ON native_time_pay_authorizations;
        DROP TRIGGER IF EXISTS #{DEMO_ONLY_TRIGGER} ON native_time_pay_authorizations;
        CREATE TRIGGER #{DEMO_ONLY_TRIGGER}
          BEFORE INSERT ON native_time_pay_authorizations
          FOR EACH ROW EXECUTE FUNCTION guard_native_time_pay_authorization_insert();
      SQL
    end
  end
end
