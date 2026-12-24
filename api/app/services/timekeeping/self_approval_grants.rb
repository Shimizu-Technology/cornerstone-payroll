# frozen_string_literal: true

module Timekeeping
  # Turns "Approvers can approve their own time" on or off for one named
  # approver in one company. Timekeeping::SelfApproval decides what a grant
  # allows each time a shift is reviewed; this only writes the grants.
  #
  # Per approver, not company-wide: a company with one owner and one head
  # instructor who both approve time names those two, and anyone added as a
  # reviewer later still needs a second person to approve their time.
  #
  # Who may change it: staff with Client management for the company
  # (manage_client_administration), the same people who set up who reviews
  # time. Nobody can turn it on for themselves (also a database check).
  #
  # Lock order: Organization (FOR SHARE) -> Company (FOR NO KEY UPDATE) -> User rows in id order
  # (FOR SHARE) -> grant. A review holds the grant row FOR SHARE, so a revoke
  # waits for a review in flight and is seen by every later one.
  class SelfApprovalGrants
    CAPABILITY = :manage_client_administration
    CANDIDATE_LIMIT = 200
    LIST_LIMIT = 100

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, message, status: :unprocessable_entity)
        @code = code
        @status = status
        super(message)
      end
    end

    # Firm staff for this company exactly as time-lock administration checks
    # them (LockAuthority.staff_for_company?: an active login with payroll
    # access, an active and operating company that isn't a practice copy, in
    # an active organization they belong to, and an active assignment unless
    # they are an organization admin), plus Client management for it.
    def self.can_administer?(user:, company:)
      return false if Current.view_as_grant.present?
      return false unless user.is_a?(User) && company.is_a?(Company)

      LockAuthority.staff_for_company?(user, company) &&
        StaffRolePolicy.allowed?(user, :staff_workspace) && StaffRolePolicy.allowed?(user, CAPABILITY, company: company)
    end

    # Someone who approves time for the company right now: an active reviewer
    # in one of its review groups, or a client manager (who reviews every
    # shift in the company).
    def self.approver?(user, company)
      return false unless user.is_a?(User) && company.is_a?(Company) && user.active?

      return true if ClientAccess.manager?(user, company)

      TimekeepingReviewGroupReviewer.active.where(company_id: company.id, user_id: user.id).exists? &&
        ShiftReview.can_review_company?(user: user, company: company)
    end

    def initialize(company:, actor:)
      @company = company
      @actor = actor
    end

    def workspace_payload
      authorize!(@actor, @company)
      rows = TimekeepingSelfApprovalGrant.where(company_id: @company.id).includes(:user, :granted_by_user, :revoked_by_user)
      grants = rows.active.order(granted_at: :desc, id: :desc).to_a +
        rows.where.not(revoked_at: nil).order(revoked_at: :desc, id: :desc).limit(LIST_LIMIT).to_a
      { enabled: grants.any? { |grant| !grant.revoked? }, grants: grants.map { |grant| serialize(grant) }, candidates: candidates(grants) }
    end

    def grant!(user_id:, reason:)
      text = normalize_reason!(reason, "Say why this approver may approve their own time.")
      target_id = positive_id!(user_id, "invalid_user", "Choose an approver.")

      with_locked_company(target_id) do |company, actor, users|
        target = users[target_id]
        if target.nil? || target.id == actor.id || !eligible?(target, company)
          raise Error.new("invalid_user", "Choose someone who approves time for this company and has their own employee record here. You can't choose yourself.")
        end

        if TimekeepingSelfApprovalGrant.active.where(company_id: company.id, user_id: target.id).lock("FOR UPDATE").exists?
          raise Error.new("self_approval_grant_exists", "#{target.name} can already approve their own time here.", status: :conflict)
        end

        grant = TimekeepingSelfApprovalGrant.create!(
          company: company, user: target, grant_reason: text, granted_by_user: actor, granted_at: Time.current.floor(6)
        )
        audit!("granted", grant, actor: actor, company: company, reason: text)
        serialize(grant)
      end
    rescue ActiveRecord::RecordNotUnique
      raise Error.new("self_approval_grant_exists", "This approver can already approve their own time. Refresh to see it.", status: :conflict)
    end

    def revoke!(grant_id:, reason:)
      text = normalize_reason!(reason, "Say why you are turning this off.")
      id = positive_id!(grant_id, "self_approval_grant_not_found", "That setting wasn't found.", status: :not_found)

      with_locked_company do |company, actor, _users|
        grant = TimekeepingSelfApprovalGrant.where(company_id: company.id).lock("FOR UPDATE").find_by(id: id)
        raise Error.new("self_approval_grant_not_found", "That setting wasn't found.", status: :not_found) unless grant
        raise Error.new("self_approval_grant_revoked", "This was already turned off. Refresh to see who did it.", status: :conflict) if grant.revoked?

        grant.update!(revoked_at: Time.current.floor(6), revoked_by_user: actor, revocation_reason: text)
        audit!("revoked", grant, actor: actor, company: company, reason: text)
        serialize(grant)
      end
    end

    private

    def with_locked_company(*user_ids)
      authorize!(@actor, @company)
      TimekeepingSelfApprovalGrant.transaction do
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
      raise forbidden unless self.class.can_administer?(user: user, company: company)
    end

    def forbidden
      Error.new("self_approval_grants_forbidden", "Only staff with Client management for this company can change this.", status: :forbidden)
    end

    # An approver here with their own employee record in this company: the
    # only people for whom self-approval means anything.
    def eligible?(user, company)
      EmployeeAccountLink.where(company_id: company.id, user_id: user.id).exists? && self.class.approver?(user, company)
    end

    def candidates(grants)
      held = grants.reject(&:revoked?).map(&:user_id)
      linked = EmployeeAccountLink.where(company_id: @company.id).select(:user_id)
      # Narrow in SQL to people approver? could accept, then apply approver?
      # before the limit: page through in name order until the list is full, so
      # neither employee logins nor client managers without access to this
      # company can crowd an eligible approver out.
      reviewers = TimekeepingReviewGroupReviewer.active.where(company_id: @company.id).select(:user_id)
      client_managers = User.where(role: :client, client_access_level: "manager", organization_id: @company.organization_id)
      potential = User.where(id: reviewers).or(client_managers)
      scope = User.active.where(id: linked).where(id: potential.select(:id)).where.not(id: held + [ @actor.id ]).order(:name, :id)
      rows = []
      offset = 0
      loop do
        page = scope.offset(offset).limit(CANDIDATE_LIMIT).to_a
        page.each do |user|
          rows << { id: user.id.to_s, name: user.name, email: user.email } if self.class.approver?(user, @company)
          return rows if rows.size >= CANDIDATE_LIMIT
        end
        return rows if page.size < CANDIDATE_LIMIT

        offset += CANDIDATE_LIMIT
      end
    end

    # in_effect is the live answer: a grant does nothing for someone who no
    # longer approves time or no longer has an employee record here.
    def serialize(grant)
      {
        id: grant.id.to_s,
        status: grant.revoked? ? "revoked" : "active",
        in_effect: !grant.revoked? && eligible?(grant.user, @company),
        user: { id: grant.user_id.to_s, name: grant.user.name, email: grant.user.email },
        reason: grant.grant_reason,
        granted_by: grant.granted_by_user.name,
        granted_at: PeriodLocks.format_instant(grant.granted_at),
        revoked_by: grant.revoked_by_user&.name,
        revoked_at: PeriodLocks.format_instant(grant.revoked_at),
        revocation_reason: grant.revocation_reason
      }
    end

    def audit!(event, grant, actor:, company:, reason:)
      AuditLog.record!(
        user: actor, organization_id: company.organization_id, company_id: company.id,
        action: "timekeeping_self_approval_grant##{event}", record_type: "TimekeepingSelfApprovalGrant", record_id: grant.id,
        subject_name: grant.user.name, event_category: "security",
        metadata: { approver_user_id: grant.user_id, setting: "approvers_can_approve_own_time", enabled: event == "granted", reason: reason }
      )
    end

    def positive_id!(raw, code, message, status: :unprocessable_entity)
      id = Integer(raw.to_s, 10, exception: false)
      return id if id&.positive? && id <= 2**63 - 1

      raise Error.new(code, message, status: status)
    end

    def normalize_reason!(raw, message)
      text = raw.is_a?(String) ? raw.strip : ""
      return text if text.present? && text.length <= TimekeepingSelfApprovalGrant::REASON_MAX

      raise Error.new("invalid_reason", message)
    end
  end
end
