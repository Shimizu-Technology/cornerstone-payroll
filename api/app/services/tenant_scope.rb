# frozen_string_literal: true

require Rails.root.join("lib/rls_connection")

class TenantScope
  class MissingContextError < StandardError; end
  class ConflictingContextError < StandardError; end

  # isolated holds RlsConnection::ISOLATED_SETTINGS values for a Tax or
  # Website scope, and nil for a Payroll scope.
  Context = Data.define(:company_id, :mode, :isolated) do
    def initialize(company_id:, mode:, isolated: nil)
      super
    end

    def isolated?
      !isolated.nil?
    end
  end
  STATE_KEY = :payroll_tenant_scope
  POSITIVE_ID = /\A[1-9]\d{0,18}\z/
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  # Keyword => GUC, in RlsConnection::ISOLATED_SETTINGS order.
  ISOLATED_SETTING_KEYS = RlsConnection::ISOLATED_SETTINGS.to_h do |name|
    [ name == "app.current_organization_id" ? :organization_id : name.delete_prefix("app.").to_sym, name ]
  end.freeze

  # Called with reason: and actor: inside every as_tax_system scope. p2.02
  # wires it to tax_audit_log_append; it must not swallow its own failures.
  class_attribute :tax_system_audit_hook, instance_accessor: false, default: nil

  def self.with_company(company_id, &)
    refuse_inside_isolated_scope!
    return yield unless RlsContextGuard.enabled?

    id = company_id.to_s
    unless id.match?(POSITIVE_ID) && id.to_i <= 2**63 - 1
      raise ArgumentError, "TenantScope requires a positive company ID"
    end

    enter(id, "company", &)
  end

  def self.as_system(reason:, &)
    raise ArgumentError, "TenantScope requires a system reason" if reason.blank?
    refuse_inside_isolated_scope!
    return yield unless RlsContextGuard.enabled?

    enter(nil, "system", &)
  end

  # Tax Practice scopes (#968). Unlike the Payroll scopes they always lease
  # their settings, whether or not the guard is enabled, never consult the
  # kill switch, and never set app.current_company_id, so every Payroll
  # company-scoped table fails closed inside them.
  def self.with_tax_staff(organization_id, &)
    enter_isolated("tax_staff", isolated_settings(organization_id: positive_id!(organization_id, "organization"), tax_scope: "staff"), &)
  end

  def self.with_tax_portal(organization_id, tax_client_id, &)
    settings = isolated_settings(
      organization_id: positive_id!(organization_id, "organization"), tax_scope: "portal",
      tax_client_id: positive_id!(tax_client_id, "tax client")
    )
    enter_isolated("tax_portal", settings, &)
  end

  def self.with_public_tax_intake(organization_id, submission_uuid, &)
    uuid = submission_uuid.to_s
    raise ArgumentError, "TenantScope requires an intake submission UUID" unless uuid.match?(UUID)

    settings = isolated_settings(
      organization_id: positive_id!(organization_id, "organization"), tax_scope: "intake_write",
      tax_intake_submission_id: uuid.downcase
    )
    enter_isolated("tax_intake", settings, &)
  end

  # Sets app.rls_mode = 'tax_system' with app.tax_scope = 'system', the only
  # combination the Tax system policies accept. Plain as_system ('system')
  # never matches them, and 'tax_system' is not Payroll's system mode, so
  # every Payroll company-scoped table fails closed inside this scope.
  def self.as_tax_system(reason:, actor:, &)
    raise ArgumentError, "TenantScope requires a Tax system reason" if reason.blank?
    raise ArgumentError, "TenantScope requires a Tax system actor" if actor.blank?

    enter_isolated("tax_system", isolated_settings(tax_scope: "system"), rls_mode: "tax_system") do
      PayrollTelemetry.log(:info, "tax_system_scope", reason: reason, actor_type: actor_type(actor),
        actor_id: actor.try(:id), request_id: Current.request_id)
      tax_system_audit_hook&.call(reason: reason, actor: actor)
      yield
    end
  end

  def self.current
    ActiveSupport::IsolatedExecutionState[STATE_KEY]
  end

  def self.enter(company_id, mode)
    if (context = current)
      return yield if context.company_id == company_id && context.mode == mode

      raise ConflictingContextError, "Cannot change tenant scope inside an active scope"
    end

    ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
      bypass = RlsDatabase.bypass_enabled?(connection)
      ActiveSupport::IsolatedExecutionState[STATE_KEY] = Context.new(company_id, mode)
      connection.with_tenant_settings(bypass ? nil : company_id, bypass ? "system" : mode) { yield }
    ensure
      ActiveSupport::IsolatedExecutionState.delete(STATE_KEY)
    end
  end
  private_class_method :enter

  def self.enter_isolated(mode, settings, rls_mode: "")
    context = Context.new(nil, mode, settings)
    if (active = current)
      return yield if active == context

      raise ConflictingContextError, "Cannot change tenant scope inside an active scope"
    end

    ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
      ActiveSupport::IsolatedExecutionState[STATE_KEY] = context
      connection.with_tenant_settings(nil, rls_mode, settings) { yield }
    ensure
      ActiveSupport::IsolatedExecutionState.delete(STATE_KEY)
    end
  end
  private_class_method :enter_isolated

  # A Payroll scope short-circuits while the guard is off, so it checks for an
  # active Tax or Website scope first rather than silently running inside it.
  def self.refuse_inside_isolated_scope!
    return unless current&.isolated?

    raise ConflictingContextError, "Cannot enter a Payroll scope inside a Tax or Website scope"
  end
  private_class_method :refuse_inside_isolated_scope!

  def self.isolated_settings(**values)
    unknown = values.keys - ISOLATED_SETTING_KEYS.keys
    raise ArgumentError, "Unknown isolated settings: #{unknown.join(', ')}" if unknown.any?

    ISOLATED_SETTING_KEYS.keys.map { |key| values.fetch(key, "").to_s }.freeze
  end
  private_class_method :isolated_settings

  def self.positive_id!(value, label)
    id = value.to_s
    raise ArgumentError, "TenantScope requires a positive #{label} ID" unless id.match?(POSITIVE_ID) && id.to_i <= 2**63 - 1

    id
  end
  private_class_method :positive_id!

  def self.actor_type(actor)
    actor.is_a?(String) || actor.is_a?(Symbol) ? actor.to_s : actor.class.name
  end
  private_class_method :actor_type
end
