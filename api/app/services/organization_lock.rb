# frozen_string_literal: true

# Canonical single entry point for PostgreSQL row-level locks on Organization.
#
# Tracks held Organization lock strength per (connection, transaction, organization_id)
# using the PostgreSQL row-lock strength lattice:
#
#   FOR KEY SHARE (1) < FOR SHARE (2) < FOR NO KEY UPDATE (3) < FOR UPDATE (4)
#
# Rules:
# - Holding an equal or stronger lock on the same organization in the same
#   transaction satisfies a nested request without issuing a redundant lock query.
# - Requesting a stronger lock than one already held on the same organization in
#   the same transaction fails fast with OrganizationLock::NestedUpgradeError
#   instead of risking a PostgreSQL 40P01 lock-upgrade deadlock.
# - Requesting a blocking lock on an unheld organization whose ID is strictly
#   lower than an organization ID already held in the same transaction fails fast
#   with OrganizationLock::OutOfOrderLockError instead of violating canonical
#   ascending organizations.id lock order.
# - Transaction entries clear automatically on commit, rollback, or savepoint
#   rollback via ActiveRecord transaction callbacks, and are also pruned against
#   both the owning transaction and its commit-boundary/root transaction so a
#   raising after_commit cannot leak a released savepoint across transactions.
module OrganizationLock
  class Error < StandardError; end

  class NestedUpgradeError < Error
    attr_reader :organization_id, :held_mode, :requested_mode

    def initialize(organization_id:, held_mode:, requested_mode:)
      @organization_id = organization_id
      @held_mode = held_mode
      @requested_mode = requested_mode
      super(
        "Cannot upgrade Organization ##{organization_id} lock from #{held_mode} to #{requested_mode} " \
        "within the same transaction; acquire #{requested_mode} at transaction entry."
      )
    end
  end

  class OutOfOrderLockError < Error
    attr_reader :requested_organization_ids, :held_organization_ids

    def initialize(requested_organization_ids:, held_organization_ids:)
      @requested_organization_ids = Array(requested_organization_ids)
      @held_organization_ids = Array(held_organization_ids)
      super(
        "Cannot acquire Organization lock(s) #{@requested_organization_ids.inspect} while holding " \
        "higher Organization ID(s) #{@held_organization_ids.inspect} in the same transaction; " \
        "acquire Organization locks in ascending :id order."
      )
    end
  end

  LockFrame = Struct.new(:tx, :commit_owner, :root_tx, :locks, keyword_init: true)
  private_constant :LockFrame

  STRENGTHS = {
    "FOR KEY SHARE" => 1,
    "FOR SHARE" => 2,
    "FOR NO KEY UPDATE" => 3,
    "FOR UPDATE" => 4
  }.freeze

  MODES = STRENGTHS.keys.freeze

  MUTEX = Mutex.new
  private_constant :MUTEX

  @registry = {}.compare_by_identity

  class << self
    def normalize_mode(mode)
      unless mode.is_a?(String)
        raise ArgumentError, "Unsupported organization lock mode: #{mode.inspect}"
      end

      normalized = mode.strip.gsub(/\s+/, " ").upcase
      unless STRENGTHS.key?(normalized)
        raise ArgumentError, "Unsupported organization lock mode: #{mode.inspect}"
      end

      normalized
    end

    def strength_for(mode)
      STRENGTHS.fetch(normalize_mode(mode))
    end

    def held_mode(organization_or_id, connection: Organization.connection)
      org_id = extract_id(organization_or_id)
      return nil if org_id.nil?

      MUTEX.synchronize do
        strongest_held_mode_unlocked(connection, org_id)
      end
    end

    # Acquires (or validates an already-held) row lock on a single Organization
    # and returns the freshly loaded Organization record. Raises
    # ActiveRecord::RecordNotFound when the row does not exist (or was skipped
    # when skip_locked: true), and NestedUpgradeError if a weaker lock is
    # already held in the current transaction.
    def acquire!(organization_or_id, mode:, skip_locked: false)
      acquire_single(organization_or_id, mode: mode, skip_locked: skip_locked, required: true)
    end

    # Optional variant of acquire! that returns nil instead of raising
    # ActiveRecord::RecordNotFound when the row does not exist or is skipped
    # under skip_locked: true.
    def acquire(organization_or_id, mode:, skip_locked: false)
      acquire_single(organization_or_id, mode: mode, skip_locked: skip_locked, required: false)
    end

    # Acquires (or validates already-held) row locks on a set of Organization
    # IDs in ascending :id order. Fails fast with NestedUpgradeError before
    # issuing any SQL if any target ID currently holds a weaker lock, or with
    # OutOfOrderLockError if any unheld target ID is strictly lower than an
    # Organization ID already held in the current transaction.
    #
    # When return_records: false and all IDs are already locked at >= mode,
    # issues zero SQL queries.
    def lock_all!(organization_ids, mode:, return_records: true)
      normalized_mode = normalize_mode(mode)
      ids = Array(organization_ids).compact.map { |value| extract_id!(value) }.uniq.sort
      return [] if ids.empty?

      connection = Organization.connection
      already_held_ids, to_lock_ids = partition_for_lock!(connection, ids, normalized_mode, check_order: true)

      locked_rows = if to_lock_ids.any?
        rows = Organization.uncached do
          Organization.where(id: to_lock_ids).order(:id).lock(normalized_mode).to_a
        end
        record_locks!(connection, rows.map(&:id), normalized_mode) if rows.any?
        rows
      else
        []
      end

      return locked_rows unless return_records
      return locked_rows if already_held_ids.empty?

      held_rows = Organization.uncached do
        Organization.where(id: already_held_ids).order(:id).to_a
      end
      (locked_rows + held_rows).sort_by(&:id)
    end

    # Transaction wrapper matching ActiveRecord#with_lock semantics while
    # enforcing the per-transaction Organization lock strength lattice.
    def with_lock(organization_or_id, mode: "FOR UPDATE", requires_new: false)
      normalized_mode = normalize_mode(mode)
      Organization.transaction(requires_new: requires_new) do
        locked = acquire!(organization_or_id, mode: normalized_mode)
        yield locked
      end
    end

    private

    def acquire_single(organization_or_id, mode:, skip_locked:, required:)
      normalized_mode = normalize_mode(mode)
      record_arg = organization_or_id.is_a?(Organization) ? organization_or_id : nil
      org_id = extract_id(organization_or_id)

      if org_id.nil?
        raise ActiveRecord::RecordNotFound, "Couldn't find Organization without an ID" if required
        return nil
      end

      guard_unpersisted_changes!(record_arg)

      connection = Organization.connection
      already_held_ids, = partition_for_lock!(
        connection,
        [ org_id ],
        normalized_mode,
        check_order: !skip_locked
      )

      if already_held_ids.any?
        return load_without_lock(record_arg, org_id, required: required)
      end

      lock_clause = skip_locked ? "#{normalized_mode} SKIP LOCKED" : normalized_mode
      locked = lock_single_row(record_arg, org_id, lock_clause, required: required)
      record_locks!(connection, [ locked.id ], normalized_mode) if locked
      locked
    end

    def guard_unpersisted_changes!(record_arg)
      return unless record_arg&.has_changes_to_save?

      changed_attrs = record_arg.changed.map(&:inspect).join(", ")
      raise(
        "Locking a record with unpersisted changes is not supported. " \
        "Use `save` to persist the changes, or `reload` to discard them explicitly. " \
        "Changed attributes: #{changed_attrs}."
      )
    end

    def load_without_lock(record_arg, org_id, required:)
      Organization.uncached do
        if record_arg
          record_arg.reload
        elsif required
          Organization.find(org_id)
        else
          Organization.find_by(id: org_id)
        end
      end
    rescue ActiveRecord::RecordNotFound
      raise if required
      nil
    end

    def lock_single_row(record_arg, org_id, lock_clause, required:)
      Organization.uncached do
        if record_arg
          record_arg.reload(lock: lock_clause)
        elsif required
          Organization.lock(lock_clause).find(org_id)
        else
          Organization.lock(lock_clause).find_by(id: org_id)
        end
      end
    rescue ActiveRecord::RecordNotFound
      raise if required
      nil
    end

    def extract_id(organization_or_id)
      raw = organization_or_id.is_a?(Organization) ? organization_or_id.id : organization_or_id
      return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
      return raw if raw.is_a?(Integer)

      Integer(raw, 10)
    rescue ArgumentError, TypeError
      raise ArgumentError, "Invalid organization identifier: #{organization_or_id.inspect}"
    end

    def extract_id!(organization_or_id)
      id = extract_id(organization_or_id)
      raise ArgumentError, "Organization identifier is required" if id.nil?

      id
    end

    def partition_for_lock!(connection, ids, requested_mode, check_order: true)
      requested_strength = STRENGTHS.fetch(requested_mode)
      already_held = []
      to_lock = []

      MUTEX.synchronize do
        frames = prune_frames_unlocked(connection)

        ids.each do |id|
          held = strongest_held_mode_from_frames(frames, id)
          if held.nil?
            to_lock << id
          elsif STRENGTHS.fetch(held) < requested_strength
            raise NestedUpgradeError.new(
              organization_id: id,
              held_mode: held,
              requested_mode: requested_mode
            )
          else
            already_held << id
          end
        end

        if check_order && to_lock.any? && frames
          min_to_lock = to_lock.min
          higher_held = held_organization_ids_from_frames(frames).select { |held_id| held_id > min_to_lock }.sort
          if higher_held.any?
            raise OutOfOrderLockError.new(
              requested_organization_ids: to_lock,
              held_organization_ids: higher_held
            )
          end
        end
      end

      [ already_held, to_lock ]
    end

    def record_locks!(connection, organization_ids, mode)
      tx = connection.current_transaction
      return unless tx&.open?

      commit_owner, root_tx = resolve_transaction_owners(connection, tx)
      register_callbacks = false
      MUTEX.synchronize do
        frames = (@registry[connection] ||= {}.compare_by_identity)
        frame = frames[tx]
        if frame.nil?
          frame = LockFrame.new(tx: tx, commit_owner: commit_owner, root_tx: root_tx, locks: {})
          frames[tx] = frame
          register_callbacks = true
        end

        requested_strength = STRENGTHS.fetch(mode)
        organization_ids.each do |id|
          existing = frame.locks[id]
          if existing.nil? || requested_strength > STRENGTHS.fetch(existing)
            frame.locks[id] = mode
          end
        end
      end

      return unless register_callbacks

      cleanup = -> { release_transaction!(connection, tx) }
      tx.after_commit(&cleanup)
      tx.after_rollback(&cleanup)
    end

    def release_transaction!(connection, tx)
      MUTEX.synchronize do
        frames = @registry[connection]
        return unless frames

        frames.delete(tx)
        @registry.delete(connection) if frames.empty?
      end
    end

    def strongest_held_mode_unlocked(connection, org_id)
      frames = prune_frames_unlocked(connection)
      strongest_held_mode_from_frames(frames, org_id)
    end

    def prune_frames_unlocked(connection)
      if connection.open_transactions.zero?
        @registry.delete(connection)
        return nil
      end

      frames = @registry[connection]
      return nil unless frames

      current_stack = transaction_stack(connection)
      current_root_tx = current_stack&.first
      frames.delete_if do |_tx, frame|
        inactive_frame?(frame, current_stack: current_stack, current_root_tx: current_root_tx)
      end

      if frames.empty?
        @registry.delete(connection)
        return nil
      end

      frames
    end

    def strongest_held_mode_from_frames(frames, org_id)
      return nil unless frames

      strongest = nil
      strongest_rank = 0
      frames.each_value do |frame|
        mode = frame.locks[org_id]
        next unless mode

        rank = STRENGTHS.fetch(mode)
        if rank > strongest_rank
          strongest = mode
          strongest_rank = rank
        end
      end
      strongest
    end

    def held_organization_ids_from_frames(frames)
      return [] unless frames

      ids = []
      frames.each_value do |frame|
        ids.concat(frame.locks.keys)
      end
      ids.uniq
    end

    def transaction_stack(connection)
      manager = connection.respond_to?(:transaction_manager) ? connection.transaction_manager : nil
      stack = manager&.instance_variable_get(:@stack)
      stack.is_a?(Array) ? stack : nil
    end

    def resolve_transaction_owners(connection, tx)
      stack = transaction_stack(connection)
      if stack && !stack.empty?
        idx = stack.rindex { |entry| entry.equal?(tx) }
        if idx
          commit_owner = tx
          idx.downto(0) do |i|
            candidate = stack[i]
            if i.zero? || !stack[i - 1].joinable? || candidate.is_a?(ActiveRecord::ConnectionAdapters::RealTransaction)
              commit_owner = candidate
              break
            end
          end
          return [ commit_owner, stack.first ]
        end
      end

      commit_owner = nil
      cursor = tx
      loop do
        parent = parent_transaction_for(cursor)
        if commit_owner.nil? &&
            (parent.nil? || !parent.joinable? || cursor.is_a?(ActiveRecord::ConnectionAdapters::RealTransaction))
          commit_owner = cursor
        end
        break if parent.nil?

        cursor = parent
      end
      [ commit_owner || cursor, cursor ]
    end

    def parent_transaction_for(tx)
      if tx.instance_variable_defined?(:@parent_transaction)
        tx.instance_variable_get(:@parent_transaction)
      elsif tx.instance_variable_defined?(:@parent)
        tx.instance_variable_get(:@parent)
      end
    end

    def inactive_frame?(frame, current_stack:, current_root_tx:)
      return true if transaction_terminated?(frame.tx)
      return true if owner_transaction_closed?(frame.commit_owner)
      return true if owner_transaction_closed?(frame.root_tx)
      return true if current_root_tx && !frame.root_tx.equal?(current_root_tx)
      return true if current_stack && current_stack.none? { |entry| entry.equal?(frame.commit_owner) }

      false
    end

    def transaction_terminated?(tx)
      state = tx.state
      return true if state.nil?

      state.rolledback? || state.fully_committed? || state.invalidated?
    end

    def owner_transaction_closed?(tx)
      state = tx.state
      return true if state.nil?

      state.finalized? ? true : false
    end
  end
end
