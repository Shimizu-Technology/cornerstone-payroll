# frozen_string_literal: true

module Timekeeping
  # Organization admins give and take back one person's time-lock rights for
  # one company (W-D). Timekeeping::LockAuthority decides what a grant allows
  # each time it's used; this only writes the grants.
  #
  # Lock order: Organization (FOR SHARE) -> Company (FOR NO KEY UPDATE) ->
  # User rows in id order (FOR SHARE) -> grant. Every write that uses a grant
  # holds the Company row first, so a revoke waits for those in flight and is
  # seen by every later one.
  class LockGrants
    CANDIDATE_LIMIT = 200
    # Revoked grants listed as history. Unrevoked grants are always listed.
    LIST_LIMIT = 100
    EXPIRED_REASON = "Expired, replaced by a new grant"
    ROLE_CHANGED_REASON = "Role changed, replaced by a new grant"

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, message, status: :unprocessable_entity)
        @code = code
        @status = status
        super(message)
      end
    end

    def initialize(company:, actor:)
      @company = company
      @actor = actor
    end

    def workspace_payload
      authorize!(@actor, @company)
      rows = TimekeepingLockGrant.where(company_id: @company.id).includes(:user, :granted_by_user, :revoked_by_user)
      # Every unrevoked grant (at most one per person), the ones still in effect
      # first, so a live grant is never cut off by history; then recent history.
      now = Time.current
      open = rows.unrevoked.order(granted_at: :desc, id: :desc).to_a.sort_by.with_index { |grant, index| [ grant.expired?(now) ? 1 : 0, index ] }
      grants = open + rows.where.not(revoked_at: nil).order(revoked_at: :desc, id: :desc).limit(LIST_LIMIT).to_a
      { grants: grants.map { |grant| serialize(grant) }, candidates: candidates(grants) }
    end

    # expires_on is the last Guam day the grant works, or blank for no end.
    def grant!(user_id:, reason:, expires_on: nil)
      text = normalize_reason!(reason, "Say why this person needs to lock time.")
      target_id = positive_id!(user_id, "invalid_user", "Choose a person.")
      expires_at = parse_expiry!(expires_on)

      with_locked_company(target_id) do |company, actor, users|
        target = users[target_id]
        kind = target && LockAuthority.grantee_kind(target, company)
        unless kind && target.id != actor.id
          raise Error.new("invalid_user", "Choose an active staff member or client manager assigned to this company.")
        end

        now = Time.current.floor(6)
        open = TimekeepingLockGrant.unrevoked.where(company_id: company.id, user_id: target.id).lock("FOR UPDATE").first
        if open
          unless open.expired?(now) || open.grantee_kind != kind
            raise Error.new("lock_grant_exists", "#{target.name} can already lock time for this company.", status: :conflict)
          end

          revoke_row!(open, actor: actor, company: company, reason: open.expired?(now) ? EXPIRED_REASON : ROLE_CHANGED_REASON, now: now)
        end

        grant = TimekeepingLockGrant.create!(
          company: company, user: target, grantee_kind: kind, grant_reason: text, granted_by_user: actor,
          granted_at: now, expires_at: expires_at
        )
        audit!("granted", grant, actor: actor, company: company, reason: text)
        serialize(grant)
      end
    rescue ActiveRecord::RecordNotUnique
      raise Error.new("lock_grant_exists", "This person can already lock time for this company. Refresh to see it.", status: :conflict)
    end

    def revoke!(grant_id:, reason:)
      text = normalize_reason!(reason, "Say why you are removing this.")
      id = positive_id!(grant_id, "lock_grant_not_found", "That grant wasn't found.", status: :not_found)

      with_locked_company do |company, actor, _users|
        grant = TimekeepingLockGrant.where(company_id: company.id).lock("FOR UPDATE").find_by(id: id)
        raise Error.new("lock_grant_not_found", "That grant wasn't found.", status: :not_found) unless grant
        raise Error.new("lock_grant_revoked", "This was already removed. Refresh to see who did it.", status: :conflict) if grant.revoked?

        revoke_row!(grant, actor: actor, company: company, reason: text, now: Time.current.floor(6))
        serialize(grant)
      end
    end

    private

    def with_locked_company(*user_ids)
      authorize!(@actor, @company)
      TimekeepingLockGrant.transaction do
        ActiveRecord::Base.uncached do
          organization = OrganizationLock.acquire!(@company.organization_id, mode: "FOR SHARE")
          company = Company.lock("FOR NO KEY UPDATE").find(@company.id)
          raise forbidden unless company.organization_id == organization.id && organization.active?

          company.association(:organization).target = organization
          ids = [ @actor.id, *user_ids ].uniq.sort
          users = User.where(id: ids).order(:id).lock("FOR SHARE").index_by(&:id)
          company.company_assignments.where(user_id: ids).order(:id).lock("FOR SHARE").load
          actor = users[@actor.id]
          authorize!(actor, company)

          yield company, actor, users
        end
      end
    end

    def authorize!(user, company)
      raise forbidden unless LockAuthority.can_administer?(user: user, company: company)
    end

    def forbidden
      Error.new("lock_grants_forbidden", "Only organization admins can choose who may lock time.", status: :forbidden)
    end

    def revoke_row!(grant, actor:, company:, reason:, now:)
      grant.update!(revoked_at: now, revoked_by_user: actor, revocation_reason: reason)
      audit!("revoked", grant, actor: actor, company: company, reason: reason)
    end

    # People who could use a grant here now and don't have one, staff first.
    def candidates(grants)
      held = grants.reject { |grant| grant.status != "active" }.map(&:user_id)
      scope = User.active.where(organization_id: @company.organization_id)
        .where(role: User.roles.slice("admin", "manager", "accountant", "client").values).where.not(id: held)
      scope = scope.where(role: User.roles["admin"])
        .or(scope.where(id: CompanyAssignment.active_access.where(company_id: @company.id).select(:user_id)))
      scope.includes(:organization, :company).order(:name, :id).limit(CANDIDATE_LIMIT).filter_map do |user|
        kind = LockAuthority.grantee_kind(user, @company)
        { id: user.id.to_s, name: user.name, email: user.email, kind: kind } if kind
      end.sort_by { |row| row[:kind] == "staff" ? 0 : 1 }
    end

    # in_effect is the live answer: an active grant does nothing once the
    # person is deactivated, unassigned or no longer a manager.
    def serialize(grant)
      status = grant.status
      {
        id: grant.id.to_s,
        status: status,
        in_effect: status == "active" && LockAuthority.grantee_kind(grant.user, @company) == grant.grantee_kind,
        kind: grant.grantee_kind,
        user: { id: grant.user_id.to_s, name: grant.user.name, email: grant.user.email },
        reason: grant.grant_reason,
        granted_by: grant.granted_by_user.name,
        granted_at: PeriodLocks.format_instant(grant.granted_at),
        expires_on: grant.expires_at && PayrollBusinessClock.date_for(grant.expires_at - 1.second).iso8601,
        revoked_by: grant.revoked_by_user&.name,
        revoked_at: PeriodLocks.format_instant(grant.revoked_at),
        revocation_reason: grant.revocation_reason
      }
    end

    def audit!(event, grant, actor:, company:, reason:)
      AuditLog.record!(
        user: actor, organization_id: company.organization_id, company_id: company.id,
        action: "timekeeping_lock_grant##{event}", record_type: "TimekeepingLockGrant", record_id: grant.id,
        subject_name: grant.user.name, event_category: "security",
        metadata: { grantee_user_id: grant.user_id, grantee_kind: grant.grantee_kind,
                    expires_at: grant.expires_at&.iso8601, reason: reason }
      )
    end

    def positive_id!(raw, code, message, status: :unprocessable_entity)
      id = Integer(raw.to_s, 10, exception: false)
      return id if id&.positive? && id <= 2**63 - 1

      raise Error.new(code, message, status: status)
    end

    def normalize_reason!(raw, message)
      text = raw.is_a?(String) ? raw.strip : ""
      return text if text.present? && text.length <= TimekeepingLockGrant::REASON_MAX

      raise Error.new("invalid_reason", message)
    end

    def parse_expiry!(raw)
      return if raw.blank?
      raise ArgumentError unless raw.is_a?(String) && raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      date = Date.iso8601(raw)
      raise ArgumentError if date < PayrollBusinessClock.today

      next_day = date + 1
      Time.find_zone!(PayrollBusinessClock::TIME_ZONE).local(next_day.year, next_day.month, next_day.day)
    rescue ArgumentError
      raise Error.new("invalid_expiry", "Choose a last day that is today or later.")
    end
  end
end
