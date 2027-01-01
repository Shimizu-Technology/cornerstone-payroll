# frozen_string_literal: true

require "rails_helper"

RSpec.describe InvoiceSendSchedule do
  self.use_transactional_tests = false

  it "prevents stale recovery while another database session sends an invoice" do
    lock_id = 987_654_321
    acquired = Queue.new
    release = Queue.new
    sender = Thread.new do
      described_class.with_active_send_lock(lock_id) do
        acquired << true
        release.pop
      end
    end

    acquired.pop
    expect(described_class.transaction { described_class.recovery_lock_available?(lock_id) }).to be(false)

    release << true
    sender.join
    expect(described_class.transaction { described_class.recovery_lock_available?(lock_id) }).to be(true)
  ensure
    release << true if sender&.alive?
    sender&.join
  end

  # On its own connection (DedicatedAdvisoryLock), so a pooler can't strand it
  # and a sender that dies frees it at once.
  it "holds the send lock on a dedicated connection that a dead sender releases" do
    lock_id = 987_654_322
    acquired = Queue.new
    release = Queue.new
    sender = Thread.new do
      described_class.with_active_send_lock(lock_id) do
        acquired << true
        release.pop
      end
    end

    acquired.pop
    # Advisory locks belong to a database. Other RSpec shards use the same
    # application name and can hold the same lock ID in their own databases.
    lock_key = described_class.send(:send_lock_key, lock_id)
    holder_pid = ApplicationRecord.connection.select_value(<<~SQL.squish)
      SELECT a.pid FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
      WHERE l.locktype = 'advisory' AND l.granted AND a.datname = current_database()
        AND a.application_name = '#{DedicatedAdvisoryLock::APPLICATION_NAME}'
        AND l.objsubid = 1 AND ((l.classid::bigint << 32) | l.objid::bigint) = #{lock_key}
    SQL
    expect(holder_pid).to be_present
    expect(described_class.with_active_send_lock(lock_id) { :second }).to be(false)

    # The worker's connection dies mid-send: the lock goes with it.
    expect(ApplicationRecord.connection.select_value("SELECT pg_terminate_backend(#{Integer(holder_pid)}, 5000)")).to be(true)
    expect(described_class.transaction { described_class.recovery_lock_available?(lock_id) }).to be(true)
  ensure
    release << true if sender&.alive?
    sender&.join
  end
end
