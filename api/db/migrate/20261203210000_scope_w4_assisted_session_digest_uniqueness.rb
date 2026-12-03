# frozen_string_literal: true

require_relative "support/w4_concurrent_indexes"

# Issue #754: allow promoted live companies to retain exact terminal
# employee_w4_assisted_sessions digests alongside the sealed rehearsal row,
# while preserving global uniqueness for all live/open grants and active
# sessions and per-company uniqueness for all historical sessions.
class ScopeW4AssistedSessionDigestUniqueness < ActiveRecord::Migration[8.1]
  include W4ConcurrentIndexes

  disable_ddl_transaction!

  TABLE = :employee_w4_assisted_sessions

  def up
    install_w4_index(TABLE, :idx_w4_assisted_sessions_company_launch_grant, %i[company_id launch_grant_digest])
    install_w4_index(TABLE, :idx_w4_assisted_sessions_company_session_token, %i[company_id session_token_digest],
      where: "session_token_digest IS NOT NULL")
    install_w4_index(TABLE, :idx_w4_assisted_sessions_open_launch_grant, :launch_grant_digest,
      where: "status IN ('pending_handoff', 'active')")
    install_w4_index(TABLE, :idx_w4_assisted_sessions_open_session_token, :session_token_digest,
      where: "session_token_digest IS NOT NULL AND status = 'active'")

    remove_index TABLE, name: :index_employee_w4_assisted_sessions_on_launch_grant_digest,
      if_exists: true, algorithm: :concurrently
    remove_index TABLE, name: :index_employee_w4_assisted_sessions_on_session_token_digest,
      if_exists: true, algorithm: :concurrently
  end

  def down
    has_cross_company_duplicates = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM #{TABLE} GROUP BY launch_grant_digest HAVING COUNT(*) > 1
      ) OR EXISTS (
        SELECT 1 FROM #{TABLE} WHERE session_token_digest IS NOT NULL GROUP BY session_token_digest HAVING COUNT(*) > 1
      )
    SQL
    if has_cross_company_duplicates
      raise ActiveRecord::IrreversibleMigration,
        "Promoted assisted W-4 sessions share terminal digests across companies; roll forward instead."
    end

    install_w4_index(TABLE, :index_employee_w4_assisted_sessions_on_launch_grant_digest, :launch_grant_digest)
    install_w4_index(TABLE, :index_employee_w4_assisted_sessions_on_session_token_digest, :session_token_digest,
      where: "session_token_digest IS NOT NULL")

    %i[
      idx_w4_assisted_sessions_open_session_token
      idx_w4_assisted_sessions_open_launch_grant
      idx_w4_assisted_sessions_company_session_token
      idx_w4_assisted_sessions_company_launch_grant
    ].each do |name|
      remove_index TABLE, name: name, if_exists: true, algorithm: :concurrently
    end
  end
end
