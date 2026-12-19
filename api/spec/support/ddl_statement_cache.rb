# frozen_string_literal: true

# Migration and schema specs run DDL inside or outside the example transaction,
# which changes table column layouts (attnums) and replaces PL/pgSQL trigger
# functions. Client-side statement clearing (`clear_cache!`) does not flush
# PostgreSQL's server-side PL/pgSQL cached plans, so subsequent examples that
# touch those tables or triggers can fail with
# ActiveRecord::PreparedStatementCacheExpired ("cached plan must not change
# result type"). Reset client caches, execute `DISCARD PLANS` whenever a
# connection is outside an open transaction, and refresh model schemas.
#
# Only touch connections through the pool's own locked operations. Walking
# `pool.connections` and calling `active?` on each one raced the pool reaper
# thread: a socket closed mid-call segfaulted the pg extension
# (PG::UnableToSend: invalid socket, then SIGSEGV) and killed a CI worker.
# `flush!` reaps dead threads' connections, then takes every idle one out of
# the pool under the pool lock and disconnects it (they reconnect with no
# cached plans); the current thread's leased connection is the only live one
# left to clear.
module DdlStatementCache
  SPEC_PATHS = %r{\A\./spec/(migrations|db)/}
  MODELS_TO_RESET = %w[
    PayrollFilingRecord
    PayrollFilingEvent
    PayrollRunReceipt
    PortalNotificationDelivery
    ClientDocument
  ].freeze

  module MigrationTracker
    def exec_migration(...)
      DdlStatementCache.dirty = true
      super
    end

    def method_missing(method, ...)
      DdlStatementCache.dirty = true if execution_strategy.respond_to?(method)
      super
    end
  end

  class << self
    attr_accessor :dirty

    def reset!
      ActiveRecord::Base.connection_handler.connection_pool_list(:all).each do |pool|
        pool.flush!
        conn = pool.active_connection?
        next unless conn&.active?

        conn.clear_cache!
        conn.execute("DISCARD PLANS") if conn.open_transactions.zero?
      end

      MODELS_TO_RESET.each do |name|
        model = name.safe_constantize
        model&.reset_column_information
      end
    end
  end
end

ActiveRecord::Migration.prepend(DdlStatementCache::MigrationTracker) unless ActiveRecord::Migration < DdlStatementCache::MigrationTracker

RSpec.configure do |config|
  config.around do |example|
    if DdlStatementCache.dirty
      DdlStatementCache.dirty = false
      DdlStatementCache.reset!
    end

    example.run
  ensure
    if example.metadata[:ddl] || example.metadata[:file_path].to_s.match?(DdlStatementCache::SPEC_PATHS)
      DdlStatementCache.reset!
      DdlStatementCache.dirty = true
    end
  end
end
