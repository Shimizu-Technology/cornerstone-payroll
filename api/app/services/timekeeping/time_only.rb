# frozen_string_literal: true

require "digest"

module Timekeeping
  # Time-only contributors (p2.01). The firm explicitly grants a login the
  # right to submit time for costing in one company. The grant creates no
  # employee record, payable time, stub access or Payroll staff access, and
  # entries never reach a daily time record, worksheet or pay run.
  #
  # Entry writes take Organization -> Company -> phone clock activation ->
  # User (FOR SHARE) -> grant (FOR NO KEY UPDATE), the phone clock's leading
  # order, and recheck the grant, the login and its session under those locks.
  class TimeOnly
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    ACTION_KEY_PATTERN = Timekeeping::PhoneClock::ACTION_KEY_PATTERN
    MAX_PAST_DAYS = 31
    MAX_MINUTES = 1440
    MAX_TEXT = 500
    RECENT_ENTRY_LIMIT = 50
    REFUSED_ROLES = %w[client tax_client].freeze

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status:, details: {})
        super(message)
        @code = code
        @status = status
        @details = details
      end
    end

    class AuthorizationError < Error
      def initialize(code = "time_only_unavailable", message = "Time entry is unavailable.")
        super(code, message, status: :not_found)
      end
    end

    class SessionFencedError < Error
      def initialize
        super(EmployeeLinks::SessionFence::SIGN_IN_AGAIN.fetch(:code), EmployeeLinks::SessionFence::SIGN_IN_AGAIN.fetch(:error),
          status: :unauthorized)
      end
    end

    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    Result = Data.define(:payload, :status_code, :replayed)

    class << self
      # The active grants this login can open from this origin. Callers run it
      # outside a tenant scope or inside a system scope.
      def openable_grants(user, azp:, origin: nil)
        select_grants(user) { |grant| openable?(user, grant, azp: azp, origin: origin) }
      end

      # The grants whose time entry this login may be sent to. Like the
      # employee app link, a demo's time entry opens only on its own
      # subdomain, so this looks past the current request's origin; time entry
      # checks the origin itself on every request.
      def destination_grants(user)
        select_grants(user) { |grant| destination_allowed?(user, grant) }
      end

      # Uses the subdomain registry, a system read: callers run it outside a
      # tenant scope or inside a system scope. Inside the grant's company
      # scope, the instance methods check the origin against the company.
      def openable?(user, grant, azp:, origin: nil)
        company = grant.company
        destination_allowed?(user, grant) &&
          EmployeeLinks.origin_allows_company?(azp, company.id) &&
          EmployeeLinks.demo_request_allowed?(company, azp) &&
          EmployeeLinks.demo_origin_allowed?(company, origin)
      end

      # Every check except the request's origin.
      def destination_allowed?(user, grant)
        company = grant.company
        [ nil, company.id ].include?(Current.practice_session&.company_id) &&
          grant.active? && grant.user_id == user.id && login_eligible?(user) && company_eligible?(company) &&
          company.organization_id == user.organization_id &&
          ModuleSwitch.on?(company, SWITCH_KEY) &&
          EmployeeLinks.phone_login_allowed_at?(user, company) &&
          EmployeeLinks.demo_boundary_allows?(user, company) &&
          EmployeeLinks.demo_address_listed?(user, company) &&
          !payable_worker?(user, company)
      end

      def login_eligible?(user)
        user.active? && !REFUSED_ROLES.include?(user.role) && !user.awaiting_clerk_binding? &&
          user.payroll_access_allowed?(deactivate_closed_practice: false)
      end

      # A login the firm may authorize here: signed in at least once, in this
      # organization, on the same side of the demo boundary (and listed for a
      # granting demo company), while this company's employee app is on.
      # Payroll workers are refused separately.
      def grantable?(user, company)
        login_eligible?(user) && user.organization_id == company.organization_id &&
          EmployeeLinks.phone_login_allowed_at?(user, company) &&
          EmployeeLinks.demo_boundary_allows?(user, company) &&
          EmployeeLinks.demo_address_listed?(user, company) &&
          EmployeeAccountLink.portal_enabled_for?(company)
      end

      def company_eligible?(company)
        company.present? && company.active? && company.operating? && !company.practice_copy? &&
          company.organization&.active? && EmployeeAccountLink.portal_enabled_for?(company)
      end

      # Someone on this company's payroll records worked time on the employee
      # clock, where it is paid. A time-only grant never stands in for it. A
      # pending claim and a former link still open to its stubs count too.
      def payable_worker?(user, company)
        return true if payroll_links(company).where(
          "employee_account_links.user_id = :id OR employee_account_links.claim_user_id = :id", id: user.id
        ).exists?

        email = EmployeeLinks.normalized_email(user.email)
        email.present? && Employee.where(company_id: company.id)
          .where(EmployeeContactValidator.normalized_email_node(Employee.arel_table[:email]).eq(email)).exists?
      end

      # payable_worker? for a list of logins in two queries (the candidate
      # list); grant! still runs payable_worker? itself.
      def payable_worker_ids(company, users)
        ids = users.map(&:id)
        return Set.new if ids.empty?

        linked = payroll_links(company)
          .where("employee_account_links.user_id IN (:ids) OR employee_account_links.claim_user_id IN (:ids)", ids: ids)
          .pluck(:user_id, :claim_user_id).flatten.compact
        emails = Employee.where(company_id: company.id).where.not(email: nil).pluck(:email)
          .filter_map { |email| EmployeeLinks.normalized_email(email).presence }.to_set
        users.select { |user| emails.include?(EmployeeLinks.normalized_email(user.email)) }.map(&:id).to_set | linked
      end

      def payroll_links(company)
        EmployeeAccountLink.where(company_id: company.id).where(
          "employee_account_links.status IN ('invited', 'active') OR " \
          "(employee_account_links.status = 'former' AND employee_account_links.former_access_until > :now)",
          now: Time.current
        )
      end

      def workspace_payload(company:)
        grants = TimekeepingTimeOnlyGrant.where(company_id: company.id)
          .includes(:user, :granted_by_user, :revoked_by_user).order(status: :asc, granted_at: :desc)
        totals = TimekeepingTimeOnlyEntry.where(company_id: company.id).group(:grant_id)
          .pluck(:grant_id, Arel.sql("COUNT(*)"), Arel.sql("SUM(minutes)")).to_h { |id, count, minutes| [ id, [ count, minutes ] ] }
        {
          switch_on: ModuleSwitch.on?(company, SWITCH_KEY),
          grants: grants.map { |grant| serialize_grant_for_staff(grant, totals[grant.id]) }
        }
      end

      # authorize locks the actor's User row FOR UPDATE; both logins are
      # locked first in id order, so two admins authorizing each other wait
      # for one another instead of deadlocking.
      def grant!(company:, actor:, user_id:, reason:, authorize:)
        normalized_reason = normalize_text!(reason, code: "invalid_reason", message: "Enter a reason of up to #{MAX_TEXT} characters.")
        target_id = Integer(user_id.to_s, 10, exception: false)
        raise ValidationError.new("invalid_user", "Choose a login to authorize.") unless target_id&.positive? && target_id <= 2**63 - 1

        TimekeepingTimeOnlyGrant.transaction do
          locked_company = lock_company!(company)
          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
            locked_users = User.where(id: [ actor.id, target_id ].uniq.sort).order(:id).lock.index_by(&:id)
            authorized = authorize.call(locked_company)
            target = locked_users[target_id]
            target.association(:organization).target = locked_company.organization if target&.organization_id == locked_company.organization_id
            target.association(:company).target = locked_company if target&.company_id == locked_company.id
            unless target && grantable?(target, locked_company)
              raise ValidationError.new("invalid_user", "That login can't be authorized for time entry here.")
            end
            if payable_worker?(target, locked_company)
              raise ValidationError.new(
                "payable_worker",
                "This person is on this company's payroll. Their time belongs on the employee clock, where it is paid."
              )
            end

            grant = TimekeepingTimeOnlyGrant.create!(
              company: locked_company, user: target, status: "active", grant_reason: normalized_reason,
              granted_by_user: authorized, granted_at: Time.current
            )
            audit!(user: authorized, company: locked_company, action: "timekeeping_time_only_granted", grant: grant,
              metadata: { granted_user_id: target.id, reason: normalized_reason })
            serialize_grant_for_staff(grant, nil)
          end
        end
      rescue ActiveRecord::RecordNotUnique => error
        raise unless error.message.include?("idx_tk_time_only_grants_one_active_per_user")

        raise ConflictError.new("already_granted", "This login already has time-entry access here.")
      end

      def revoke!(company:, grant_id:, reason:, authorize:)
        normalized_reason = normalize_text!(reason, code: "invalid_reason", message: "Enter a reason of up to #{MAX_TEXT} characters.")
        id = Integer(grant_id.to_s, 10, exception: false)

        TimekeepingTimeOnlyGrant.transaction do
          locked_company = lock_company!(company)
          authorized = authorize.call(locked_company)
          grant = id && TimekeepingTimeOnlyGrant.lock.find_by(id: id, company_id: locked_company.id)
          raise AuthorizationError.new("grant_not_found", "That time-entry access was not found.") unless grant
          raise ConflictError.new("already_revoked", "This time-entry access was already ended.") unless grant.active?

          grant.update!(status: "revoked", revoked_by_user: authorized, revoked_at: Time.current, revocation_reason: normalized_reason)
          audit!(user: authorized, company: locked_company, action: "timekeeping_time_only_revoked", grant: grant,
            metadata: { granted_user_id: grant.user_id, reason: normalized_reason })
          totals = TimekeepingTimeOnlyEntry.where(company_id: locked_company.id, grant_id: grant.id)
            .pick(Arel.sql("COUNT(*)"), Arel.sql("COALESCE(SUM(minutes), 0)"))
          serialize_grant_for_staff(grant, totals)
        end
      end

      def serialize_grant_for_contributor(grant)
        { id: grant.id.to_s, company_name: grant.company.name, demo: grant.company.demo? }
      end

      def normalize_text!(raw, code:, message:)
        value = raw.is_a?(String) ? raw.strip : ""
        raise ValidationError.new(code, message) unless value.present? && value.length <= MAX_TEXT

        value
      end

      def audit!(user:, company:, action:, grant:, metadata:, record_type: "TimekeepingTimeOnlyGrant", record_id: grant.id,
                 event_category: "configuration")
        AuditLog.record!(
          user: user, organization_id: company.organization_id, company_id: company.id, action: action,
          record_type: record_type, record_id: record_id, event_category: event_category,
          metadata: metadata.merge(time_only_grant_id: grant.id)
        )
      end

      def lock_company!(company)
        locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
        locked_company = Company.lock("FOR SHARE").find(company.id)
        unless locked_organization.active? && locked_company.active? && locked_company.operating? && !locked_company.practice_copy?
          raise AuthorizationError
        end

        locked_company.association(:organization).target = locked_organization
        locked_company
      end

      private

      def select_grants(user, &)
        return [] unless user.is_a?(User)

        in_system_scope("List time-only grants for verified login") do
          TimekeepingTimeOnlyGrant.active.where(user_id: user.id).includes(company: :organization).order(:id).select(&)
        end
      end

      def in_system_scope(reason, &)
        TenantScope.current&.mode == "system" ? yield : TenantScope.as_system(reason: reason, &)
      end

      def serialize_grant_for_staff(grant, totals)
        count, minutes = totals || [ 0, 0 ]
        {
          id: grant.id.to_s,
          status: grant.status,
          user: { id: grant.user_id.to_s, name: grant.user.name, email: grant.user.email },
          grant_reason: grant.grant_reason,
          granted_at: grant.granted_at.iso8601,
          granted_by: grant.granted_by_user.name,
          revoked_at: grant.revoked_at&.iso8601,
          revoked_by: grant.revoked_by_user&.name,
          revocation_reason: grant.revocation_reason,
          entry_count: count.to_i,
          entry_minutes: minutes.to_i
        }
      end
    end

    attr_reader :grant, :user

    def initialize(grant:, user:, azp:, origin:, verified_session: nil, verified_assisted_fence_generation: nil)
      @grant = grant
      @user = user
      @azp = azp
      @origin = origin
      @verified_session = verified_session
      @verified_assisted_fence_generation = verified_assisted_fence_generation
    end

    # Every read rechecks the grant, the login and the origin with fresh features.
    def authorize_read!
      CompanyFeatures.without_cache do
        features = CompanyFeatures.for(grant.company, retire_windows: false)
        unless self.class.destination_allowed?(user, grant) && origin_allowed?(grant.company, features)
          raise AuthorizationError
        end
      end
    end

    def status_payload
      authorize_read!

      today = PayrollBusinessClock.today
      entries = TimekeepingTimeOnlyEntry.where(company_id: grant.company_id, grant_id: grant.id, user_id: user.id)
        .where(work_date: (today - MAX_PAST_DAYS)..today).order(work_date: :desc, id: :desc).limit(RECENT_ENTRY_LIMIT)
      {
        grant: self.class.serialize_grant_for_contributor(grant),
        purpose: "costing",
        limits: { earliest_work_date: (today - MAX_PAST_DAYS).iso8601, latest_work_date: today.iso8601, max_minutes: MAX_MINUTES },
        entries: entries.map { |entry| serialize_entry(entry) }
      }
    end

    # The grant row lock (FOR NO KEY UPDATE) serializes submissions on one
    # grant, so an identical retry racing the first request waits and then
    # replays its entry, and revoke!'s FOR UPDATE waits for both.
    def submit!(action_key:, work_date:, minutes:, description:)
      key = normalize_action_key!(action_key)
      date = parse_work_date!(work_date)
      duration = parse_minutes!(minutes)
      text = self.class.normalize_text!(description, code: "invalid_description",
        message: "Describe the work in up to #{MAX_TEXT} characters.")
      fingerprint = Digest::SHA256.hexdigest([ grant.company_id, grant.id, user.id, date.iso8601, duration, text ].to_json)

      TimekeepingTimeOnlyEntry.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_company = self.class.lock_company!(grant.company)
            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
              fresh_user, locked_grant = lock_and_reverify!(locked_company)

              existing = TimekeepingTimeOnlyEntry.find_by(company_id: locked_company.id, user_id: fresh_user.id, action_key: key)
              if existing
                unless existing.grant_id == locked_grant.id &&
                    ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
                  raise ConflictError.new("time_entry_key_reused", "This action key was already used for another entry.")
                end

                next Result.new(payload: { entry: serialize_entry(existing) }, status_code: :ok, replayed: true)
              end

              validate_work_date_window!(date)
              Timekeeping::PeriodLocks.assert_unlocked!(company_id: locked_company.id, from: date, to: date, error_class: ConflictError)
              # The dated period ownership fence (p3.16, #889) closes native
              # time on dates native timekeeping doesn't own right now.
              fence_block = Timekeeping::PeriodOwnershipFence.native_block(company: locked_company.id, work_dates: [ date ])
              raise ConflictError.new(fence_block.code, fence_block.message, details: fence_block.details) if fence_block

              entry = TimekeepingTimeOnlyEntry.create!(
                company: locked_company, grant: locked_grant, user: fresh_user, work_date: date, minutes: duration,
                description: text, action_key: key, request_fingerprint: fingerprint, submitted_at: Time.current
              )
              self.class.audit!(user: fresh_user, company: locked_company, action: "timekeeping_time_only_entry_submitted",
                grant: locked_grant, record_type: "TimekeepingTimeOnlyEntry", record_id: entry.id, event_category: "employee_portal",
                metadata: { work_date: date.iso8601, minutes: duration })
              Result.new(payload: { entry: serialize_entry(entry) }, status_code: :created, replayed: false)
            end
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique => error
      raise unless error.message.include?("idx_tk_time_only_entries_scoped_key")

      raise ConflictError.new("time_entry_key_reused", "This action key was already used for another entry.")
    end

    private

    # User (FOR SHARE) -> grant (FOR NO KEY UPDATE), after the company and
    # the phone clock activation. A deactivation, a revocation or an assisted
    # session redemption either commits first and is seen here, or waits.
    def lock_and_reverify!(locked_company)
      fresh_user = User.lock("FOR SHARE").find_by(id: user.id)
      locked_grant = TimekeepingTimeOnlyGrant.lock("FOR NO KEY UPDATE")
        .find_by(id: grant.id, company_id: locked_company.id, user_id: user.id)
      raise AuthorizationError unless fresh_user && locked_grant

      locked_grant.association(:company).target = locked_company
      fresh_user.association(:organization).target = locked_company.organization if fresh_user.organization_id == locked_company.organization_id
      fresh_user.association(:company).target = locked_company if fresh_user.company_id == locked_company.id
      fresh_features = CompanyFeatures.for(locked_company, retire_windows: false)
      unless self.class.destination_allowed?(fresh_user, locked_grant) && origin_allowed?(locked_company, fresh_features)
        raise AuthorizationError
      end
      raise SessionFencedError if session_fenced?(fresh_user)

      [ fresh_user, locked_grant ]
    end

    def session_fenced?(fresh_user)
      EmployeeLinks::SessionFence.fenced_for_locked_user?(fresh_user, verified_session: @verified_session) ||
        (@verified_session&.session_id.present? &&
          @verified_assisted_fence_generation != fresh_user.assisted_session_fence_generation)
    end

    # Inside the company scope the subdomain registry (a system read) is out
    # of reach, so the session's azp and a browser Origin are matched against
    # this company's own subdomain and fresh features, as the phone clock does.
    def origin_allowed?(company, features)
      origin_value_allowed?(company, @azp, features, required: true) &&
        origin_value_allowed?(company, @origin, features, required: false)
    end

    # A demo opens only from its own subdomain (and only on a guarded
    # process); a live company refuses another client's subdomain.
    def origin_value_allowed?(company, value, features, required:)
      return true if !required && value.blank?
      return !company.demo? unless TenantSubdomainRegistry.client_origin?(value)

      own_subdomain?(company, value, features) &&
        (!company.demo? || EmployeeAppSwitch::Enforcement.demo_request_allowed?(company))
    end

    def own_subdomain?(company, candidate, features)
      slug = candidate.match(TenantSubdomainRegistry.origin_pattern)&.[](1)
      slug.present? && TenantSubdomainRegistry::SLUG_PATTERN.match?(slug) &&
        !TenantSubdomainRegistry::RESERVED_SLUGS.include?(slug) && company.subdomain_slug == slug &&
        features.subdomain_enabled?
    end

    def serialize_entry(entry)
      {
        id: entry.id.to_s,
        work_date: entry.work_date.iso8601,
        minutes: entry.minutes,
        description: entry.description,
        submitted_at: entry.submitted_at.iso8601
      }
    end

    def normalize_action_key!(raw)
      value = raw.is_a?(String) ? raw.strip : ""
      return value if value.match?(ACTION_KEY_PATTERN)

      raise ValidationError.new("invalid_action_key", "Supply a valid action key (1 to 128 letters, numbers, dots, underscores, colons, or hyphens).")
    end

    def parse_work_date!(raw)
      return Date.iso8601(raw) if raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      raise ValidationError.new("invalid_work_date", "Choose a work date from the last #{MAX_PAST_DAYS} days, up to today.")
    rescue Date::Error
      raise ValidationError.new("invalid_work_date", "Choose a work date from the last #{MAX_PAST_DAYS} days, up to today.")
    end

    def validate_work_date_window!(date)
      today = PayrollBusinessClock.today
      return if date <= today && date >= today - MAX_PAST_DAYS

      raise ValidationError.new("invalid_work_date", "Choose a work date from the last #{MAX_PAST_DAYS} days, up to today.")
    end

    def parse_minutes!(raw)
      value = raw.is_a?(Integer) ? raw : Integer(raw.to_s, 10, exception: false)
      return value if value && value >= 1 && value <= MAX_MINUTES

      raise ValidationError.new("invalid_minutes", "Enter between 1 minute and 24 hours.")
    end
  end
end
