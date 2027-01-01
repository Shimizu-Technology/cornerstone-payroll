# frozen_string_literal: true

# Books step 1, part B1. An account is never deleted: retire it instead, so
# a signed entry or saved answer that names it always finds it. A saved
# account choice is never changed or removed: a new one replaces it and the
# old one stays as history.
module BooksAccountGuards
  ACCOUNTS_TABLE = "books_accounts"
  CHOICES_TABLE = "books_account_choices"
  ACCOUNT_FUNCTION_NAME = "protect_books_accounts"
  CHOICE_FUNCTION_NAME = "protect_books_account_choices"
  FUNCTION_NAMES = [ ACCOUNT_FUNCTION_NAME, CHOICE_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{ACCOUNT_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        RAISE EXCEPTION 'books_account_kept: accounts are kept; retire the account instead'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS books_accounts_kept ON #{ACCOUNTS_TABLE};
      CREATE TRIGGER books_accounts_kept
        BEFORE DELETE ON #{ACCOUNTS_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{ACCOUNT_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS books_accounts_no_truncate ON #{ACCOUNTS_TABLE};
      CREATE TRIGGER books_accounts_no_truncate
        BEFORE TRUNCATE ON #{ACCOUNTS_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{ACCOUNT_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{CHOICE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        RAISE EXCEPTION 'books_account_choice_kept: saved account choices are history; save a new one instead'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS books_account_choices_append_only ON #{CHOICES_TABLE};
      CREATE TRIGGER books_account_choices_append_only
        BEFORE UPDATE OR DELETE ON #{CHOICES_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{CHOICE_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS books_account_choices_no_truncate ON #{CHOICES_TABLE};
      CREATE TRIGGER books_account_choices_no_truncate
        BEFORE TRUNCATE ON #{CHOICES_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{CHOICE_FUNCTION_NAME}();
    SQL
  end
end
