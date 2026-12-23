# frozen_string_literal: true

# Tax Client Portal: tell a client their invitation link was replaced.
#
# When staff send a newer invitation (a resend, or a bulk invite replacing an
# expired one), the old link's token digest is overwritten or cleared, so the
# old link used to read as "expired, used or cancelled". The digest it had is
# now kept in replaced_invite_token_digest, so the invite page can say
# "replaced by a newer invitation; use the newest email" instead.
#
# One nullable column on an existing RLS-protected table (no new policy):
# its format check is added NOT VALID and validated separately, and the
# lookup index is built concurrently, each step with a 5 second lock
# timeout. down drops them; the column only ever holds a hint.
class AddReplacedInviteTokenDigestToTaxClientAccountLinks < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  LINKS = :tax_client_account_links
  COLUMN = :replaced_invite_token_digest
  CHECK = "tax_client_account_links_replaced_invite_token_digest_check"
  INDEX = "idx_tax_client_account_links_replaced_invite_token_digest"

  def up
    in_tax_scope("Keep replaced Tax portal invite digests (migration up)") do
      locked_step { add_column LINKS, COLUMN, :string unless column_exists?(LINKS, COLUMN) }
      locked_step do
        unless check_exists?(CHECK)
          add_check_constraint LINKS, "#{COLUMN} IS NULL OR #{COLUMN}::text ~ '^[0-9a-f]{64}$'::text", name: CHECK, validate: false
        end
      end
      locked_step { validate_check_constraint LINKS, name: CHECK unless validated?(CHECK) }
      drop_invalid_index(INDEX)
      add_index LINKS, COLUMN, where: "#{COLUMN} IS NOT NULL", name: INDEX, algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
    in_tax_scope("Drop replaced Tax portal invite digests (migration down)") do
      remove_index LINKS, name: INDEX, algorithm: :concurrently, if_exists: true
      locked_step do
        remove_check_constraint LINKS, name: CHECK if check_exists?(CHECK)
        remove_column LINKS, COLUMN if column_exists?(LINKS, COLUMN)
      end
    end
  end

  private

  # DDL reads no rows, so row security is off for each step.
  def locked_step
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      yield
    end
  end

  # With the RLS context guard on, every statement on a Tax table (DDL
  # included) runs in an audited Tax system scope.
  def in_tax_scope(reason, &)
    return yield unless RlsContextGuard.enabled?

    TenantScope.as_tax_system(reason: reason, actor: self.class.name, action: "migration_#{version}", &)
  end

  # An interrupted concurrent build leaves an invalid index; drop it so the rerun builds it again.
  def drop_invalid_index(name)
    invalid = connection.select_value(<<~SQL.squish)
      SELECT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relname = #{connection.quote(name)} AND NOT i.indisvalid)
    SQL
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{connection.quote_table_name(name)}" if invalid
  end

  def check_exists?(name)
    !connection.select_value(<<~SQL.squish).nil?
      SELECT 1 FROM pg_constraint WHERE conrelid = '#{LINKS}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end

  def validated?(name)
    connection.select_value(<<~SQL.squish) == true
      SELECT convalidated FROM pg_constraint WHERE conrelid = '#{LINKS}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end
end
