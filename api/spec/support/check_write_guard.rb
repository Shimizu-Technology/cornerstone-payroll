# frozen_string_literal: true

# Watches the SQL an operation runs and records every check-row write that
# application code (app/ or lib/) makes, with whether CheckWriteLock was held
# for that company at that moment. Check-row writes: a check event, any
# write to a standalone check, and a paycheck write that sets its check
# number, date, memo, print or prepared marks, or void. Writes made by spec setup
# (factories, update_columns in the example) have no app frame and are not
# recorded.
#
#   writes = CheckWriteGuard.watch { operation }
#   expect(writes).to all(include(held: true))
#
# Tag an example or group :check_write_guard to fail it on any unlocked
# write; CHECK_WRITE_GUARD=1 does that for the whole run (an audit).
module CheckWriteGuard
  Write = Struct.new(:statement, :frame, :held, keyword_init: true)

  PAYCHECK_COLUMNS = %w[check_number check_date check_memo check_printed_at check_prepared_at check_print_count voided].freeze
  WRITES = [
    /\AINSERT INTO "check_events"/,
    /\A(?:INSERT INTO|UPDATE|DELETE FROM) "non_employee_checks"/,
    /\AUPDATE "payroll_items" SET [^;]*?"(?:#{PAYCHECK_COLUMNS.join('|')})" =/,
    /\AINSERT INTO "payroll_items" .*"check_number".* ON CONFLICT/m
  ].freeze
  APP_PATHS = [ Rails.root.join("app").to_s, Rails.root.join("lib").to_s ].freeze
  # Wrappers every query passes through, which don't make a write app code.
  IGNORED_PATHS = [ Rails.root.join("lib/rls_connection.rb").to_s, Rails.root.join("app/services/tenant_scope.rb").to_s ].freeze

  def self.watch
    writes = []
    subscriber = lambda do |*, payload|
      sql = payload[:sql].to_s.lstrip
      next unless WRITES.any? { |pattern| sql.match?(pattern) }

      frame = caller_locations.find { |location| APP_PATHS.any? { |root| location.path.start_with?(root) } && IGNORED_PATHS.exclude?(location.path) }
      next unless frame

      writes << Write.new(statement: sql[0, 120], frame: "#{frame.path.delete_prefix("#{Rails.root}/")}:#{frame.lineno} in #{frame.label}",
        held: held_any?)
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield }
    writes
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

    writes = CheckWriteGuard.watch { example.run }
    unlocked = CheckWriteGuard.unlocked(writes)
    next if unlocked.empty?

    if ENV["CHECK_WRITE_GUARD_LOG"].present?
      File.open(ENV["CHECK_WRITE_GUARD_LOG"], "a") { |file| unlocked.each { |line| file.puts("#{example.location}\t#{line}") } }
    else
      raise RSpec::Expectations::ExpectationNotMetError, "Check rows written without CheckWriteLock:\n  #{unlocked.join("\n  ")}"
    end
  end
end
