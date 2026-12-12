# frozen_string_literal: true

# For a Tax Client Portal controller whose action, after checking the acting
# link's authority inside the portal scope, must touch account links the
# portal scope can't (it reads active links only and may update just the
# acting link's notification_preference, trigger-guarded since #984, so a
# compromised portal request never activates a pending link): listing every
# link, or revoking one (#985, p3.04).
#
# The action calls after_portal_scope { ... } and returns. Once
# TenantScope.with_tax_portal has closed (scopes never nest), the block runs
# in TaxPortal::ActingLinkAuthority.within, the Tax system scope audited as
# this acting link, and renders the response. It never runs when the action
# already rendered (a refusal), so an unauthorized or view-only request never
# leaves the portal scope.
module TaxPortalLinkSystemStep
  extend ActiveSupport::Concern

  private

  def after_portal_scope(&step)
    raise ArgumentError, "after_portal_scope was already called for this action" if @portal_link_system_step

    @portal_link_system_step = step
  end

  # The step renders, so the implicit 204 an action without a render gets
  # never comes first.
  def default_render
    super unless @portal_link_system_step
  end

  def with_tax_portal_scope(&)
    super
    step = @portal_link_system_step
    @portal_link_system_step = nil
    return if step.nil? || performed?

    ::TaxPortal::ActingLinkAuthority.within(current_portal_link, action: tax_audit_action, &step)
  end
end
