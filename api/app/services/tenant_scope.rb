# frozen_string_literal: true

require Rails.root.join("lib/rls_connection")

class TenantScope
  class MissingContextError < StandardError; end
  class ConflictingContextError < StandardError; end

  # isolated holds RlsConnection::ISOLATED_SETTINGS values for a Tax or
  # Website scope, and nil for a Payroll scope. link_id records the acting
  # TaxClientAccountLink ID inside a Tax Client Portal scope (#983).
  Context = Data.define(:company_id, :mode, :isolated, :link_id) do
    def initialize(company_id:, mode:, isolated: nil, link_id: nil)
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
  PORTAL_LINK_SETTING = ISOLATED_SETTING_KEYS.keys.index(:tax_portal_link_id)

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

  # link_id also sets app.tax_portal_link_id, which pins the portal's
  # tax_client_account_links UPDATE policy to the acting link (#984).
  def self.with_tax_portal(organization_id, tax_client_id, link_id: nil, &)
    resolved_link_id = link_id.nil? ? nil : positive_id!(link_id, "tax portal link").to_i
    settings = isolated_settings(
      organization_id: positive_id!(organization_id, "organization"), tax_scope: "portal",
      tax_client_id: positive_id!(tax_client_id, "tax client"), tax_portal_link_id: resolved_link_id.to_s
    )
    enter_isolated("tax_portal", settings, link_id: resolved_link_id, &)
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
  #
  # Every entry first appends a tax_audit_logs row with the actor, reason,
  # organization_id (only recorded; the scope still sees every organization)
  # and metadata (#969). If that write fails the block never runs. The write
  # runs in its own savepoint, so inside an enclosing transaction it commits
  # or rolls back with that transaction, like the block's own writes.
  def self.as_tax_system(reason:, actor:, organization_id: nil, action: "tax_system_scope", metadata: {}, &)
    raise ArgumentError, "TenantScope requires a Tax system reason" if reason.blank?
    raise ArgumentError, "TenantScope requires a Tax system actor" if actor.blank?
    raise ArgumentError, "TenantScope requires a Tax system action" if action.blank?
    raise ArgumentError, "TenantScope requires a saved Tax system actor" if actor.is_a?(User) && actor.id.blank?

    organization_id = positive_id!(organization_id, "organization") unless organization_id.nil?
    enter_isolated("tax_system", isolated_settings(tax_scope: "system"), rls_mode: "tax_system") do
      TaxAuditLog.append!(
        organization_id: organization_id, event_category: "system_scope", action: action, outcome: "success",
        reason: reason, request_id: Current.request_id, metadata: metadata, **tax_system_audit_actor(actor)
      )
      PayrollTelemetry.log(:info, "tax_system_scope", reason: reason, actor_type: actor_type(actor),
        actor_id: actor.try(:id), request_id: Current.request_id)
      yield
    end
  end

  # Website scopes (#986). Like Tax scopes, they always lease their settings
  # whether or not RlsContextGuard is enabled, never consult the kill switch,
  # and NEVER set app.current_company_id so every Payroll company-scoped and
  # organization-scoped table fails closed at the database level inside every
  # Website scope (company sites use the dedicated app.website_company_id GUC).
  def self.with_website_org(organization_id, &)
    settings = isolated_settings(
      organization_id: positive_id!(organization_id, "organization"),
      website_org_scope: "true"
    )
    enter_isolated("website_org", settings, &)
  end

  def self.with_website_company(organization_id, company_id, &)
    org_id = positive_id!(organization_id, "organization")
    comp_id = positive_id!(company_id, "company")
    settings = isolated_settings(
      organization_id: org_id,
      website_company_id: comp_id,
      website_company_scope: "true"
    )
    enter_isolated("website_company", settings, &)
  end

  def self.with_website_public_write(tenant_site_id, &)
    settings = isolated_settings(website_public_site_id: positive_id!(tenant_site_id, "tenant site"))
    enter_isolated("website_public_write", settings, &)
  end

  # Sets app.rls_mode = 'website_system' with app.website_scope = 'system', the
  # only combination Website system policies accept. Plain Payroll as_system
  # ('system') and Tax as_tax_system ('tax_system') never match Website tables,
  # and Payroll/Tax tables fail closed inside this scope. Every entry writes a
  # mandatory website_audit_logs row via website_audit_log_append before yielding.
  def self.as_website_system(reason:, actor:, organization_id:, company_id: nil, action: "website_system_scope", metadata: {}, &)
    raise ArgumentError, "TenantScope requires a Website system reason" if reason.blank?
    raise ArgumentError, "TenantScope requires a Website system actor" if actor.blank?
    raise ArgumentError, "TenantScope requires a Website system action" if action.blank?
    raise ArgumentError, "TenantScope requires a saved Website system actor" if actor.is_a?(User) && actor.id.blank?

    org_id = positive_id!(organization_id, "organization")
    comp_id = company_id.nil? ? nil : positive_id!(company_id, "company")
    enter_isolated("website_system", isolated_settings(website_scope: "system"), rls_mode: "website_system") do
      WebsiteAuditLog.append!(
        organization_id: org_id,
        company_id: comp_id,
        event_category: "system_scope",
        action: action,
        outcome: "success",
        reason: reason,
        request_id: Current.request_id,
        metadata: metadata,
        **website_system_audit_actor(actor)
      )
      PayrollTelemetry.log(:info, "website_system_scope", reason: reason, actor_type: actor_type(actor),
        actor_id: actor.try(:id), organization_id: org_id.to_i, company_id: comp_id&.to_i, request_id: Current.request_id)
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

  def self.enter_isolated(mode, settings, rls_mode: "", link_id: nil)
    context = Context.new(nil, mode, settings, link_id)
    if (active = current)
      # A nested portal scope without a link_id runs inside the acting link's.
      inherited = context.link_id.nil? && active.isolated && settings[PORTAL_LINK_SETTING].empty?
      active_settings = inherited ? active.isolated.dup.tap { |values| values[PORTAL_LINK_SETTING] = "" } : active.isolated
      same_scope = active.company_id == context.company_id && active.mode == context.mode &&
        active_settings == context.isolated &&
        (context.link_id.nil? || active.link_id == context.link_id)
      return yield if same_scope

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

  # A User is recorded by id; any other actor (a job or task name, or a
  # record) by a label.
  def self.tax_system_audit_actor(actor)
    return { actor_type: "staff", actor_user_id: actor.id } if actor.is_a?(User)

    label = actor.is_a?(String) || actor.is_a?(Symbol) ? actor.to_s : [ actor.class.name, actor.try(:id) ].compact.join("#")
    { actor_type: "system", actor_label: label }
  end
  private_class_method :tax_system_audit_actor

  def self.website_system_audit_actor(actor)
    if actor.is_a?(User)
      return { actor_type: actor.client? ? "client" : "staff", actor_user_id: actor.id }
    end

    label = actor.is_a?(String) || actor.is_a?(Symbol) ? actor.to_s : [ actor.class.name, actor.try(:id) ].compact.join("#")
    { actor_type: "system", actor_label: label }
  end
  private_class_method :website_system_audit_actor
end
