# frozen_string_literal: true

# Watches the SQL an operation runs and records every check-row write that
# application code (app/ or lib/) makes, with whether CheckWriteLock was held
# for that row's company at that moment. Check-row writes: a check event, any
# write to a standalone check, a paycheck write that sets its check number,
# date, memo, print or prepared marks, or void, a new paycheck that
# already carries a check number, and a check's non-clearing proof. Writes made by spec setup
# (factories, update_columns in the example) have no app frame and are not
# recorded.
#
#   writes = CheckWriteGuard.watch { operation }
#   expect(writes).to all(include(held: true))
#
# It also records lock upgrades: within one operation's transaction (the
# first joinable one, so a spec's own wrapping transaction doesn't count), an
# organization or company row locked again in a stronger mode than it already
# holds (FOR KEY SHARE < FOR SHARE < FOR NO KEY UPDATE < FOR UPDATE). Two
# transactions upgrading the same row can deadlock.
#
# Tag an example or group :check_write_guard to fail it on any unlocked
# write or upgrade; CHECK_WRITE_GUARD=1 does that for the whole run (an
# audit).
module CheckWriteGuard
  Write = Struct.new(:statement, :frame, :held, keyword_init: true)
  Upgrade = Struct.new(:table, :id, :from, :to, :frame, keyword_init: true)
  STRENGTHS = { "FOR KEY SHARE" => 1, "FOR SHARE" => 2, "FOR NO KEY UPDATE" => 3, "FOR UPDATE" => 4 }.freeze
  ROW_LOCK = /\ASELECT .*FROM "(organizations|companies)" WHERE "\1"\."id" (?:=|IN) .* (FOR (?:KEY SHARE|SHARE|NO KEY UPDATE|UPDATE))\b/m

  PAYCHECK_COLUMNS = %w[check_number check_date check_memo check_printed_at check_prepared_at check_print_count voided].freeze
  WRITES = [
    /\AINSERT INTO "check_events"/,
    /\AINSERT INTO "check_non_clearing_proofs"/,
    /\A(?:INSERT INTO|UPDATE|DELETE FROM) "non_employee_checks"/,
    /\AUPDATE "payroll_items" SET [^;]*?"(?:#{PAYCHECK_COLUMNS.join('|')})" =/,
    /\AINSERT INTO "payroll_items" .*"check_number".* ON CONFLICT/m
  ].freeze
  APP_PATHS = [ Rails.root.join("app").to_s, Rails.root.join("lib").to_s ].freeze
  # Wrappers every query passes through, which don't make a write app code.
  IGNORED_PATHS = %w[lib/rls_connection.rb app/services/tenant_scope.rb app/models/concerns/audit_change_tracking.rb]
    .map { |path| Rails.root.join(path).to_s }.freeze

  def self.watch(upgrades: nil)
    writes = []
    held_modes = {}.compare_by_identity
    subscriber = lambda do |*, payload|
      sql = payload[:sql].to_s.lstrip
      if upgrades && (lock = sql.match(ROW_LOCK))
        record_upgrades(held_modes, upgrades, lock[1], lock[2], payload)
        next
      end
      binds = bound_values(payload)
      next unless WRITES.any? { |pattern| sql.match?(pattern) } || paycheck_insert_with_number?(sql, binds)

      frame = app_frame
      next unless frame

      company_id = target_company_id(sql, binds)
      held = company_id ? held_for?(company_id) : held_any?
      writes << Write.new(statement: sql[0, 120], frame: frame, held: held)
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield }
    writes
  end

  def self.bound_values(payload)
    binds = payload[:type_casted_binds]
    binds = binds.call if binds.respond_to?(:call)
    Array(binds)
  end

  # "column" => bound value, for a single-row INSERT with bind parameters.
  def self.inserted_values(sql, binds)
    columns = sql[/\AINSERT INTO "\w+" \(([^)]*)\) VALUES \(/, 1]
    return {} unless columns

    columns.scan(/"(\w+)"/).flatten.zip(binds).to_h
  end

  # A new paycheck row that already carries a check number.
  def self.paycheck_insert_with_number?(sql, binds)
    sql.start_with?('INSERT INTO "payroll_items"') && inserted_values(sql, binds)["check_number"].present?
  end

  # The company of the check row being written: an INSERT's company_id, or
  # the company of the row an UPDATE or DELETE names by id. nil when the
  # statement names neither (then any held company counts).
  def self.target_company_id(sql, binds)
    inserted = inserted_values(sql, binds)
    return inserted["company_id"] if inserted.key?("company_id")

    match = sql.match(/\A(?:UPDATE|DELETE FROM) "(\w+)".* WHERE "\1"\."id" = \$(\d+)\z/m)
    return unless match

    id = binds[Integer(match[2]) - 1]
    id && ApplicationRecord.connection.select_value(
      "SELECT company_id FROM #{ApplicationRecord.connection.quote_table_name(match[1])} WHERE id = #{Integer(id)}"
    )
  end

  def self.held_for?(company_id)
    ApplicationRecord.connection.transaction_open? && CheckWriteLock.held?(company_id: company_id)
  end

  def self.app_frame
    frame = caller_locations.find { |location| APP_PATHS.any? { |root| location.path.start_with?(root) } && IGNORED_PATHS.exclude?(location.path) }
    frame && "#{frame.path.delete_prefix("#{Rails.root}/")}:#{frame.lineno} in #{frame.label}"
  end

  # Per operation transaction: [table, id] => the strongest mode taken so far.
  def self.record_upgrades(held_modes, upgrades, table, mode, payload)
    stack = ApplicationRecord.connection.transaction_manager.instance_variable_get(:@stack) || []
    operation = stack.find(&:joinable?)
    return unless operation

    held = (held_modes[operation] ||= {})
    ids = bound_values(payload).flatten.grep(Integer)
    ids.pop if payload[:sql].match?(/LIMIT \$\d+/)
    ids.each do |id|
      before = held[[ table, id ]]
      if before && STRENGTHS.fetch(mode) > STRENGTHS.fetch(before)
        upgrades << Upgrade.new(table: table, id: id, from: before, to: mode, frame: app_frame)
      end
      held[[ table, id ]] = [ before, mode ].compact.max_by { |value| STRENGTHS.fetch(value) }
    end
  end

  def self.upgraded(upgrades)
    upgrades.map { |upgrade| "#{upgrade.frame}: #{upgrade.table} ##{upgrade.id} #{upgrade.from} -> #{upgrade.to}" }.uniq
  end

  def self.held_any?
    connection = ApplicationRecord.connection
    connection.transaction_open? && CheckWriteLock.send(:held_locks, connection).any?
  end

  def self.unlocked(writes)
    writes.reject(&:held).map { |write| "#{write.frame}: #{write.statement}" }.uniq
  end
end

# Finds the methods in app/ and lib/ whose code writes a check row
# (spec/services/check_write_lock_writers_spec.rb).
module CheckWriterScan
  FIELDS = %w[check_number check_date check_memo check_printed_at check_prepared_at check_print_count printed_at prepared_at print_count voided].freeze
  PATTERNS = [
    /\b(?:check_events\.(?:create|build|new|insert_all)|CheckEvent\.(?:create|insert|insert_all|upsert|upsert_all|new))\b/,
    /\b(?:update_columns|update_all|update!|update|assign_attributes|insert_all!?|upsert_all)\s*\(\s*(?:\{\s*)?(?:[^()]|\([^()]*\))*?\b(?:#{FIELDS.join('|')})\s*:/m,
    /\b(?:NonEmployeeCheck\.(?:create|new|insert_all)|non_employee_checks\.(?:create|new|build))\b/,
    /\bPayrollItem\.(?:upsert_all|upsert|insert_all!?)\b/,
    /\.(?:#{FIELDS.join('|')})\s*=(?!=)/,
    /(?:@check|\bcheck|\bpayment)\.(?:save|destroy)!?(?![\w?])/
  ].freeze

  # method name => [its first line, its code without comments or string contents].
  def self.methods_in(path)
    current = "(file)"
    File.readlines(path, encoding: "UTF-8").each_with_index.each_with_object(Hash.new { |hash, key| hash[key] = [ nil, +"" ] }) do |(line, index), methods|
      next if line.match?(/\A\s*#/)

      current = Regexp.last_match(1) if line =~ /\A\s*def\s+((?:self\.)?[\w?!=\[\]]+)/
      methods[current][0] ||= index + 1
      methods[current][1] << line.gsub(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/, '""')
    end
  end

  # "path#method" => write sites.
  def self.writers
    Dir[Rails.root.join("{app,lib}/**/*.rb")].sort.each_with_object({}) do |path, found|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      methods_in(path).each do |name, (_line, body)|
        sites = PATTERNS.sum { |pattern| body.scan(pattern).size }
        found["#{relative}##{name}"] = sites if sites.positive?
      end
    end
  end

  # The "path#method" a guard frame ("path:line in label") falls in.
  def self.method_at(frame)
    path, line = frame[/\A[^ ]+/].split(":")
    starts = methods_in(Rails.root.join(path).to_s).map { |name, (first, _body)| [ first, name ] }.sort
    "#{path}##{starts.select { |first, _name| first <= line.to_i }.last&.last}"
  end
end

RSpec.configure do |config|
  config.around do |example|
    # An example tagged check_write_guard: false (one that makes an unlocked
    # write on purpose) stays out even in an audit run.
    enabled = example.metadata.key?(:check_write_guard) ? example.metadata[:check_write_guard] : ENV["CHECK_WRITE_GUARD"] == "1"
    next example.run unless enabled

    upgrades = []
    writes = CheckWriteGuard.watch(upgrades: upgrades) { example.run }
    unlocked = CheckWriteGuard.unlocked(writes) + CheckWriteGuard.upgraded(upgrades).map { |line| "lock upgrade at #{line}" }
    next if unlocked.empty?

    if ENV["CHECK_WRITE_GUARD_LOG"].present?
      File.open(ENV["CHECK_WRITE_GUARD_LOG"], "a") { |file| unlocked.each { |line| file.puts("#{example.location}\t#{line}") } }
    else
      raise RSpec::Expectations::ExpectationNotMetError, "Check rows written without CheckWriteLock, or lock upgrades:\n  #{unlocked.join("\n  ")}"
    end
  end
end
