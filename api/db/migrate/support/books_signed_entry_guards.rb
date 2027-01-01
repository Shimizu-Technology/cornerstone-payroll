# frozen_string_literal: true

require "pg"

# Books step 1, part B1. A signed entry is a copy a person approved: it is
# never changed, deleted or truncated. Undoing one adds a "withdrawn" event.
# One event closes a signed entry for good, so an entry recorded as exported
# can never be withdrawn. A new copy of the same entry needs the one before it
# to be withdrawn (the unique revision index settles two people at once).
module BooksSignedEntryGuards
  ENTRIES_TABLE = "books_signed_entries"
  EVENTS_TABLE = "books_signed_entry_events"
  ENTRY_FUNCTION_NAME = "protect_books_signed_entries"
  EVENT_FUNCTION_NAME = "protect_books_signed_entry_events"
  FUNCTION_NAMES = [ ENTRY_FUNCTION_NAME, EVENT_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{ENTRY_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP <> 'INSERT' THEN
          RAISE EXCEPTION 'books_signed_entry_kept: a signed entry is never changed or removed; withdraw it instead'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM #{target}.pay_periods WHERE id = NEW.pay_period_id AND company_id = NEW.company_id) THEN
          RAISE EXCEPTION 'books_signed_entry_payroll: a signed entry belongs to one of the company''s own payrolls'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.revision > 1 AND NOT EXISTS (
          SELECT 1 FROM #{target}.#{ENTRIES_TABLE} AS earlier
          JOIN #{target}.#{EVENTS_TABLE} AS event ON event.signed_entry_id = earlier.id AND event.event_type = 'withdrawn'
          WHERE earlier.company_id = NEW.company_id AND earlier.pay_period_id = NEW.pay_period_id
            AND earlier.kind = NEW.kind AND earlier.source_id = NEW.source_id AND earlier.revision = NEW.revision - 1
        ) THEN
          RAISE EXCEPTION 'books_signed_entry_open: withdraw the signed entry before signing a new one'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS books_signed_entries_guard ON #{ENTRIES_TABLE};
      CREATE TRIGGER books_signed_entries_guard
        BEFORE INSERT OR UPDATE OR DELETE ON #{ENTRIES_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{ENTRY_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS books_signed_entries_no_truncate ON #{ENTRIES_TABLE};
      CREATE TRIGGER books_signed_entries_no_truncate
        BEFORE TRUNCATE ON #{ENTRIES_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{ENTRY_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{EVENT_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        RAISE EXCEPTION 'books_signed_entry_event_kept: what happened to a signed entry is never changed or removed'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS books_signed_entry_events_append_only ON #{EVENTS_TABLE};
      CREATE TRIGGER books_signed_entry_events_append_only
        BEFORE UPDATE OR DELETE ON #{EVENTS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{EVENT_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS books_signed_entry_events_no_truncate ON #{EVENTS_TABLE};
      CREATE TRIGGER books_signed_entry_events_no_truncate
        BEFORE TRUNCATE ON #{EVENTS_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{EVENT_FUNCTION_NAME}();
    SQL
  end
end
