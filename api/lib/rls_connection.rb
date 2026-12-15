# frozen_string_literal: true

module RlsConnection
  READ_SETTINGS = <<~SQL.squish.freeze
    SELECT coalesce(current_setting('app.current_company_id', true), ''),
           coalesce(current_setting('app.rls_mode', true), '')
  SQL
  WRITE_SETTINGS = <<~SQL.squish.freeze
    SELECT set_config('app.current_company_id', $1, false),
           set_config('app.rls_mode', $2, false)
  SQL
  # Tax Practice and Website settings (#968), read by the app_try_* policy
  # helpers. Every lease, restore and reset writes them with the Payroll pair,
  # so a Payroll scope can never inherit a Tax or Website scope's values.
  ISOLATED_SETTINGS = %w[
    app.current_organization_id app.tax_scope app.tax_client_id app.tax_portal_link_id app.tax_intake_submission_id
    app.website_scope app.website_org_scope app.website_company_scope app.website_company_id app.website_public_site_id
  ].freeze
  ALL_SETTINGS = ([ "app.current_company_id", "app.rls_mode" ] + ISOLATED_SETTINGS).freeze
  READ_ALL_SETTINGS = "SELECT #{ALL_SETTINGS.map { |name| "coalesce(current_setting('#{name}', true), '')" }.join(', ')}".freeze
  WRITE_ALL_SETTINGS = "SELECT #{ALL_SETTINGS.each_with_index.map { |name, index| "set_config('#{name}', $#{index + 1}, false)" }.join(', ')}".freeze
  EMPTY_ISOLATED_SETTINGS = Array.new(ISOLATED_SETTINGS.size, "").freeze
  EMPTY_SETTINGS = Array.new(ALL_SETTINGS.size, "").freeze

  def tenant_settings_active?
    @payroll_tenant_settings.present? && owner == ActiveSupport::IsolatedExecutionState.context
  end

  class NestedTenantSettingsError < StandardError; end

  # A nested lease would clear the outer lease's marker on exit, so the outer
  # scope's later queries would look unscoped. Refuse it before touching any
  # setting; nest TenantScope instead, which allows only identical nesting.
  # isolated is the ISOLATED_SETTINGS values for a Tax or Website scope, which
  # TenantScope leases whether or not the guard is enabled.
  def with_tenant_settings(company_id, mode, isolated = EMPTY_ISOLATED_SETTINGS, &block)
    if tenant_settings_active?
      raise NestedTenantSettingsError, "Tenant settings are already active on this connection; nest TenantScope instead"
    end
    unless isolated.size == ISOLATED_SETTINGS.size && isolated.all?(String)
      raise ArgumentError, "Isolated tenant settings must be #{ISOLATED_SETTINGS.size} strings"
    end

    lease_tenant_settings([ company_id.to_s, mode.to_s, *isolated ].freeze, &block)
  end

  # With the guard off, Payroll never leases settings, so only a connection
  # that has served a Tax or Website scope needs clearing.
  def reset_tenant_settings
    return unless pool.db_config.primary?
    return unless RlsContextGuard.enabled? || @isolated_tenant_settings_used

    @payroll_tenant_settings = nil
    restore_tenant_settings(EMPTY_SETTINGS)
  end

  private

  def lease_tenant_settings(settings)
    previous = nil
    @isolated_tenant_settings_used = true if settings.drop(2) != EMPTY_ISOLATED_SETTINGS
    with_raw_connection(materialize_transactions: false) do |raw|
      flush_tenant_restore
      previous = raw.exec(READ_ALL_SETTINGS, &:values).fetch(0)
      raw.exec_params(WRITE_ALL_SETTINGS, settings, &:clear)
    end
    clear_query_cache
    @payroll_tenant_settings = settings
    yield
  ensure
    @payroll_tenant_settings = nil
    restore_tenant_settings(previous || EMPTY_SETTINGS)
    clear_query_cache
  end

  # Cached tenant rows are only usable inside the lease that produced them.
  # Outside a scope, run through the normal adapter log/guard before executing.
  def cache_sql(...)
    return yield if RlsContextGuard.enabled? && pool.db_config.primary? && !tenant_settings_active?

    super
  end

  def lookup_sql_cache(...)
    return if RlsContextGuard.enabled? && pool.db_config.primary? && !tenant_settings_active?

    super
  end

  def restore_tenant_settings(settings)
    if @raw_connection&.transaction_status == PG::PQTRANS_INERROR && transaction_open?
      @pending_tenant_restore = settings
      return
    end

    @pending_tenant_restore = nil
    @raw_connection&.exec_params(WRITE_ALL_SETTINGS, settings, &:clear)
  rescue PG::Error => error
    raise if transaction_open? && !error.is_a?(PG::ConnectionBad) && @raw_connection&.status != PG::CONNECTION_BAD

    disconnect!
  end

  def flush_tenant_restore
    return unless @pending_tenant_restore && @raw_connection
    return if @raw_connection.transaction_status == PG::PQTRANS_INERROR

    restore_tenant_settings(@pending_tenant_restore)
  end

  # A rollback or rollback-to-savepoint is itself a query. Defer the restore
  # while PostgreSQL rejects statements, then restore on the recovered session
  # before it can serve another query.
  def perform_query(...)
    return super unless @pending_tenant_restore

    flush_tenant_restore
    result = super
    flush_tenant_restore
    result
  end

  def configure_connection
    @pending_tenant_restore = nil
    super
    if @payroll_tenant_settings
      @raw_connection.exec_params(WRITE_ALL_SETTINGS, @payroll_tenant_settings, &:clear)
    end
  end

  # The adapter emits sql.active_record inside #log. Check before yielding to
  # the execution block, so rejected statements cannot write rows even in shadow.
  def log(sql, ...)
    if RlsContextGuard.check!(self, sql)
      with_tenant_settings(nil, "system") { super }
    else
      super
    end
  end
end
