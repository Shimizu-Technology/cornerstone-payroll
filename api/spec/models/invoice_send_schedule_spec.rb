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
    holders = ApplicationRecord.connection.select_rows(<<~SQL.squish)
      SELECT a.pid, a.application_name FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
      WHERE l.locktype = 'advisory' AND l.granted
    SQL
    holder = holders.find { |(_, name)| name == DedicatedAdvisoryLock::APPLICATION_NAME }
    expect(holder).to be_present, holders.inspect
    expect(described_class.with_active_send_lock(lock_id) { :second }).to be(false)

    # The worker's connection dies mid-send: the lock goes with it.
    expect(ApplicationRecord.connection.select_value("SELECT pg_terminate_backend(#{Integer(holder.first)}, 5000)")).to be(true)
    expect(described_class.transaction { described_class.recovery_lock_available?(lock_id) }).to be(true)
  ensure
    release << true if sender&.alive?
    sender&.join
  end
end
