# frozen_string_literal: true

require "digest"

module Timekeeping
  # Time-only contributors (p2.01). The firm explicitly grants a login the
  # right to submit time for costing in one company. The grant creates no
  # employee record, payable time, stub access or Payroll staff access, and
  # entries never reach a daily time record, worksheet or pay run.
  #
  # Writes take Organization -> Company -> phone clock activation -> grant,
  # the same leading order as the phone clock, and recheck the grant and the
  # login inside that transaction.
  class TimeOnly
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    ACTION_KEY_PATTERN = Timekeeping::PhoneClock::ACTION_KEY_PATTERN
    MAX_PAST_DAYS = 31
    MAX_MINUTES = 1440
    MAX_TEXT = 500
    RECENT_ENTRY_LIMIT = 50
    REFUSED_ROLES = %w[client tax_only].freeze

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
        return [] unless user.is_a?(User)

        in_system_scope("List time-only grants for verified login") do
          TimekeepingTimeOnlyGrant.active.where(user_id: user.id).includes(company: :organization).order(:id)
            .select { |grant| openable?(user, grant, azp: azp, origin: origin) }
        end
      end

      def openable?(user, grant, azp:, origin: nil)
        company = grant.company
        grant.active? && grant.user_id == user.id && login_eligible?(user) && company_eligible?(company) &&
          company.organization_id == user.organization_id &&
          ModuleSwitch.on?(company, SWITCH_KEY) &&
          EmployeeLinks.origin_allows_company?(azp, company.id) &&
          EmployeeLinks.demo_boundary_allows?(user, company) &&
          EmployeeLinks.demo_request_allowed?(company, azp) &&
          EmployeeLinks.demo_origin_allowed?(company, origin) &&
          !payable_worker?(user, company)
      end

      def login_eligible?(user)
        user.active? && !REFUSED_ROLES.include?(user.role) && user.payroll_access_allowed?(deactivate_closed_practice: false)
      end

      def company_eligible?(company)
        company.present? && company.active? && company.operating? && !company.practice_copy? &&
          company.organization&.active? && EmployeeAccountLink.portal_enabled_for?(company)
      end

      # Someone on this company's payroll records worked time on the employee
      # clock, where it is paid. A time-only grant never stands in for it.
      def payable_worker?(user, company)
        return true if EmployeeAccountLink.where(user_id: user.id, company_id: company.id, status: %w[invited active]).exists?

        email = EmployeeLinks.normalized_email(user.email)
        email.present? && Employee.where(company_id: company.id)
          .where(EmployeeContactValidator.normalized_email_node(Employee.arel_table[:email]).eq(email)).exists?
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

      def grant!(company:, user_id:, reason:, authorize:)
        normalized_reason = normalize_text!(reason, code: "invalid_reason", message: "Enter a reason of up to #{MAX_TEXT} characters.")
        target_id = Integer(user_id.to_s, 10, exception: false)
        raise ValidationError.new("invalid_user", "Choose a login to authorize.") unless target_id&.positive?

        TimekeepingTimeOnlyGrant.transaction do
          locked_company = lock_company!(company)
          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
            authorized = authorize.call(locked_company)
            target = User.lock("FOR SHARE").find_by(id: target_id)
            unless target && target.organization_id == locked_company.organization_id && login_eligible?(target)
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
          serialize_grant_for_staff(grant, nil)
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
        locked_organization = Organization.lock("FOR SHARE").find(company.organization_id)
        locked_company = Company.lock("FOR SHARE").find(company.id)
        unless locked_organization.active? && locked_company.active? && locked_company.operating? && !locked_company.practice_copy?
          raise AuthorizationError
        end

        locked_company.association(:organization).target = locked_organization
        locked_company
      end

      private

      def in_system_scope(reason, &)
        TenantScope.current ? yield : TenantScope.as_system(reason: reason, &)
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

    def initialize(grant:, user:, azp:, origin:)
      @grant = grant
      @user = user
      @azp = azp
      @origin = origin
    end

    def status_payload
      raise AuthorizationError unless self.class.openable?(user, grant, azp: @azp, origin: @origin)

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

    def submit!(action_key:, work_date:, minutes:, description:)
      key = normalize_action_key!(action_key)
      date = parse_work_date!(work_date)
      duration = parse_minutes!(minutes)
      text = self.class.normalize_text!(description, code: "invalid_description",
        message: "Describe the work in up to #{MAX_TEXT} characters.")
      fingerprint = Digest::SHA256.hexdigest([ grant.company_id, grant.id, user.id, date.iso8601, duration, text ].to_json)

      TimekeepingTimeOnlyEntry.transaction do
        ActiveRecord::Base.uncached do
          locked_company = self.class.lock_company!(grant.company)
          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
            locked_grant = TimekeepingTimeOnlyGrant.lock("FOR SHARE").find_by(id: grant.id, company_id: locked_company.id)
            fresh_user = User.find_by(id: user.id)
            locked_grant&.association(:company)&.target = locked_company
            unless locked_grant && fresh_user && self.class.openable?(fresh_user, locked_grant, azp: @azp, origin: @origin)
              raise AuthorizationError
            end

            existing = TimekeepingTimeOnlyEntry.find_by(company_id: locked_company.id, user_id: fresh_user.id, action_key: key)
            if existing
              unless existing.request_fingerprint == fingerprint && existing.grant_id == locked_grant.id
                raise ConflictError.new("time_entry_key_reused", "This action key was already used for another entry.")
              end

              next Result.new(payload: { entry: serialize_entry(existing) }, status_code: :ok, replayed: true)
            end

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
    rescue ActiveRecord::RecordNotUnique => error
      raise unless error.message.include?("idx_tk_time_only_entries_scoped_key")

      raise ConflictError.new("time_entry_key_reused", "This action key was already used for another entry.")
    end

    private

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
      date = raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? Date.iso8601(raw) : nil
      today = PayrollBusinessClock.today
      return date if date && date <= today && date >= today - MAX_PAST_DAYS

      raise ValidationError.new("invalid_work_date", "Choose a work date from the last #{MAX_PAST_DAYS} days, up to today.")
    rescue Date::Error
      raise ValidationError.new("invalid_work_date", "Choose a work date from the last #{MAX_PAST_DAYS} days, up to today.")
    end

    def parse_minutes!(raw)
      value = raw.is_a?(Integer) ? raw : Integer(raw.to_s, 10, exception: false)
      return value if value && value >= 1 && value <= MAX_MINUTES

      raise ValidationError.new("invalid_minutes", "Enter between 1 minute and 24 hours.")
    end
  end
end
