# frozen_string_literal: true

module TaxMigration
  # Invites migrated portal clients to the Tax Client Portal (p4.06, #998).
  #
  # The Phase 4 migration stages each legacy portal login as an invited, self
  # TaxClientAccountLink with no token (LegacyUsers#stage_clients!); it is
  # never linked to a login by email. This campaign issues each of those links
  # a fresh single-use invitation through TaxPortal::StaffPortalAccessService,
  # which converts the staged link in place (no second link), and emails the
  # invite URL (TaxPortal::InviteEmail).
  #
  # dry_run: true (the default) only counts: no link changes, no email, no
  # audit entry. dry_run: false sends. Both refuse unless:
  # - the organization is saved and active;
  # - the isolated Tax runtime verifies (fail closed);
  # - actor holds an active Tax admin grant in the organization;
  # - org.tax_practice.client_portal is on.
  # Sending also refuses while the organization's Tax client-portal email is
  # held (TaxPortal::EmailHold, audited; a dry run still counts and reports
  # email_held), and unless portal email delivery is configured and the
  # firm has a portal host label, and, for a live (non-demo) organization,
  # unless it has an active tax_practice_counsel compliance clearance and the
  # caller passes confirm_live_onboarding: true. In a demo organization every
  # recipient must be on the demo allow-list; DemoOutbound refuses and audits
  # the rest.
  #
  # The Report and the summary audit entry hold counts and IDs only: never an
  # email address or an invite token.
  #
  #   TaxMigration::PortalOnboardingCampaign.new(organization:, actor:).run!                 # dry run
  #   TaxMigration::PortalOnboardingCampaign.new(organization:, actor:, dry_run: false,
  #     confirm_live_onboarding: true).run!
  class PortalOnboardingCampaign
    ACTION = "tax_portal_onboarding_campaign"
    LINK_ACTION = "tax_portal_onboarding_campaign#invite"
    DELIVERED = %w[sent captured].freeze

    # preview: [{ link_id:, tax_client_id:, outcome:, delivery: }] in link
    # order. outcome is invited, or email_failed when the invitation was
    # issued but its email wasn't sent (delivery: failed or skipped).
    # email_held: whether TaxPortal::EmailHold holds this organization's email.
    Report = Data.define(:organization_id, :dry_run, :email_held, :counts, :preview) do
      def to_h
        { "organization_id" => organization_id, "dry_run" => dry_run, "email_held" => email_held, "counts" => counts,
          "preview" => preview }
      end
    end

    def self.client_portal_on?(organization)
      sql = ActiveRecord::Base.sanitize_sql_array([
        "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
        OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY, organization.id
      ])
      ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
    end

    def initialize(organization:, actor:, dry_run: true, confirm_live_onboarding: false, expires_in_days: nil, limit: nil)
      @organization = organization
      @actor = actor
      @dry_run = dry_run != false
      @confirm_live_onboarding = confirm_live_onboarding == true
      @expires_in_days = expires_in_days
      @limit = limit
    end

    def run!
      refuse_unless_ready!
      Current.set(user: @actor) do
        candidates = staged_links
        classified = candidates.map { |link| [ link, classify(link) ] }
        preview = []
        counts = Hash.new(0)
        counts["staged"] = candidates.size
        invitations = @dry_run ? {} : invite!(classified.select { |_, outcome| outcome == "ready" }.map(&:first))
        deliveries = invitations.filter_map do |link_id, (outcome, link, raw_token)|
          next unless outcome == "invited"

          [ link_id, TaxPortal::InviteEmail.deliver(organization: @organization, link: link, raw_token: raw_token).to_s ]
        end.to_h
        classified.each do |link, outcome|
          outcome = invitations.fetch(link.id, [ "invite_failed" ]).first if outcome == "ready" && !@dry_run
          counts[outcome] += 1
          row = { link_id: link.id, tax_client_id: link.tax_client_id, outcome: outcome }
          if (delivery = deliveries[link.id])
            counts["email_#{delivery}"] += 1
            # The link holds a live invitation either way; one that never
            # reached its inbox is named so staff can resend it.
            row[:outcome] = "email_failed" unless DELIVERED.include?(delivery)
            row[:delivery] = delivery
          end
          preview << row
        end
        report = Report.new(organization_id: @organization.id, dry_run: @dry_run,
          email_held: TaxPortal::EmailHold.held?(@organization), counts: counts.sort.to_h, preview: preview)
        audit_summary!(report) unless @dry_run
        PayrollTelemetry.log(:info, ACTION, organization_id: @organization.id, dry_run: @dry_run, counts: report.counts)
        report
      end
    end

    private

    # Staged, tokenless self links, oldest first, read in the Tax staff scope.
    def staged_links
      TenantScope.with_tax_staff(@organization.id) do
        scope = TaxClientAccountLink.for_organization(@organization).invited
          .where(relationship: "self", invite_token_digest: nil, invite_expires_at: nil).order(:id)
        scope = scope.limit(Integer(@limit)) if @limit
        TaxClientAccountLink.uncached { scope.to_a }
      end
    end

    # ready, no_email, or recipient_refused (a demo organization's address
    # that isn't allow-listed). A dry run checks the list without auditing;
    # a send goes through DemoOutbound, which records each refusal.
    def classify(link)
      return "no_email" if link.invited_email.blank?
      return "ready" unless DemoOutbound.demo_organization?(@organization)

      permitted = if @dry_run
        DemoOutbound.organization_listed?(@organization, link.invited_email)
      else
        DemoOutbound.organization_permit?(organization: @organization, email: link.invited_email,
          channel: TaxPortal::InviteEmail::CHANNEL, user: @actor)
      end
      permitted ? "ready" : "recipient_refused"
    end

    # link_id => [outcome, link, raw_token]. Each link converts in its own
    # transaction with its own audit entry, so one refusal or error never
    # undoes another client's invitation.
    def invite!(links)
      TenantScope.with_tax_staff(@organization.id) do
        links.to_h { |staged| [ staged.id, invite_one(staged) ] }
      end
    end

    # [outcome, link, raw_token]. Any error rolls back only this link's
    # transaction, so invitations already committed still get their email
    # and their row in the report.
    def invite_one(staged)
      result = nil
      TaxClientAccountLink.transaction(requires_new: true) do
        client = TaxClient.for_organization(@organization).find(staged.tax_client_id)
        invitation = TaxPortal::StaffPortalAccessService.new(organization: @organization, tax_client: client, actor: @actor)
          .invite({ relationship: "self", invited_email: staged.invited_email, expires_in_days: @expires_in_days })
        if invitation.is_a?(TaxPortal::StaffPortalAccessService::Refusal)
          result = [ "invite_refused", staged, nil ]
          raise ActiveRecord::Rollback
        end
        unless invitation.link.id == staged.id
          result = [ "invite_failed", staged, nil ]
          raise ActiveRecord::Rollback
        end

        audit_link!(invitation.link)
        result = [ "invited", invitation.link, invitation.raw_token ]
      end
      result
    rescue StandardError => error
      PayrollTelemetry.log(:error, "#{ACTION}_link_failed", organization_id: @organization.id, link_id: staged.id,
        error_class: error.class.name)
      [ "invite_failed", staged, nil ]
    end

    def audit_link!(link)
      TaxAuditLog.append!(
        organization_id: @organization.id, actor_type: "staff", actor_user_id: @actor.id, event_category: "mutation",
        action: LINK_ACTION, outcome: "success", resource_type: "TaxClientAccountLink", resource_id: link.id.to_s,
        tax_client_id: link.tax_client_id, request_id: Current.request_id,
        metadata: { relationship: link.relationship, basis: link.authorization_basis, invited: true,
                    invite_expires_at: link.invite_expires_at&.iso8601 }
      )
    end

    def audit_summary!(report)
      TenantScope.with_tax_staff(@organization.id) do
        TaxAuditLog.append!(
          organization_id: @organization.id, actor_type: "staff", actor_user_id: @actor.id, event_category: "mutation",
          action: ACTION, outcome: "success", request_id: Current.request_id,
          metadata: { counts: report.counts, demo: @organization.demo? }
        )
      end
    end

    def refuse_unless_ready!
      unless @organization.is_a?(Organization) && @organization.persisted?
        raise Refused, "Portal onboarding needs a saved organization"
      end

      @organization.reload
      raise Refused, "Portal onboarding needs an active organization" unless @organization.active?
      raise Refused, "Portal onboarding needs a saved operator user" unless @actor.is_a?(User) && @actor.persisted?
      unless @limit.nil? || (@limit.is_a?(Integer) && @limit.positive?)
        raise Refused, "limit must be a positive whole number"
      end

      begin
        RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
      rescue RlsDatabase::IsolatedRuntimeNotReadyError => error
        raise Refused, "The isolated Tax runtime isn't ready: #{error.message}"
      end
      grant = TaxStaffAccessGrant.lookup_active(user_id: @actor.id, organization_id: @organization.id)
      raise Refused, "Portal onboarding needs an active Tax admin grant in this organization" unless grant&.admin?
      raise Refused, "Turn on org.tax_practice.client_portal first" unless self.class.client_portal_on?(@organization)
      return if @dry_run

      if TaxPortal::EmailHold.held?(@organization)
        TaxPortal::EmailHold.audit_held!(organization: @organization, action: "#{ACTION}#held", actor: @actor,
          channel: TaxPortal::InviteEmail::CHANNEL)
        raise Refused, "Tax client portal email is on hold for this organization"
      end
      raise Refused, "Portal email delivery isn't configured" unless TaxPortal::InviteEmail.delivery_configured?
      unless TaxPortalOriginRegistry.portal_origin(@organization.portal_host_label)
        raise Refused, "The firm needs a portal host label before invitations go out"
      end
      return if @organization.demo?

      cleared = TenantScope.as_system(reason: "Check the Tax counsel clearance before portal onboarding") do
        OrganizationComplianceClearance.active_for?(@organization, OrganizationComplianceClearance::TAX_PRACTICE_COUNSEL)
      end
      raise Refused, "A live organization needs an active tax_practice_counsel compliance clearance" unless cleared
      raise Refused, "Pass confirm_live_onboarding: true to invite a live organization's clients" unless @confirm_live_onboarding
    end
  end
end
