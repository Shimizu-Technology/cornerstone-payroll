# frozen_string_literal: true

require "zlib"

# Serializes "Save and send" requests that carry the same page key, so a
# second click waits for the first and then finds its invoice. A session
# advisory lock outlives the separate save, issue and email transactions, so
# an issue that fails can't roll back the saved draft.
class InvoiceSaveAndSendLock
  class Busy < StandardError; end

  NAMESPACE = 714_293
  WAIT_SECONDS = 20

  def self.with(key, wait: WAIT_SECONDS)
    connection = ActiveRecord::Base.connection
    lock_key = Zlib.crc32(key.to_s) - (2**31)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
    until try_lock(connection, lock_key)
      raise Busy if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.1
    end

    begin
      yield
    ensure
      connection.exec_query("SELECT pg_advisory_unlock($1, $2)", "InvoiceSaveAndSendLock unlock", binds(lock_key))
    end
  end

  def self.try_lock(connection, lock_key)
    value = connection.exec_query("SELECT pg_try_advisory_lock($1, $2)", "InvoiceSaveAndSendLock", binds(lock_key)).rows.first.first
    ActiveModel::Type::Boolean.new.cast(value)
  end

  def self.binds(lock_key)
    [ NAMESPACE, lock_key ].map.with_index do |value, index|
      ActiveRecord::Relation::QueryAttribute.new("lock_key_#{index}", value, ActiveRecord::Type::Integer.new)
    end
  end
  private_class_method :try_lock, :binds
end
