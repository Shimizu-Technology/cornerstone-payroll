# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_document_request_guards"

# Tax staff ask a client for a named document, and the client's portal shows
# what is still needed and when everything is in (p2.56).
#
# - tax_document_requests: one row per thing asked for on a return, with who
#   asked and when, an optional note and "needed by" date, and whether it is
#   needed, received (which file, or on paper) or cancelled. ask_round goes
#   up when staff ask again for something already in, or ask differently for
#   one still needed, so an upload that started before they did can't answer
#   the new ask. One isolated Tax table with row level security
#   enabled and forced here (28 Tax tables become 29).
# - The portal may read its own client's requests on a published return, and
#   only turn a needed one into received with its own upload
#   (TaxDocumentRequestGuards); a view-only link can only read.
# - tax_return_documents takes two more document types, 1099-INT and 1099-DIV,
#   and gains the (id, tax_return_id, organization_id) key a request's file
#   foreign key points at.
# - tax_returns gains stage_changed_at, when the return last moved to another
#   stage (empty until it does), so the portal can tell documents that came in
#   before staff moved it back to "documents needed" from those sent since.
# - tax_client_account_links takes a third email choice, action_needed: only
#   email me when I need to do something or my return is ready.
#
# Nothing is required on a migrated row: the old Tax app has no named
# requests, and its document types and email choices stay valid. The widened
# checks are added NOT VALID, then validated. It all runs in one transaction
# with a 5 second lock timeout; these tables are small.
#
# down removes the table and what was asked in it, and turns the new values
# into the nearest older ones (1099, email).
class CreateTaxDocumentRequests < ActiveRecord::Migration[8.1]
  TABLE = TaxDocumentRequestGuards::TABLE
  DOCUMENTS = "tax_return_documents"
  LINKS = "tax_client_account_links"
  FILE_KEY_INDEX = "idx_tax_return_documents_return_tenant_key"
  DOCUMENT_CHECK = "tax_return_documents_category_check"
  PREFERENCE_CHECK = "tax_client_account_links_notification_preference_check"
  OLD_CATEGORIES = %w[w2 1099 id prior_return draft_return final_return tax_notice organizer supporting_statement other].freeze
  NEW_CATEGORIES = %w[
    w2 1099 1099_int 1099_div id prior_return draft_return final_return tax_notice organizer supporting_statement other
  ].freeze
  # A client never supplies the firm's own drafts and finished returns.
  ASKABLE_CATEGORIES = (NEW_CATEGORIES - %w[draft_return final_return]).freeze
  OLD_PREFERENCES = %w[email none].freeze
  NEW_PREFERENCES = %w[email action_needed none].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    replace_check(DOCUMENTS, DOCUMENT_CHECK, "category", NEW_CATEGORIES)
    replace_check(LINKS, PREFERENCE_CHECK, "notification_preference", NEW_PREFERENCES)
    add_index DOCUMENTS, %i[id tax_return_id organization_id], unique: true, name: FILE_KEY_INDEX
    add_column :tax_returns, :stage_changed_at, :timestamptz

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.bigint :tax_return_id, null: false
      t.string :label, null: false
      t.string :category, null: false, default: "other"
      t.string :note
      t.date :needed_by
      t.string :status, null: false, default: "needed"
      t.integer :ask_round, null: false, default: 1
      t.timestamptz :asked_at, null: false
      t.bigint :asked_by_id
      t.string :ask_again_reason
      t.timestamptz :received_at
      t.string :received_via
      t.bigint :received_by_id
      t.bigint :tax_return_document_id
      t.string :file_problem
      t.timestamptz :cancelled_at
      t.bigint :cancelled_by_id
      t.timestamps null: false

      t.check_constraint "char_length(btrim(label)) BETWEEN 1 AND 120", name: "#{TABLE}_label_check"
      t.check_constraint "category IN (#{quoted(ASKABLE_CATEGORIES)})", name: "#{TABLE}_category_check"
      t.check_constraint "note IS NULL OR char_length(note) <= 500", name: "#{TABLE}_note_check"
      t.check_constraint "ask_again_reason IS NULL OR char_length(ask_again_reason) <= 300", name: "#{TABLE}_ask_again_reason_check"
      t.check_constraint "status IN ('needed', 'received', 'cancelled')", name: "#{TABLE}_status_check"
      t.check_constraint "ask_round BETWEEN 1 AND 1000", name: "#{TABLE}_ask_round_check"
      t.check_constraint "(status = 'received') = (received_at IS NOT NULL) AND (received_at IS NULL) = (received_via IS NULL)",
        name: "#{TABLE}_received_check"
      # A file from the client or one staff chose, or paper with no file.
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_received_via_check"
        CASE WHEN received_via IS NULL THEN tax_return_document_id IS NULL AND received_by_id IS NULL
          WHEN received_via = 'portal' THEN tax_return_document_id IS NOT NULL AND received_by_id IS NULL
          WHEN received_via = 'staff_file' THEN tax_return_document_id IS NOT NULL
          WHEN received_via = 'paper' THEN tax_return_document_id IS NULL
          ELSE false END
      SQL
      # Why the last file didn't count: the virus check refused it. On a
      # cancelled one, that is why it was closed: the same name was already
      # being asked for again.
      t.check_constraint "file_problem IS NULL OR (file_problem IN ('infected', 'error') AND status <> 'received')",
        name: "#{TABLE}_file_problem_check"
      t.check_constraint "(status = 'cancelled') = (cancelled_at IS NOT NULL) AND (cancelled_by_id IS NULL OR cancelled_at IS NOT NULL)",
        name: "#{TABLE}_cancelled_check"
    end
    add_index TABLE, %i[id organization_id], unique: true, name: "idx_#{TABLE}_tenant_key"
    add_index TABLE, %i[organization_id tax_return_id id], name: "idx_#{TABLE}_org_return"
    add_index TABLE, %i[tax_client_id organization_id], name: "idx_#{TABLE}_client"
    add_index TABLE, %i[tax_return_id tax_client_id organization_id], name: "idx_#{TABLE}_return_client"
    add_index TABLE, "tax_return_id, lower(btrim(label))", unique: true, where: "status = 'needed'", name: "idx_#{TABLE}_one_open_label"
    add_index TABLE, %i[tax_return_document_id tax_return_id organization_id], where: "tax_return_document_id IS NOT NULL",
      name: "idx_#{TABLE}_document"
    %i[asked_by_id received_by_id cancelled_by_id].each do |column|
      add_index TABLE, [ column, :organization_id ], where: "#{column} IS NOT NULL", name: "idx_#{TABLE}_#{column.to_s.delete_suffix('_id')}"
      add_tenant_foreign_key :users, column
    end
    add_tenant_foreign_key :tax_clients, :tax_client_id
    add_tenant_foreign_key :tax_returns, :tax_return_id
    add_foreign_key TABLE, :tax_returns, column: %i[tax_return_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{TABLE}_tax_return_client_tenant", on_delete: :restrict
    add_foreign_key TABLE, DOCUMENTS, column: %i[tax_return_document_id tax_return_id organization_id],
      primary_key: %i[id tax_return_id organization_id], name: "fk_#{TABLE}_document_return_tenant", on_delete: :restrict

    RlsDatabase.install_tax_policy!(connection, TABLE)
    execute TaxDocumentRequestGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxDocumentRequestGuards.drop_sql(current_schema)
    drop_table TABLE
    remove_column :tax_returns, :stage_changed_at
    remove_index DOCUMENTS, name: FILE_KEY_INDEX
    remove_check_constraint DOCUMENTS, name: DOCUMENT_CHECK
    remove_check_constraint LINKS, name: PREFERENCE_CHECK
    tax_system do
      execute "UPDATE #{DOCUMENTS} SET category = '1099' WHERE category IN ('1099_int', '1099_div')"
      execute "UPDATE #{LINKS} SET notification_preference = 'email' WHERE notification_preference = 'action_needed'"
    end
    add_values_check(DOCUMENTS, DOCUMENT_CHECK, "category", OLD_CATEGORIES)
    add_values_check(LINKS, PREFERENCE_CHECK, "notification_preference", OLD_PREFERENCES)
  end

  private

  def replace_check(table, name, column, values)
    remove_check_constraint table, name: name
    add_values_check(table, name, column, values)
  end

  def add_values_check(table, name, column, values)
    add_check_constraint table, "#{column} IN (#{quoted(values)})", name: name, validate: false
    validate_check_constraint table, name: name
  end

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def current_schema
    select_value("SELECT current_schema()")
  end

  def add_tenant_foreign_key(parent, column)
    add_foreign_key TABLE, parent, column: [ column, :organization_id ], primary_key: %i[id organization_id],
      name: "fk_#{TABLE}_#{column.to_s.delete_suffix('_id')}_tenant", on_delete: :restrict
  end

  # The Tax tables force row level security, so changing rows needs the Tax
  # system scope, set here for this transaction only.
  def tax_system
    execute "SET LOCAL row_security = on"
    execute "SELECT set_config('app.rls_mode', 'tax_system', true), set_config('app.tax_scope', 'system', true)"
    yield
  ensure
    execute "SELECT set_config('app.rls_mode', '', true), set_config('app.tax_scope', '', true)"
  end
end
