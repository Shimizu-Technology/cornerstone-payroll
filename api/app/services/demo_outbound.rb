# frozen_string_literal: true

require "digest"
require "set"

# Outbound containment for demo companies. A demo company may email or invite
# only addresses listed for it: the exact addresses in DEMO_EMAIL_ALLOWLIST
# (private configuration, comma separated, every demo) and the demo's own
# list (Settings → Demo access, DemoAccess). Every client or employee-app
# login on a demo needs a listed address, so its logins are covered too; an
# address that only appears on a demo employee or contact record never is.
# Addresses are compared after strip + downcase only, so plus-addressed
# aliases (name+tag@domain) are distinct entries.
#
# Senders check at issue or enqueue and again right before delivery. Inside
# DemoOutbound.scoped(company) the mail and Clerk transports filter the final
# recipients as well, which also covers stale queued jobs and retries. A
# refused recipient is dropped silently, logged without the address and
# audited; nothing is sent to it.
#
# A demo organization (organizations.demo, #970) is held to the same
# allow-list for everything sent on its behalf, company or not:
# organization_permit?, permit?(organization:) and scoped(organization:).
# A refusal on a Tax surface (a channel starting with "tax_") is recorded only
# in tax_audit_logs, never in Payroll's audit_logs.
module DemoOutbound
  ENV_KEY = "DEMO_EMAIL_ALLOWLIST"
  SUBJECT_PREFIX = "[Demo]"
  # Reserved names (RFC 2606) never deliver, so a demo record may hold them.
  NON_DELIVERING_DOMAIN = /\.(example|test|invalid)\z/
  SCOPE_KEY = :demo_outbound_company_id
  ORGANIZATION_SCOPE_KEY = :demo_outbound_organization_id
  CHANNEL_KEY = :demo_outbound_channel
  TAX_CHANNEL_PREFIX = "tax_"
  # Employee app mail and sign-up steps. For a demo these go out only while
  # that demo's employee app is on, so the demo kill switch (M4-9d), which
  # turns it off, also stops every queued or retried employee notification.
  EMPLOYEE_CHANNELS = %w[
    employee_link_invite employee_link_claim employee_link_activation employee_link_bind
    employee_link_activation_notice employee_tax_form_notice employee_pay_stub_notice employee_portal_notification
    employee_delivery_consent_withdrawal employee_statement_link employee_w4_request
  ].freeze

  module_function

  def normalize(email)
    email.to_s.strip.downcase.presence
  end

  def allowlist
    ENV.fetch(ENV_KEY, "").split(",").filter_map { |entry| normalize(entry) }.to_set
  end

  # On the server's list (DEMO_EMAIL_ALLOWLIST), which applies to every demo.
  def allowed?(email)
    address = normalize(email)
    address.present? && allowlist.include?(address)
  end

  # On the server's list or this demo company's own list. Strictly per-company
  # so removing an address from a demo company always cuts off its logins and
  # email even inside a demo organization. False for a live company: callers
  # decide on demo containment first.
  def listed?(company, email)
    return false if normalize(email).nil?
    return true if allowed?(email)

    company&.demo? == true && DemoEmailApproval.approved?(company_id: company.id, email: email)
  end

  # On the server's list or this demo organization's own approved list.
  def organization_listed?(organization, email)
    return false if normalize(email).nil?
    return true if allowed?(email)

    demo_organization?(organization) && DemoOrganizationEmailApproval.approved?(organization_id: organization.id, email: email)
  end

  # Scoped refusal copy: organization-scoped refusals name the organization,
  # while company-scoped refusals name the client.
  def refused_message(company: nil, organization: nil)
    return Organization::DEMO_RECIPIENT_REFUSED_MESSAGE if company.nil? && demo_organization?(organization)

    Company::DEMO_RECIPIENT_REFUSED_MESSAGE
  end

  # A demo contact may hold a listed address or a reserved, non-delivering
  # one. Live companies are not affected.
  def contact_email_allowed?(company, email)
    return true unless company&.demo? || company&.organization&.demo?

    address = normalize(email)
    address.nil? || listed?(company, address) || organization_listed?(company&.organization, address) ||
      address.split("@", 2).last.to_s.match?(NON_DELIVERING_DOMAIN)
  end

  def demo_organization?(organization)
    organization.is_a?(Organization) && organization.demo?
  end

  def demo_organization_for(user)
    organization = user&.organization
    organization if demo_organization?(organization)
  end

  def tax_channel?(channel)
    channel.to_s.start_with?(TAX_CHANNEL_PREFIX)
  end

  # Whether a demo organization would refuse this address, for saying so
  # before anything is sent. Unlike organization_permit?, it records nothing.
  def organization_refuses?(organization:, email:)
    demo_organization?(organization) && !organization_listed?(organization, email)
  end

  # True when the recipient may be contacted on this organization's behalf:
  # always for a live organization, an allow-listed or demo-org-approved
  # address for a demo organization, or a demo-company-listed address when
  # targeting a demo company in that organization. A refusal is logged and
  # audited, and the caller must not send.
  def organization_permit?(organization:, email:, channel:, user: nil, company: nil)
    return true unless organization_refuses?(organization: organization, email: email)
    return true if company&.demo? && company.organization_id == organization.id && listed?(company, email)

    refuse!(company: nil, organization: organization, email: email, channel: channel, user: user)
    false
  end

  # True when the recipient may be contacted for this company. A refusal is
  # logged and audited, and the caller must not send.
  def permit?(company:, email:, channel:, user: nil, organization: nil)
    # A standalone tax_only login has no company, so its own organization counts.
    organization ||= company&.organization || user&.organization
    demo = company&.demo? ? company : demo_company_for(user)
    return false unless organization_permit?(organization: organization, email: email, channel: channel, user: user, company: demo)
    return true unless demo_target?(company, user)

    if EMPLOYEE_CHANNELS.include?(channel.to_s) && !employee_app_open?(demo)
      refuse!(company: company || demo, email: email, channel: channel, user: user, reason: "employee_app_off")
      return false
    end
    return true if listed?(demo, email)

    refuse!(company: company || demo, email: email, channel: channel, user: user)
    false
  end

  # Allowed recipients only; each dropped one is refused as above.
  def filter(company:, emails:, channel:)
    Array(emails).flatten.compact.select { |email| permit?(company: company, email: email, channel: channel) }
  end

  # A login belongs to a demo when its home company is a demo, or when a
  # non-staff login is linked or assigned to one. Firm staff who merely work
  # on a demo keep their ordinary mail.
  def demo_user?(user)
    !demo_company_for(user).nil?
  end

  def demo_company_for(user)
    return if user.nil?
    return user.company if user.company&.demo?
    return if user.staff_member?

    # Read-only: which demo company, if any, a login is attached to. Callers
    # run in requests, jobs and binding paths with or without a tenant scope.
    outside_scope(-> { TenantScope.as_system(reason: "Find the demo company a login belongs to") { demo_company_lookup(user) } }) { demo_company_lookup(user) }
  end

  # Only current ties count: an expired assignment or an inactive demo
  # company never makes a login a demo login.
  def demo_company_lookup(user)
    demo = Company.demo.active
    demo.where(id: EmployeeAccountLink.where(user_id: user.id).select(:company_id))
      .or(demo.where(id: CompanyAssignment.active_access.where(user_id: user.id).select(:company_id))).order(:id).first
  end

  # Enters a scope only when none is active; scopes never nest.
  def outside_scope(enter)
    TenantScope.current ? yield : enter.call
  end

  def demo_target?(company, user)
    company&.demo? || demo_user?(user)
  end

  # Marks the code inside the block as sending for this company (or, with
  # organization:, for that organization), so the transports filter the final
  # recipients too. A company in a demo organization is scoped to the
  # organization. A nested scope for a non-demo company keeps an outer demo
  # scope. With an employee channel, the transport also rechecks, right
  # before sending, that the demo's employee app is still on (the demo kill
  # switch may have run since enqueue).
  def scoped(company, channel: nil, organization: nil)
    previous = Thread.current[SCOPE_KEY]
    previous_organization = Thread.current[ORGANIZATION_SCOPE_KEY]
    previous_channel = Thread.current[CHANNEL_KEY]
    organization ||= company&.organization
    if company&.demo?
      Thread.current[SCOPE_KEY] = company.id
      Thread.current[CHANNEL_KEY] = channel&.to_s
    end
    if demo_organization?(organization)
      Thread.current[ORGANIZATION_SCOPE_KEY] = organization.id
      Thread.current[CHANNEL_KEY] = channel&.to_s
    end
    yield
  ensure
    Thread.current[SCOPE_KEY] = previous
    Thread.current[ORGANIZATION_SCOPE_KEY] = previous_organization
    Thread.current[CHANNEL_KEY] = previous_channel
  end

  def scope_company
    id = Thread.current[SCOPE_KEY]
    id && Company.find_by(id: id)
  end

  def scope_organization
    id = Thread.current[ORGANIZATION_SCOPE_KEY]
    id && Organization.find_by(id: id)
  end

  # Transport check: the payload with only allowed recipients, or nil when
  # none remain (the caller then sends nothing).
  def filter_payload(payload)
    company = scope_company
    organization = scope_organization
    return payload unless company || organization

    filtered = payload.dup
    %i[to cc bcc].each do |key|
      # Symbol and string keys are combined, so neither can slip past.
      values = [ filtered.delete(key), filtered.delete(key.to_s) ].flatten.compact
      next if values.empty?

      channel = Thread.current[CHANNEL_KEY] || "mail_transport"
      kept = Array(values).flatten.compact.select do |email|
        permit?(company: company, organization: organization, email: email, channel: channel)
      end.uniq
      filtered[key] = kept if kept.any?
    end
    # A demo never puts an unlisted address in Reply-To.
    reply_to = [ filtered.delete(:reply_to), filtered.delete("reply_to") ].flatten.compact.select do |email|
      if company
        listed?(company, email)
      else
        organization_listed?(organization, email)
      end
    end.uniq
    filtered[:reply_to] = reply_to if reply_to.any?
    return nil unless Array(filtered[:to]).any?

    # D-3: every demo email carries a "[Demo]" subject prefix. Idempotent so
    # nested transports (PortalNotifications::Transport -> StagingMailTransport)
    # never double-prefix.
    subject = filtered.key?(:subject) ? filtered.delete(:subject) : filtered.delete("subject")
    filtered[:subject] = mark_subject(subject) unless subject.nil?
    filtered
  end

  def mark_subject(subject)
    text = subject.to_s
    return SUBJECT_PREFIX if text.strip.empty?
    return text if text.lstrip.match?(/\A\[demo\](?:\s|\z)/i)

    "#{SUBJECT_PREFIX} #{text.lstrip}"
  end

  # Fails closed: an unreadable profile counts as off.
  def employee_app_open?(company)
    return false unless company

    CompanyFeatures.for(company).employee_portal_enabled?
  rescue StandardError => error
    Rails.logger.warn("[DemoOutbound] employee app state unavailable: #{error.class}")
    false
  end

  def refuse!(company:, email:, channel:, user: nil, reason: nil, organization: nil)
    address = normalize(email)
    domain = address&.split("@", 2)&.last
    digest = address && Digest::SHA256.hexdigest(address)
    organization ||= company&.organization
    scope = company ? "company_id=#{company.id}" : "company_id= organization_id=#{organization&.id}"
    Rails.logger.info("[DemoOutbound] refused channel=#{channel} #{scope} domain=#{domain}")
    # A local production copy's decision log (inert elsewhere).
    if LocalDeployment::MailEvents.enabled?
      LocalDeployment::MailEvents.record("suppressed", recipient: address, reason: reason || "not_on_demo_list",
        channel: channel, company_id: company&.id)
    end
    if tax_channel?(channel)
      return refuse_tax!(organization: organization, channel: channel, domain: domain, digest: digest, user: user, reason: reason)
    end
    return refuse_organization!(organization: organization, channel: channel, domain: domain, digest: digest, user: user) unless company

    actor = Current.actor || AuditActor.system_job(name)
    # Senders run in requests, jobs and system sweeps; the refusal is always
    # recorded under the demo company's own tenant scope.
    record = lambda do
      Current.set(domain_audit_recorded: nil) do
        AuditLog.record!(actor: actor, organization_id: company.organization_id, company_id: company.id,
          action: "outbound#recipient_refused", record_type: "Company", record_id: company.id,
          metadata: { channel: channel, recipient_domain: domain, recipient_digest: digest, user_id: user&.id }
            .merge(reason ? { reason: reason } : {}),
          event_category: "security")
      end
    end
    outside_scope(-> { TenantScope.with_company(company.id) { record.call } }) { record.call }
  rescue StandardError => error
    # The refusal stands even if its audit row cannot be written.
    Rails.logger.error("[DemoOutbound] refusal audit failed: #{error.class}")
    AuditLogFailure.report(error, doing: "Writing an activity log entry", action: "outbound#recipient_refused")
  end

  # A demo organization's refusal with no company: an organization security
  # event, recorded in system mode. Inside a company's tenant scope, which
  # can't be left and only writes that company's rows (#1372), it is recorded
  # under that company when it belongs to the organization. The insert runs
  # in a savepoint, so a failed audit never aborts the sender's transaction.
  def refuse_organization!(organization:, channel:, domain:, digest:, user:)
    return unless organization

    context = TenantScope.current
    company_id = context.company_id.to_i if context&.mode == "company"
    if company_id && !Company.exists?(id: company_id, organization_id: organization.id)
      Rails.logger.error("[DemoOutbound] refusal audit skipped: company scope outside organization_id=#{organization.id}")
      return
    end
    actor = Current.actor || AuditActor.system_job(name)
    record = lambda do
      Current.set(domain_audit_recorded: nil) do
        AuditLog.transaction(requires_new: true) do
          AuditLog.record!(actor: actor, organization_id: organization.id, company_id: company_id,
            action: "outbound#recipient_refused", record_type: "Organization", record_id: organization.id,
            metadata: { channel: channel, recipient_domain: domain, recipient_digest: digest, user_id: user&.id, scope: "organization" },
            event_category: "security")
        end
      end
    end
    outside_scope(-> { TenantScope.as_system(reason: "Record a demo organization outbound refusal") { record.call } }) { record.call }
  rescue StandardError => error
    Rails.logger.error("[DemoOutbound] refusal audit failed: #{error.class}")
    AuditLogFailure.report(error, doing: "Writing an activity log entry", action: "outbound#recipient_refused")
  end

  # A Tax surface's refusal goes only to tax_audit_logs, as a denied security
  # entry, so a taxpayer's address never reaches Payroll's audit_logs. It
  # works before or inside the sender's Tax scope (tax_audit_log_append
  # decides what that scope may write). The actor is whoever is sending; the
  # recipient login, if any, is recorded as user_id like refuse!.
  def refuse_tax!(organization:, channel:, domain:, digest:, user:, reason:)
    actor = Current.real_user || Current.user
    TaxAuditLog.append!(
      organization_id: organization&.id,
      actor_type: actor.is_a?(User) ? "staff" : "system",
      actor_user_id: (actor.id if actor.is_a?(User)),
      actor_label: (name unless actor.is_a?(User)),
      event_category: "security",
      action: "outbound#recipient_refused",
      outcome: "denied",
      request_id: Current.request_id,
      metadata: { channel: channel, recipient_domain: domain, recipient_digest: digest, user_id: user&.id, reason: reason }.compact
    )
  rescue StandardError => error
    Rails.logger.error("[DemoOutbound] Tax refusal audit failed: #{error.class}")
    AuditLogFailure.report(error, doing: "Writing an activity log entry", action: "outbound#recipient_refused")
  end
end
