# frozen_string_literal: true

# Books step 1, part C. Client QuickBooks settings are kept (never deleted),
# journal numbers and export batches are append-only, and export batch entry
# rows keep their original download facts forever while letting staff record
# whether QuickBooks imported or refused each entry.
module BooksExportGuards
  SETTINGS_TABLE = "books_export_settings"
  JOURNAL_NUMBERS_TABLE = "books_journal_numbers"
  BATCHES_TABLE = "books_export_batches"
  BATCH_ENTRIES_TABLE = "books_export_batch_entries"

  SETTINGS_FUNCTION = "protect_books_export_settings"
  JOURNAL_NUMBERS_FUNCTION = "protect_books_journal_numbers"
  BATCHES_FUNCTION = "protect_books_export_batches"
  BATCH_ENTRIES_FUNCTION = "protect_books_export_batch_entries"
  BATCH_ENTRIES_UPDATE_FUNCTION = "protect_books_export_batch_entries_update"

  FUNCTION_NAMES = [
    SETTINGS_FUNCTION,
    JOURNAL_NUMBERS_FUNCTION,
    BATCHES_FUNCTION,
    BATCH_ENTRIES_FUNCTION,
    BATCH_ENTRIES_UPDATE_FUNCTION
  ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{SETTINGS_FUNCTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        RAISE EXCEPTION 'books_export_setting_kept: client export settings are kept'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS books_export_settings_kept ON #{SETTINGS_TABLE};
      CREATE TRIGGER books_export_settings_kept
        BEFORE DELETE ON #{SETTINGS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{SETTINGS_FUNCTION}();

      DROP TRIGGER IF EXISTS books_export_settings_no_truncate ON #{SETTINGS_TABLE};
      CREATE TRIGGER books_export_settings_no_truncate
        BEFORE TRUNCATE ON #{SETTINGS_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{SETTINGS_FUNCTION}();

      CREATE OR REPLACE FUNCTION #{JOURNAL_NUMBERS_FUNCTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        RAISE EXCEPTION 'books_journal_number_kept: journal numbers are never changed or removed'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS books_journal_numbers_append_only ON #{JOURNAL_NUMBERS_TABLE};
      CREATE TRIGGER books_journal_numbers_append_only
        BEFORE UPDATE OR DELETE ON #{JOURNAL_NUMBERS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{JOURNAL_NUMBERS_FUNCTION}();

      DROP TRIGGER IF EXISTS books_journal_numbers_no_truncate ON #{JOURNAL_NUMBERS_TABLE};
      CREATE TRIGGER books_journal_numbers_no_truncate
        BEFORE TRUNCATE ON #{JOURNAL_NUMBERS_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{JOURNAL_NUMBERS_FUNCTION}();

      CREATE OR REPLACE FUNCTION #{BATCHES_FUNCTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        RAISE EXCEPTION 'books_export_batch_kept: export download records are never changed or removed'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS books_export_batches_append_only ON #{BATCHES_TABLE};
      CREATE TRIGGER books_export_batches_append_only
        BEFORE UPDATE OR DELETE ON #{BATCHES_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{BATCHES_FUNCTION}();

      DROP TRIGGER IF EXISTS books_export_batches_no_truncate ON #{BATCHES_TABLE};
      CREATE TRIGGER books_export_batches_no_truncate
        BEFORE TRUNCATE ON #{BATCHES_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{BATCHES_FUNCTION}();

      CREATE OR REPLACE FUNCTION #{BATCH_ENTRIES_FUNCTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        RAISE EXCEPTION 'books_export_batch_entry_kept: export download entries are never removed'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS books_export_batch_entries_kept ON #{BATCH_ENTRIES_TABLE};
      CREATE TRIGGER books_export_batch_entries_kept
        BEFORE DELETE ON #{BATCH_ENTRIES_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{BATCH_ENTRIES_FUNCTION}();

      DROP TRIGGER IF EXISTS books_export_batch_entries_no_truncate ON #{BATCH_ENTRIES_TABLE};
      CREATE TRIGGER books_export_batch_entries_no_truncate
        BEFORE TRUNCATE ON #{BATCH_ENTRIES_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{BATCH_ENTRIES_FUNCTION}();

      CREATE OR REPLACE FUNCTION #{BATCH_ENTRIES_UPDATE_FUNCTION}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.id IS DISTINCT FROM OLD.id
          OR NEW.company_id IS DISTINCT FROM OLD.company_id
          OR NEW.export_batch_id IS DISTINCT FROM OLD.export_batch_id
          OR NEW.signed_entry_id IS DISTINCT FROM OLD.signed_entry_id
          OR NEW.journal_number IS DISTINCT FROM OLD.journal_number
          OR NEW.part_index IS DISTINCT FROM OLD.part_index
          OR NEW.row_count IS DISTINCT FROM OLD.row_count
          OR NEW.debit_cents IS DISTINCT FROM OLD.debit_cents
          OR NEW.credit_cents IS DISTINCT FROM OLD.credit_cents
          OR NEW.re_export IS DISTINCT FROM OLD.re_export
          OR NEW.re_export_reason IS DISTINCT FROM OLD.re_export_reason
          OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
          RAISE EXCEPTION 'books_export_batch_entry_kept: only the QuickBooks import status and note may change'
            USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.import_status = 'not_sent' THEN
          RAISE EXCEPTION 'books_export_batch_entry_status_transition: not_sent is final'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.import_status = 'not_sent'
          AND OLD.import_status <> 'downloaded'
          AND COALESCE(current_setting('app.books_export_abort_unsent', true), '') <> 'true' THEN
          RAISE EXCEPTION 'books_export_batch_entry_status_transition: only a downloaded row can be marked not_sent'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.import_status = 'never_arrived' AND OLD.import_status <> 'downloaded' THEN
          RAISE EXCEPTION 'books_export_batch_entry_status_transition: only a downloaded row can be marked never_arrived'
            USING ERRCODE = 'check_violation';
        END IF;
        IF OLD.import_status = 'never_arrived'
          AND NEW.import_status NOT IN ('imported', 'refused', 'not_sent') THEN
          RAISE EXCEPTION 'books_export_batch_entry_status_transition: a never_arrived row can only be corrected to imported or refused'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS books_export_batch_entries_update_guard ON #{BATCH_ENTRIES_TABLE};
      CREATE TRIGGER books_export_batch_entries_update_guard
        BEFORE UPDATE ON #{BATCH_ENTRIES_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{BATCH_ENTRIES_UPDATE_FUNCTION}();
    SQL
  end
end
