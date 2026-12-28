# frozen_string_literal: true

module PortalNotifications
  # Who may be alerted about an event.
  #
  # Staff-side alerts use the client's configured app users and extra addresses.
  # Self-override alerts are restricted to super admins in the client's firm.
  # Client-side alerts go to active portal users. Every check is repeated from fresh
  # records before each send or retry, so removal from the list, deactivation
  # or lost company access stops further sends.
  module Recipients
    STAFF_ROLES = %w[super_admin org_admin admin manager accountant].freeze

    Target = Struct.new(:user, :email, :recipient_source) do
      def key
        user ? "user:#{user.id}" : "email:#{email}"
      end
    end

    class << self
      # Returns [targets, recipient_status].
      def resolve(event, now: Time.current, w2_posting_availability: {})
        return [ [], "no_recipients" ] unless subject_available?(event, now: now, w2_posting_availability: w2_posting_availability) && company_open?(event.company_id)

        targets = case event.audience
        when "staff" then staff_targets(event)
        when "employee" then [ employee_target(event) ].compact
        else client_targets(event)
        end
        return [ targets, "recipients" ] if targets.any?

        if event.audience == "staff" && event.actor_id && !event.super_admin_alert? && event.event_type != "payroll_commit_receipt"
          without_actor = event.dup
          without_actor.actor = nil
          return [ [], "actor_only" ] if staff_targets(without_actor).any? { |target| target.user&.id == event.actor_id }
        end
        [ [], "no_recipients" ]
      end

      # Active identifiable staff rows listed for this company in the same organization.
      def identifiable_staff_recipient_rows(company)
        PortalNotificationRecipient.joins(:user)
          .where(company_id: company.id)
          .merge(User.active.where(organization_id: company.organization_id, role: STAFF_ROLES))
      end

      # Read-only commit-time snapshot of staff notification routing. Preserves
      # the explicit_list vs fallback_staff decision across durable outbox retries
      # without acquiring any user locks or performing any writes.
      def commit_receipt_staff_plan(company)
        explicit_rows = identifiable_staff_recipient_rows(company)
        if explicit_rows.exists?
          {
            "source" => "explicit_list",
            "user_ids" => User.where(id: explicit_rows.select(:user_id)).order(:id).pluck(:id)
          }
        else
          {
            "source" => "fallback_staff",
            "user_ids" => eligible_staff_for(company).map(&:id).sort
          }
        end
      end

      # Staff users who could be ticked for this client: active, same
      # organization, and able to open its portal work.
      def eligible_staff_for(company)
        User.active.where(organization_id: company.organization_id, role: STAFF_ROLES).order(:name, :id).to_a
          .select { |user| staff_can_view_company?(user, company) }
      end

      # nil when the row may still send; otherwise the skip reason.
      def revocation_reason(delivery)
        event = delivery.event
        return "access_revoked" unless company_open?(event.company_id)

        if event.audience == "employee"
          return employee_target(event)&.email == delivery.recipient_email ? nil : "access_revoked"
        end
        if event.exclude_actor_address? && actor_address?(delivery.address, event)
          return "access_revoked"
        end
        if event.event_type == "payroll_commit_receipt"
          return "recipient_removed" if delivery.user_id.nil?

          company = event.company
          case delivery.recipient_source
          when "explicit_list"
            return "recipient_removed" unless listed_user?(company.id, delivery.user_id)
            return "access_revoked" unless identifiable_staff_recipient_rows(company).where(user_id: delivery.user_id).exists?
          when "fallback_staff"
            return "recipient_removed" unless identifiable_staff_recipient_rows(company).none?
            return "access_revoked" unless eligible_user?(delivery.user, event)
            return "recipient_removed" unless eligible_staff_for(company).any? { |user| user.id == delivery.user_id }

            return nil
          else
            return "recipient_removed"
          end

          return eligible_user?(delivery.user, event) ? nil : "access_revoked"
        end
        if event.audience == "staff" && !event.super_admin_alert?
          if delivery.user_id
            listed = event.activation_fallback_user?(delivery.user) ||
              listed_user?(event.company_id, delivery.user_id) || listed_email?(event.company_id, delivery.user&.email)
            return "recipient_removed" unless listed
          else
            return "recipient_removed" unless listed_email?(event.company_id, delivery.recipient_email)

            account_users = account_users_for_email(delivery.recipient_email)
            if account_users.any?
              return nil if account_users.any? { |user| eligible_user?(user, event) }

              same_org = account_users.any? { |user| user.organization_id == event.organization_id }
              return same_org ? "access_revoked" : "foreign_account_suppressed"
            end
          end
        end
        return nil unless delivery.user_id

        eligible_user?(delivery.user, event) ? nil : "access_revoked"
      end

      def account_users_for_email(email)
        PortalNotificationRecipient.matching_users_for_email(email)
      end

      def eligible_account_user_for_email(email, event)
        account_users_for_email(email).find { |user| eligible_user?(user, event) }
      end

      def subject_available?(event, now: Time.current, w2_posting_availability: {})
        case event.event_type
        when "employee_verification_queued", "employee_verification_returned"
          return verification_subject_available?(event)
        when "lifecycle_mode_activation_blocked"
          return activation_blocked_subject_available?(event)
        end

        subject = event.subject
        if event.event_type.start_with?("w4_") && subject.is_a?(Employee)
          return false unless subject.company_id == event.company_id && subject.active? &&
            ModuleSwitch.on?(event.company, W4LockInGuard::KEY)

          return true if event.event_type.start_with?("w4_lapsed", "w4_paper_")

          edition = W4FormEdition.for(event.metadata["exempt_year"])
          return edition && W4ExemptLapseService.renewal_needed?(subject, edition, as_of: PayrollBusinessClock.date_for(now))
        end
        if event.event_type.in?(%w[w4_submitted w4_review_due w4_applied w4_invalid w4_received w4_status_changed])
          return false unless subject.is_a?(EmployeeChangeRequest) && subject.w4? && subject.company_id == event.company_id &&
            ModuleSwitch.on?(event.company, W4PaperEntryService::KEY)

          return subject.pending? if event.event_type.in?(%w[w4_submitted w4_review_due])
          return subject.status == event.metadata["status"] if event.event_type == "w4_status_changed"

          return true
        end
        if event.event_type.in?(%w[w9_submitted w9_status_changed w9_applied w9_invalid])
          return false unless subject.is_a?(EmployeeW9ReviewRequest) && subject.company_id == event.company_id &&
            ModuleSwitch.on?(event.company, W9Digital::KEY)

          return subject.pending? if event.event_type == "w9_submitted"

          return true
        end
        if event.event_type == "w9_link_reported"
          return subject.is_a?(EmployeeW9Invite) && subject.company_id == event.company_id &&
            ModuleSwitch.on?(event.company, W9Digital::KEY)
        end
        if event.event_type == "w4_link_reported"
          return subject.is_a?(EmployeeW4Invite) && subject.company_id == event.company_id &&
            ModuleSwitch.on?(event.company, W4PaperEntryService::KEY)
        end
        return payroll_review_publication_actionable?(event) if event.event_type == "payroll_review_published"

        employee_submission = event.event_type == "employee_change_submitted" && subject.is_a?(EmployeeChangeRequest) &&
          subject.requested_by_link_id.present?
        return false if event.event_type == "employee_change_submitted" && subject.is_a?(EmployeeChangeRequest) && !subject.pending?

        if event.event_type == "employee_contact_confirmation_requested" && subject.is_a?(EmployeeContactChangeToConfirm) &&
            subject.change_kind == "delivery_consent"
          return false unless CompanyFeatures.for(event.company).employee_portal_feature?(:delivery_consent)
        elsif employee_submission || %w[address_approvals contact_changes employee_address_decisions].include?(event.category) ||
            event.event_type == "employee_contact_confirmation_requested"
          return false unless CompanyFeatures.for(event.company).employee_portal_feature?(:profile_requests)
        end
        if event.event_type == "employee_contact_confirmation_requested" && subject.is_a?(EmployeeContactChangeToConfirm)
          return false if subject.after_values.key?("emergency_contacts") || subject.confirmed_at.present?
        end
        if event.category == "address_approvals"
          return subject.is_a?(EmployeeChangeRequest) && subject.company_id == event.company_id &&
            subject.pending? && subject.profile_address?
        end

        case event.event_type
        when "payroll_commit_receipt"
          return subject.is_a?(PayrollRunReceipt) && subject.company_id == event.company_id && subject.pay_period.present?
        when "payroll_committed"
          return subject.is_a?(PayPeriod) && subject.company_id == event.company_id && subject.committed? &&
            subject.correction_status != "voided" && subject.committed_at&.utc&.iso8601(6) == event.metadata["revision"]
        when "payroll_reopened"
          return subject.is_a?(PayPeriod) && subject.company_id == event.company_id &&
            (!subject.committed? || subject.correction_status == "voided")
        when "employee_signup_locked", "employee_invite_expiring"
          return false unless subject.is_a?(EmployeeAccountLink) && subject.company_id == event.company_id &&
            subject.invited? && subject.portal_enabled? && subject.employee.active?

          if event.event_type == "employee_signup_locked"
            return subject.activation_locked_at&.utc&.iso8601(6) == event.metadata["generation"]
          end
          return subject.invite_open?(now) && !subject.activation_locked?(now) &&
            subject.invite_expires_at.utc.iso8601(6) == event.metadata["generation"]
        when "w2_ready_to_post"
          return false unless subject.is_a?(W2FilingReadiness) && subject.company_id == event.company_id &&
            subject.status == "filing_ready" && subject.attestation_history.length == event.metadata["revision"]

          key = [ event.company_id, subject.year, subject.attestation_history.length ]
          return w2_posting_availability.fetch(key) do
            w2_posting_availability[key] = EmployeeDocuments::PostW2GuCopies.new(company: event.company, year: subject.year).posting_pending?
          end
        end

        return subject.is_a?(Company) && subject.id == event.company_id if event.event_type == "admin_override"
        if event.event_type.in?(%w[credential_expiry_reminder_staff timekeeping_kiosk_paused timekeeping_kiosk_pin_conflict
                                   timekeeping_kiosk_pin_probe timekeeping_kiosk_renewal_due])
          return subject.is_a?(Company) && subject.id == event.company_id
        end
        if event.event_type == "credential_expiry_reminder_client"
          return subject.is_a?(Company) && subject.id == event.company_id &&
            event.module_switch_id.present? && event.metadata["client_view_module_switch_id"].to_i.positive?
        end

        case subject
        when EmployeeDocumentNotice
          event.event_type == "tax_form_paper_required" && subject.company_id == event.company_id &&
            subject.paper_due_on.present? && subject.paper_mailed_on.nil? &&
            CompanyFeatures.for(event.company).employee_portal_feature?(:tax_forms)
        when ClientDocument then !subject.archived? && (event.audience == "staff" || ClientDocumentAccess.new(company: event.company).visible?(subject))
        when ClientPortalThread, EmployeeChangeRequest, EmployeeContactChangeToConfirm, PayrollSubmissionPeriod, PayPeriod then subject.company_id == event.company_id
        else false
        end
      end

      # A firm staff login that may open this client's work (also read by
      # PayrollReminderRecipients).
      def staff_can_view_company?(user, company)
        user.payroll_access_allowed? && user.staff_member? && user.organization_id == company.organization_id &&
          StaffRolePolicy.allowed?(user, :staff_workspace) && user.can_access_company?(company.id)
      end

      # A client portal login that may open this company, before any
      # per-alert rule (managers only, requester only, ...).
      def client_can_view_company?(user, company)
        user.client? && user.payroll_access_allowed? && user.organization_id == company.organization_id &&
          user.can_access_company?(company.id)
      end

      private

      def verification_subject_available?(event)
        return false unless StaffEmployeeLifecycle.unlocked?
        return false unless event.subject_type == "EmployeeVerificationItem"

        item = EmployeeVerificationItem.find_by(id: event.subject_id, company_id: event.company_id)
        return false unless item

        if event.event_type == "employee_verification_queued"
          item.status == "pending_verification" && item.updated_at.utc.iso8601(6) == event.metadata["revision"]
        else
          return false unless CompanyFeatures.for(event.company).client_managed_employee_lifecycle?

          item.status == "returned_to_client" && item.returned_at&.utc&.iso8601(6) == event.metadata["revision"]
        end
      end

      def activation_blocked_subject_available?(event)
        return false if CompanyFeatures::LOCKED_OFF.include?("client_portal.employee_lifecycle_mode")
        return false unless event.subject_type == "ClientOperatingProfile"

        profile = ClientOperatingProfile.for_date(event.company_id)
        return false unless profile&.id == event.subject_id
        return false if profile.lifecycle_mode_activated_at? || !profile.lifecycle_mode_activation_failed_at?

        profile.lifecycle_mode_activation_failed_at.utc.iso8601(6) == event.metadata["revision"]
      end

      def payroll_review_publication_actionable?(event)
        period = event.subject
        return false unless period.is_a?(PayPeriod) && period.company_id == event.company_id
        return false unless period.approved? && period.correction_status != "voided"

        company = Company.find_by(id: event.company_id)
        return false unless period.client_approval_retained? || company&.client_payroll_approval_required?

        package = resolve_review_package(event, period)
        return false unless package&.published_at
        return package.pending? && !package.change_request_open? if package.superseded_at.nil?

        # A manager asked and took it back before this went out: the same
        # payroll, shared again (same calculation, same shared time), still
        # waits. That copy never sends its own notice, so this one still counts.
        current = PayrollReviewPackage.summary.current.find_by(company_id: event.company_id, pay_period_id: period.id)
        current.present? && current.revision > package.revision && current.pending? && !current.change_request_open? &&
          current.calculation_checksum == package.calculation_checksum && current.published_at == package.published_at &&
          current.shared_again_after_take_back?
      end

      def resolve_review_package(event, period)
        package_id = event.metadata["review_package_id"] ||
          event.dedupe_key.to_s[/\Apayroll_review_published:(\d+)\z/, 1]
        if package_id.present?
          PayrollReviewPackage.find_by(id: package_id, company_id: event.company_id, pay_period_id: period.id)
        elsif event.metadata["revision"].present?
          PayrollReviewPackage.find_by(company_id: event.company_id, pay_period_id: period.id, revision: event.metadata["revision"])
        end
      end

      def employee_target(event)
        request = event.subject
        if event.event_type.start_with?("w4_")
          if request.is_a?(EmployeeChangeRequest) && request.w4? && (!request.pending? || event.event_type == "w4_received")
            return w4_employee_target(request.employee, link_id: request.requested_by_link_id, user_id: request.requested_by_id)
          end
          return w4_employee_target(request) if request.is_a?(Employee)
        end
        if request.is_a?(EmployeeW9ReviewRequest)
          return unless request.company_id == event.company_id && !request.pending? &&
            Email.employee_portal_url(event.company).present?

          link = EmployeeAccountLink.portal_eligible.where(company_id: request.company_id, employee_id: request.employee_id).find_by(status: "active")
          return unless link&.user&.payroll_access_allowed?

          employee = link.employee
          return unless employee&.active? && EmployeeLinks.email_format?(EmployeeLinks.normalized_email(employee.email))

          return {
            recipient_key: "employee:#{employee.id}",
            email: EmployeeLinks.normalized_email(employee.email),
            user: link.user,
            app_user: true
          }
        end
        return unless request.is_a?(EmployeeChangeRequest) && request.company_id == event.company_id &&
          request.profile_address? && !request.pending? && Email.employee_portal_url(event.company).present?

        link = EmployeeAccountLink.portal_eligible.where(company_id: request.company_id, employee_id: request.employee_id)
          .find_by(id: request.requested_by_link_id, user_id: request.requested_by_id)
        return unless link&.user&.payroll_access_allowed?

        employee = link.employee
        return unless employee.email_verified_at? && employee.email.present?

        Target.new(nil, employee.email)
      end

      def w4_employee_target(employee, link_id: nil, user_id: nil)
        email = EmployeeLinks.normalized_email(employee&.email)
        return unless employee&.email_verified_at? && EmployeeLinks.email_format?(email) &&
          Email.employee_portal_url(employee.company).present?

        links = EmployeeAccountLink.where(company_id: employee.company_id, employee_id: employee.id)
        if link_id
          link = links.portal_eligible.find_by(id: link_id, user_id: user_id)
          return unless link&.user&.payroll_access_allowed?
        elsif links.exists?
          link = links.portal_eligible.order(created_at: :desc, id: :desc).first
          return unless link&.user&.payroll_access_allowed?
        else
          # Paper and assisted workers may have a verified mailbox and no
          # account. A revoked or expired account must never use this fallback.
          return unless employee.active?
        end

        Target.new(nil, email)
      end

      def staff_targets(event)
        return commit_receipt_staff_targets(event) if event.event_type == "payroll_commit_receipt"

        listed = PortalNotificationRecipient.where(company_id: event.company_id)
        candidates = if event.super_admin_alert?
          User.active.where(organization_id: event.organization_id, role: "super_admin")
        else
          User.where(id: listed.users.select(:user_id))
        end
        if event.event_type == "lifecycle_mode_activation_blocked"
          candidates = candidates.or(User.active.where(organization_id: event.organization_id, role: %w[org_admin super_admin]))
        end
        users = []
        seen_user_ids = []
        taken_canonicals = []
        eligible_listed_users = candidates.order(:id).to_a.select { |user| eligible_user?(user, event) }
        opted_in, opted_out = eligible_listed_users.partition { |user| Preferences.mode_for(user, event.preference_category(user)) != "off" }
        (opted_in + opted_out).each do |user|
          canonical = PortalNotificationRecipient.canonical_email(user.email)
          next if canonical.present? && taken_canonicals.include?(canonical)

          users << user
          seen_user_ids << user.id
          taken_canonicals << canonical if canonical.present?
        end
        return users.map { |user| Target.new(user, nil) } if event.super_admin_alert?

        extra_targets = []
        listed.extra_emails.order(:email).pluck(:email).each do |email|
          normalized = PortalNotificationRecipient.normalize_email(email)
          canonical = PortalNotificationRecipient.canonical_email(normalized)
          next if normalized.blank? || canonical.blank? || taken_canonicals.include?(canonical)
          next if event.exclude_actor_address? && actor_address?(normalized, event)

          account_users = account_users_for_email(normalized)
          if account_users.any?
            eligible_accounts = account_users.select { |user| eligible_user?(user, event) }
            eligible = eligible_accounts.find { |user| Preferences.mode_for(user, event.preference_category(user)) != "off" } || eligible_accounts.first
            if eligible && !seen_user_ids.include?(eligible.id)
              users << eligible
              seen_user_ids << eligible.id
              taken_canonicals << canonical
            elsif account_users.none? { |user| user.organization_id == event.organization_id }
              # Foreign-organization account: queue like an unregistered extra so
              # Dispatcher suppresses it in its normal pass, keeping tenant-visible
              # timing and counts indistinguishable without ever sending email.
              extra_targets << Target.new(nil, normalized)
              taken_canonicals << canonical
            end
          else
            extra_targets << Target.new(nil, normalized)
            taken_canonicals << canonical
          end
        end

        users.map { |user| Target.new(user, nil) } + extra_targets
      end

      def commit_receipt_staff_targets(event)
        company = event.company
        explicit_rows = identifiable_staff_recipient_rows(company)
        plan = event.subject.is_a?(PayrollRunReceipt) && event.subject.staff_notification_plan.is_a?(Hash) ? event.subject.staff_notification_plan : {}
        plan_source = plan["source"].presence

        if plan_source == "explicit_list"
          plan_user_ids = Array(plan["user_ids"]).map(&:to_i).uniq
          return [] if plan_user_ids.empty?

          remaining_ids = explicit_rows.where(user_id: plan_user_ids).pluck(:user_id)
          return [] if remaining_ids.empty?

          candidates = User.where(id: remaining_ids).order(:id).to_a
          source = "explicit_list"
        elsif plan_source == "fallback_staff"
          return [] if explicit_rows.exists?

          plan_user_ids = Array(plan["user_ids"]).map(&:to_i).uniq
          return [] if plan_user_ids.empty?

          candidates = eligible_staff_for(company).select { |user| plan_user_ids.include?(user.id) }
          source = "fallback_staff"
        elsif explicit_rows.exists?
          candidates = User.where(id: explicit_rows.select(:user_id)).order(:id).to_a
          source = "explicit_list"
        else
          candidates = eligible_staff_for(company)
          source = "fallback_staff"
        end

        eligible = candidates.select { |user| eligible_user?(user, event) }
        opted_in, opted_out = eligible.partition { |user| Preferences.mode_for(user, event.preference_category(user)) != "off" }
        taken_emails = Set.new
        targets = []
        (opted_in + opted_out).each do |user|
          normalized = PortalNotificationRecipient.normalize_email(user.email)
          canonical = PortalNotificationRecipient.canonical_email(user.email)
          next if normalized.blank?
          next if taken_emails.include?(normalized) || (canonical.present? && taken_emails.include?(canonical))

          targets << Target.new(user, nil, source)
          taken_emails << normalized
          taken_emails << canonical if canonical.present?
        end
        targets
      end

      def client_targets(event)
        candidates = if event.category == "employee_change_decisions"
          # Change request history is requester-only in the client API.
          User.where(id: event.subject.requested_by_id).to_a
        else
          assigned = CompanyAssignment.active_access.where(company_id: event.company_id).select(:user_id)
          User.active.client.where(organization_id: event.organization_id, id: assigned).order(:id).to_a
        end
        eligible = candidates.select { |user| eligible_user?(user, event) }
        if event.exclude_actor_address?
          opted_in, opted_out = eligible.partition { |user| Preferences.mode_for(user, event.category) != "off" }
          eligible = (opted_in + opted_out).uniq { |user| PortalNotificationRecipient.canonical_email(user.email) || user.id }
        end
        eligible.map { |user| Target.new(user, nil) }
      end

      # Never trusts a memoized user or access list.
      def eligible_user?(user, event)
        user = User.includes(:organization).find_by(id: user&.id)
        company = Company.includes(:organization).find_by(id: event.company_id)
        return false unless user && company
        return false if event.actor_id == user.id && !event.activation_fallback_user?(user) && event.event_type != "payroll_commit_receipt"
        return false if event.exclude_actor_address? && actor_address?(user.email, event)

        if event.audience == "staff"
          return false if event.super_admin_alert? && !user.super_admin?
          return false if event.event_type.in?(%w[payroll_reopened admin_override]) && !event.super_admin_alert? && user.super_admin?
          return false unless staff_can_view_company?(user, company)

          if event.event_type == "payroll_commit_receipt"
            CompanyStaffAccess.active_staff_for_company?(user_id: user.id, company: company, capability: :payroll_operations)
          elsif event.event_type.in?(%w[employee_contact_confirmation_requested tax_form_paper_required w2_ready_to_post credential_expiry_reminder_staff w4_submitted w4_review_due w4_renewal_staff w4_lapsed_staff w9_submitted w9_link_reported w4_link_reported])
            StaffRolePolicy.allowed?(user, :payroll_operations, company: company)
          elsif event.event_type.in?(%w[timekeeping_kiosk_paused timekeeping_kiosk_pin_conflict timekeeping_kiosk_pin_probe
                                        timekeeping_kiosk_renewal_due])
            # The staff who can unlock and renew kiosks (StaffRolePolicy, timekeeping_kiosks).
            StaffRolePolicy.allowed?(user, :manage_client_administration, company: company)
          else
            !event.category.in?(%w[employee_changes employee_verifications]) ||
              StaffRolePolicy.allowed?(user, :manage_client_configuration, company: company)
          end
        else
          client_can_view_company?(user, company) &&
            (!event.client_managers_only? || !user.client_viewer?) &&
            (!event.client_viewers_only? || user.client_viewer?) &&
            (event.category != "employee_change_decisions" || event.subject.requested_by_id == user.id) &&
            (event.category != "address_approvals" || can_review_address?(event.subject, user)) &&
            (event.category != "contact_changes" || event.subject.changed_by_id != user.id)
        end
      end

      def can_review_address?(request, user)
        !request.same_person_reviewer?(user)
      rescue EmployeeProfileIdentity::LinkCheckUnavailable
        false
      end

      def company_open?(company_id)
        company = Company.includes(:organization).find_by(id: company_id)
        company&.active? && company.operating? && company.organization&.active?
      end

      def actor_address?(email, event)
        canonical = PortalNotificationRecipient.canonical_email(email)
        canonical.present? && canonical == PortalNotificationRecipient.canonical_email(event.actor&.email)
      end

      def listed_user?(company_id, user_id)
        PortalNotificationRecipient.exists?(company_id: company_id, user_id: user_id)
      end

      def listed_email?(company_id, email)
        canonical = PortalNotificationRecipient.canonical_email(email)
        return false if canonical.blank?

        PortalNotificationRecipient.where(company_id: company_id).extra_emails.pluck(:email).any? do |listed|
          PortalNotificationRecipient.canonical_email(listed) == canonical
        end
      end
    end
  end
end
