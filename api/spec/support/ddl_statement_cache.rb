# frozen_string_literal: true

# Migration and schema specs run DDL inside or outside the example transaction,
# which changes table column layouts (attnums) and replaces PL/pgSQL trigger
# functions. Client-side statement clearing (`clear_cache!`) does not flush
# PostgreSQL's server-side PL/pgSQL cached plans, so subsequent examples that
# touch those tables or triggers can fail with
# ActiveRecord::PreparedStatementCacheExpired ("cached plan must not change
# result type"). Reset client caches, execute `DISCARD PLANS` whenever a
# connection is outside an open transaction, and refresh model schemas.
module DdlStatementCache
  SPEC_PATHS = %r{\A\./spec/(migrations|db)/}
  MODELS_TO_RESET = %w[PayrollFilingRecord PayrollFilingEvent ClientDocument].freeze

  class << self
    attr_accessor :dirty

    def reset!
      ActiveRecord::Base.connection_handler.connection_pool_list(:all).each do |pool|
        pool.connections.each do |conn|
          next unless conn.active?

          conn.clear_cache!
          conn.execute("DISCARD PLANS") if conn.open_transactions.zero?
        end
      end

      MODELS_TO_RESET.each do |name|
        model = name.safe_constantize
        model&.reset_column_information
      end
    end
  end
end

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
      DdlStatementCache.dirty = false
    end
  end
end
