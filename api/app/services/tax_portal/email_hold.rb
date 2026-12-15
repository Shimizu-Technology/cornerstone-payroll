# frozen_string_literal: true

module TaxPortal
  # The Tax-only hold on client-portal email (#1313), independent of the
  # deployment-wide PORTAL_EMAIL_NOTIFICATIONS_ENABLED flag, so a Tax firm's
  # cutover can hold its invitations without skipping Payroll, Employee, W-9
  # or Website notifications for the other firms on the deployment.
  #
  # Fail closed: every organization, live or demo, is held unless its ID is
  # listed in TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS (comma-separated
  # positive integers, e.g. "1" or "1,3"). An unset or blank value holds all
  # of them, and so does any malformed entry ("1,", "*", "all", "01"): the
  # list is never partly read. A released demo organization still reaches
  # only DemoOutbound's allow-list.
  #
  # Status and audit entries carry IDs and reason codes only, never the raw
  # variable, an address or a token.
  #
  #   TaxPortal::EmailHold.status_for(organization)
  #   # => { organization_id: 1, held: true, released: false, reason: "env_unset" }
  module EmailHold
    ENV_KEY = "TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"
    ID_FORMAT = /\A[1-9][0-9]*\z/

    module_function

    def held?(organization)
      reason_for(organization) != "released"
    end

    def released?(organization)
      !held?(organization)
    end

    def status_for(organization)
      reason = reason_for(organization)
      { organization_id: (organization.id if saved?(organization)), held: reason != "released",
        released: reason == "released", reason: reason }
    end

    # env_unset, invalid_configuration, missing_organization,
    # organization_not_released or released.
    def reason_for(organization)
      ids = released_ids
      return "env_unset" if ids == :unset
      return "invalid_configuration" if ids == :invalid
      return "missing_organization" unless saved?(organization)

      ids.include?(organization.id) ? "released" : "organization_not_released"
    end

    # A set of IDs, :unset, or :invalid when any entry is malformed.
    def released_ids
      raw = ENV.fetch(ENV_KEY, nil).to_s
      return :unset if raw.strip.empty?

      segments = raw.split(",", -1).map(&:strip)
      return :invalid unless segments.all? { |segment| segment.match?(ID_FORMAT) }

      segments.to_set { |segment| Integer(segment, 10) }
    end

    # Records the held email as a denied security entry in tax_audit_logs and
    # logs it. Like DemoOutbound's Tax refusals it works before or inside the
    # sender's Tax scope, and a failed audit write is logged without undoing
    # the hold: the caller must not send either way.
    def audit_held!(organization:, action:, actor: nil, resource_type: nil, resource_id: nil, tax_client_id: nil,
                    channel: nil)
      organization_id = (organization.id if saved?(organization))
      reason = reason_for(organization)
      PayrollTelemetry.log(:warn, action, organization_id: organization_id, reason: reason, channel: channel)
      staff = actor.is_a?(User)
      TaxAuditLog.append!(
        organization_id: organization_id, actor_type: staff ? "staff" : "system", actor_user_id: (actor.id if staff),
        actor_label: (name unless staff), event_category: "security", action: action, outcome: "denied",
        resource_type: resource_type, resource_id: resource_id, tax_client_id: tax_client_id,
        request_id: Current.request_id, metadata: { channel: channel, reason: reason, env_key: ENV_KEY }
      )
    rescue StandardError => error
      PayrollTelemetry.log(:error, "#{action}_audit_failed", organization_id: organization_id, error_class: error.class.name)
      nil
    end

    def saved?(organization)
      organization.is_a?(Organization) && organization.persisted? && organization.id.present?
    end
  end
end
