# frozen_string_literal: true

require Rails.root.join("lib/rls_configuration")
require Rails.root.join("lib/rls_tables")

class RlsContextGuard
  def self.mode
    RlsConfiguration.mode
  end

  def self.enabled?
    mode != "off"
  end

  def self.check!(connection, sql)
    return unless enabled? && connection.pool.db_config&.primary?

    scope = TenantScope.current
    scoped = scope && connection.tenant_settings_active?
    return if scoped && !scope.isolated?

    # A PostgreSQL parser handles quoted identifiers, joins, CTEs and writes
    # without confusing relation names with SQL comments or string literals.
    names = PgQuery.summary(sql).tables.map { |name| name.split(".").last }.uniq
    tables = names.select { |table| RlsTables::PROTECTED_TABLES.include?(table) }
    # A Tax or Website scope never has Payroll context, so a Payroll table in
    # one is reported whatever the kill switch says, even after rls:disable
    # leaves the table itself unenforced. The query never runs in system mode.
    if scoped
      report!(tables: tables.sort) if tables.any?
      return false
    end

    isolated = names.select { |table| RlsTables::ISOLATED_PROTECTED_TABLES.include?(table) }
    return if tables.empty? && isolated.empty?

    report_missing_context(connection, tables: (tables + isolated).sort, isolated: isolated.any?)
  rescue PgQuery::ParseError
    # Let PostgreSQL report the syntax error. Log only a fixed event name if
    # the parser cannot classify a statement, since SQL can contain literals.
    # Inside a Tax or Website scope PostgreSQL RLS stays the boundary.
    report_missing_context(connection, tables: [], event: "rls_unclassified_sql") unless scoped
  end

  # The kill switch relaxes Payroll tables only. A query touching a Tax or
  # Website table still raises in raise mode, and in log mode it never runs in
  # system mode, since the caller wraps the statement only on a bypass.
  def self.report_missing_context(connection, isolated: false, **details)
    bypass = isolated ? false : RlsDatabase.bypass_enabled?(connection)
    report!(**details, bypass: bypass)
    bypass
  end
  private_class_method :report_missing_context

  def self.report!(tables:, bypass: false, event: "rls_missing_context")
    frames = caller_locations.filter_map do |location|
      path = location.absolute_path.to_s.delete_prefix("#{Rails.root}/")
      next unless path.match?(%r{\A(?:app|lib|db|config)/})
      next if path.start_with?("app/services/rls_context_guard.rb", "lib/rls_connection.rb")

      "#{path}:#{location.lineno}:in `#{location.base_label}'"
    end.first(8)
    ActiveSupport::Notifications.instrument("rls.context_violation", tables: tables, call_site: frames.first)
    if mode == "raise" && !bypass
      raise TenantScope::MissingContextError, "#{event}: #{tables.join(', ')} (#{frames.first})"
    end

    PayrollTelemetry.log(:warn, event, tables: tables, call_site: frames.first,
      backtrace: frames, request_id: Current.request_id)
  end
  private_class_method :report!
end
