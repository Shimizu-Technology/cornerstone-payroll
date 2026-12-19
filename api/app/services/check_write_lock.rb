# frozen_string_literal: true

# The one lock protocol for every writer of check rows: paychecks' check
# numbers, print and prepared marks, voids and check events, and standalone
# checks. Each writer takes, inside its transaction and before any check row:
#
#   organization (FOR KEY SHARE) -> company -> pay periods by ascending id
#
# and then locks check rows in ascending id order. The native-time release
# fence takes the same prefix, so printing, issuing, renumbering, reissuing,
# voiding, replacing, duplicate-check links and package generation serialize
# instead of deadlocking. spec/services/check_write_lock_writers_spec.rb lists
# every writer and fails when a new one appears without this lock.
module CheckWriteLock
  class Error < StandardError; end

  # A writer asked for a company below one it already holds. Taking it would
  # invert the protocol, so it fails before any SQL. Pay periods taken later
  # in one transaction may come in any order: the company row, held
  # exclusively first, already serializes every check writer in the company.
  class OutOfOrder < Error; end

  # A transfer moved the company to another organization between the read
  # and the lock. Nothing was written; the caller should refresh and retry.
  # ApplicationController answers it with the organization-changed conflict.
  class OrganizationChanged < Error; end

  # Locks the protocol prefix for one company and the given pay periods.
  # Locks already held in this transaction are not taken again.
  def self.lock!(company_id:, pay_period_ids: [])
    connection = ApplicationRecord.connection
    raise Error, "Check writes must run inside a transaction" unless connection.transaction_open?

    company_id = Integer(company_id)
    period_ids = Array(pay_period_ids).filter_map { |id| Integer(id.to_s) if id.present? }.uniq.sort
    unless held_locks(connection).key?(company_id)
      higher = held_locks(connection).keys.select { |id| id > company_id }
      raise OutOfOrder, "Lock company #{company_id} before companies #{higher.sort.inspect}" if higher.any?

      organization_id = Company.where(id: company_id).pick(:organization_id)
      OrganizationLock.acquire!(organization_id, mode: "FOR KEY SHARE") if organization_id
      locked = Company.lock.find(company_id)
      # A transfer may have moved the company between the read and the lock;
      # the organization locked must be the company's own. Never lock the new
      # one while holding the company row: the caller retries from the top.
      unless locked.organization_id == organization_id
        raise OrganizationChanged, "This client moved to another organization while its checks were being changed. Try again."
      end
    end
    company_locks = record!(connection, company_id)

    missing = period_ids - company_locks.to_a

    PayPeriod.where(id: missing, company_id: company_id).order(:id).lock.pluck(:id).each { |id| company_locks << id }
    raise ActiveRecord::RecordNotFound, "Pay period not found" unless (period_ids - company_locks.to_a).empty?

    true
  end

  # Locks the prefix for these paychecks' company and pay periods.
  def self.lock_items!(items)
    items = Array(items)
    items.map(&:company_id).uniq.sort.each do |company_id|
      lock!(company_id: company_id, pay_period_ids: items.select { |item| item.company_id == company_id }.map(&:pay_period_id))
    end
  end

  # Whether this transaction holds the prefix for the company and pay period.
  def self.held?(company_id:, pay_period_id: nil)
    connection = ApplicationRecord.connection
    return false unless connection.transaction_open?

    company_locks = held_locks(connection)[Integer(company_id)]
    return false unless company_locks

    pay_period_id.nil? || company_locks.include?(Integer(pay_period_id))
  end

  # Raises unless the caller holds the prefix. For code that writes a check
  # row and expects its caller to have locked.
  def self.require_held!(company_id:, pay_period_id: nil)
    return if held?(company_id: company_id, pay_period_id: pay_period_id)

    raise Error, "Check writes must take CheckWriteLock first"
  end

  # company_id => Set of pay period ids held by this transaction: those of
  # every open transaction on the stack (a savepoint sees its parents'), and
  # those of savepoints that completed inside the same root, whose row locks
  # PostgreSQL keeps until the root ends. A rolled-back savepoint released its
  # locks and is not counted.
  def self.held_locks(connection)
    registry = (ActiveSupport::IsolatedExecutionState[:check_write_locks] ||= {}.compare_by_identity)
    stack = connection.transaction_manager.instance_variable_get(:@stack) || []
    root = stack.first
    registry.each_with_object({}) do |(transaction, frame), merged|
      open = stack.any? { |entry| entry.equal?(transaction) }
      released_inside_root = frame[:root].equal?(root) && transaction.state.committed? && !transaction.state.rolledback?
      next unless root && (open || released_inside_root)

      frame[:locks].each { |company_id, periods| (merged[company_id] ||= Set.new).merge(periods) }
    end
  end
  private_class_method :held_locks

  # Records a company lock on the current transaction. Returns the live set of
  # pay period ids for it, so later periods are recorded with the company.
  def self.record!(connection, company_id)
    registry = (ActiveSupport::IsolatedExecutionState[:check_write_locks] ||= {}.compare_by_identity)
    transaction = connection.current_transaction
    unless registry.key?(transaction)
      stack = connection.transaction_manager.instance_variable_get(:@stack) || []
      registry[transaction] = { root: stack.first, locks: {} }
      # A savepoint's callbacks run when it rolls back, or when its root ends.
      forget = -> { registry.delete(transaction) }
      transaction.after_commit(&forget)
      transaction.after_rollback(&forget)
    end
    # Periods already held by a parent stay visible through held_locks.
    inherited = held_locks(connection)[company_id] || Set.new
    registry[transaction][:locks][company_id] ||= Set.new(inherited)
  end
  private_class_method :record!
end
