# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  # Timekeeping period locks (p2.09). A reviewer closes a date range once its
  # time is reviewed; routine writes dated in it are then refused with
  # period_locked: clock actions, breaks, recovery, staff-assisted time, work
  # lines, time-only entries, review decisions and corrections. Someone with
  # time-lock rights (Timekeeping::LockAuthority: organization admins, and
  # people granted it for this company) can amend locked time through the shift
  # review correction route by acknowledging the lock, which records the
  # override, or unlock the period with a reason. Both are audited.
  #
  # Lock order: Organization (FOR SHARE) -> Company (FOR NO KEY UPDATE) ->
  # CompanyModuleSwitch (FOR SHARE) -> actor User (FOR SHARE) -> their
  # TimekeepingLockGrant (FOR SHARE). Every timekeeping
  # write takes Company FOR SHARE first, which conflicts with FOR NO KEY UPDATE,
  # so a lock or unlock waits for writes already in flight and every later
  # write reads the new state. Foreign key checks (FOR KEY SHARE) don't wait.
  class PeriodLocks
    include ManagementAudience

    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    CONTROLLER_PATH = "api/v1/admin/timekeeping_period_locks"
    LOCKED_CODE = "period_locked"
    LOCKED_MESSAGE = "This time is in a locked period. Someone who can lock time for this company needs to unlock it first."
    UNAUTHORIZED_MESSAGE = "You aren't set up to lock or unlock time for this company. Ask a Cornerstone organization admin."
    LIST_LIMIT = 100

    Error = Timekeeping::ShiftReview::Error
    ForbiddenError = Timekeeping::ShiftReview::ForbiddenError
    NotFoundError = Timekeeping::ShiftReview::NotFoundError
    ValidationError = Timekeeping::ShiftReview::ValidationError
    ConflictError = Timekeeping::ShiftReview::ConflictError

    Result = Data.define(:status_code, :payload, :replayed)

    class << self
      # The first locked period overlapping [from, to], read under the
      # caller's Company FOR SHARE lock.
      def covering_lock(company_id:, from:, to:)
        return nil unless from && to

        TimekeepingPeriodLock.locked.where(company_id: company_id).covering_range(from, to).order(:starts_on, :id).first
      end

      # Raises error_class (any timekeeping ConflictError) when a locked
      # period overlaps the dates. `extra` adds details to the refusal.
      def assert_unlocked!(company_id:, from:, to:, error_class:, extra: {})
        lock = covering_lock(company_id: company_id, from: from, to: to)
        return unless lock

        raise error_class.new(LOCKED_CODE, LOCKED_MESSAGE, details: { "locked_period" => serialize_brief(lock) }.merge(extra))
      end

      # Every date a shift counts on: its own dates (an open shift counts to
      # today) and any corrected dates passed in.
      def shift_dates(shift, *corrections, today: PayrollBusinessClock.today)
        dates = [ shift.clock_in_work_date, shift.clock_out_work_date || [ today, shift.clock_in_work_date ].max ]
        corrections.compact.each do |correction|
          dates << correction[:clock_in_work_date] << correction[:clock_out_work_date]
        end
        dates.compact.minmax
      end

      def can_lock?(user:, company:, audience: :staff)
        Timekeeping::LockAuthority.allowed?(audience: audience, user: user, company: company)
      end

      def can_override?(user:, company:, audience: :staff)
        Timekeeping::LockAuthority.allowed?(audience: audience, user: user, company: company)
      end

      def serialize_brief(lock)
        {
          "id" => lock.id.to_s,
          "starts_on" => lock.starts_on.iso8601,
          "ends_on" => lock.ends_on.iso8601
        }
      end

      # A lock as this audience may see it. Staff get every name and reason;
      # anyone else gets "Cornerstone" and no reason for the firm's own
      # changes, and names and reasons only from their company's team
      # (Timekeeping::ActorVisibility). own_team_ids comes from
      # ActorVisibility.own_team_ids; left out, nobody counts as the team.
      def serialize(lock, audience:, own_team_ids: Set.new)
        locked_detail = ActorVisibility.detail_visible?(audience, lock.locked_by_user_id, own_team_ids)
        unlocked_detail = ActorVisibility.detail_visible?(audience, lock.unlocked_by_user_id, own_team_ids)
        unlocked = lock.unlocked_by_user_id.present? || lock.unlocked_at.present?
        serialize_brief(lock).merge(
          "status" => lock.status,
          "lock_reason" => locked_detail ? lock.lock_reason : nil,
          "locked_at" => format_instant(lock.locked_at),
          "locked_by" => locked_detail ? actor_name(lock.locked_by_user) : ActorVisibility::CORNERSTONE_LABEL,
          "locked_by_kind" => ActorVisibility.kind(lock.locked_by_user_id, own_team_ids),
          "unlock_reason" => unlocked_detail ? lock.unlock_reason : nil,
          "unlocked_at" => format_instant(lock.unlocked_at),
          "unlocked_by" => if !unlocked then nil
                           elsif unlocked_detail then lock.unlocked_by_user && actor_name(lock.unlocked_by_user)
                           else ActorVisibility::CORNERSTONE_LABEL
                           end,
          "unlocked_by_kind" => unlocked ? ActorVisibility.kind(lock.unlocked_by_user_id, own_team_ids) : nil
        )
      end

      def format_instant(instant)
        instant&.in_time_zone(PayrollBusinessClock::TIME_ZONE)&.iso8601
      end

      private

      def actor_name(user)
        user&.name.presence || user&.email
      end
    end

    def workspace_payload(company:, actor:)
      require_module_on!(company)
      # Reviewers see the locks; someone granted only time-lock rights does too.
      allowed = self.class.can_lock?(audience: @audience, user: actor, company: company)
      unless allowed || Timekeeping::ShiftReview.can_review_company?(audience: @audience, user: actor, company: company,
          request_method: "GET", action_name: "index", controller_path: CONTROLLER_PATH)
        raise ForbiddenError.new("review_unauthorized", "You are not authorized to see timekeeping period locks for this company.")
      end

      locks = TimekeepingPeriodLock.where(company_id: company.id).includes(:locked_by_user, :unlocked_by_user)
        .order(starts_on: :desc, id: :desc).limit(LIST_LIMIT).to_a
      {
        "timezone" => PayrollBusinessClock::TIME_ZONE,
        "can_lock" => allowed,
        "can_unlock" => allowed,
        "can_correct_locked_time" => allowed,
        "locks" => present(company.id, locks)
      }
    end

    def lock!(company:, actor:, starts_on:, ends_on:, reason:, action_key:)
      key = normalize_action_key!(action_key)
      from = parse_date!(starts_on, label: "start")
      to = parse_date!(ends_on, label: "end")
      normalized_reason = normalize_reason!(reason, "Give the reason you are locking this period.")
      raise ValidationError.new("invalid_period", "The end date can't be before the start date.") if to < from
      if (to - from).to_i > TimekeepingPeriodLock::MAX_SPAN_DAYS
        raise ValidationError.new("invalid_period", "Lock at most #{TimekeepingPeriodLock::MAX_SPAN_DAYS} days at a time.")
      end
      if to >= PayrollBusinessClock.today
        raise ValidationError.new("period_not_ended", "Lock only days that have ended. Today and later days are still open for time.")
      end

      with_lock_writes(company: company, actor: actor, refusal_code: "period_lock_unauthorized") do |locked_company, fresh_actor, basis|
        fingerprint = Digest::SHA256.hexdigest(JSON.generate(
          { version: 1, action: "lock", company_id: locked_company.id, actor_user_id: fresh_actor.id,
            starts_on: from.iso8601, ends_on: to.iso8601, reason: normalized_reason }
        ))
        existing = TimekeepingPeriodLock.find_by(company_id: locked_company.id, action_key: key)
        if existing
          unless ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
            raise ConflictError.new("action_key_conflict", "This action key was already used for a different lock.")
          end

          next Result.new(status_code: 200, payload: { "lock" => present(locked_company.id, [ existing ]).first }, replayed: true)
        end

        overlapping = self.class.covering_lock(company_id: locked_company.id, from: from, to: to)
        if overlapping
          raise ConflictError.new("period_lock_overlap", "Part of this range is already locked.",
            details: { "locked_period" => self.class.serialize_brief(overlapping) })
        end

        open_shifts = TimekeepingShift.active.where(company_id: locked_company.id).where(clock_in_work_date: ..to)
        if open_shifts.exists?
          raise ConflictError.new("period_has_open_shifts",
            "Someone is still clocked in during this range. Close or correct their open shift before locking it.",
            details: { "open_shift_count" => open_shifts.count })
        end

        now = Time.current.floor(6)
        lock = TimekeepingPeriodLock.create!(
          company: locked_company, starts_on: from, ends_on: to, status: "locked", lock_reason: normalized_reason,
          locked_by_user: fresh_actor, locked_at: now, action_key: key, request_fingerprint: fingerprint
        )
        AuditLog.record!(
          user: fresh_actor, organization_id: locked_company.organization_id, company_id: locked_company.id,
          action: "timekeeping_period_lock#lock", record_type: "TimekeepingPeriodLock", record_id: lock.id,
          metadata: { starts_on: from.iso8601, ends_on: to.iso8601, reason: normalized_reason, authority: basis.metadata }
        )
        Result.new(status_code: 201, payload: { "lock" => present(locked_company.id, [ lock ]).first }, replayed: false)
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::StatementInvalid => error
      raise unless error.is_a?(ActiveRecord::RecordNotUnique) || error.cause.is_a?(PG::ExclusionViolation)
      raise ConflictError.new("action_key_conflict", "This action key was already used. Refresh and try again.") if error.message.include?("action_key")

      raise ConflictError.new("period_lock_overlap", "Part of this range is already locked. Refresh and try again.")
    end

    def unlock!(company:, actor:, lock_id:, reason:, action_key:)
      key = normalize_action_key!(action_key)
      id = Integer(lock_id.to_s, 10, exception: false)
      raise NotFoundError.new("period_lock_not_found", "That lock wasn't found.") unless id&.positive? && id <= 2**63 - 1

      normalized_reason = normalize_reason!(reason, "Give the reason you are unlocking this period.")

      with_lock_writes(company: company, actor: actor, refusal_code: "period_unlock_unauthorized") do |locked_company, fresh_actor, basis|
        lock = TimekeepingPeriodLock.where(company_id: locked_company.id).lock("FOR UPDATE").find_by(id: id)
        raise NotFoundError.new("period_lock_not_found", "That lock wasn't found.") unless lock

        unless lock.locked?
          if lock.unlock_action_key.present? && ActiveSupport::SecurityUtils.secure_compare(lock.unlock_action_key, key) &&
              lock.unlocked_by_user_id == fresh_actor.id && lock.unlock_reason == normalized_reason
            next Result.new(status_code: 200, payload: { "lock" => present(locked_company.id, [ lock ]).first }, replayed: true)
          end

          raise ConflictError.new("period_already_unlocked", "This period was already unlocked. Refresh to see who unlocked it.",
            details: { "lock" => present(locked_company.id, [ lock ]).first })
        end

        lock.update!(status: "unlocked", unlock_reason: normalized_reason, unlocked_by_user: fresh_actor,
          unlocked_at: Time.current.floor(6), unlock_action_key: key)
        AuditLog.record!(
          user: fresh_actor, organization_id: locked_company.organization_id, company_id: locked_company.id,
          action: "timekeeping_period_lock#unlock", record_type: "TimekeepingPeriodLock", record_id: lock.id,
          metadata: { starts_on: lock.starts_on.iso8601, ends_on: lock.ends_on.iso8601, reason: normalized_reason, authority: basis.metadata }
        )
        Result.new(status_code: 200, payload: { "lock" => present(locked_company.id, [ lock ]).first }, replayed: false)
      end
    rescue ActiveRecord::RecordNotUnique
      raise ConflictError.new("action_key_conflict", "This action key was already used. Refresh and try again.")
    end

    private

    def with_lock_writes(company:, actor:, refusal_code:)
      raise ForbiddenError if Current.view_as_grant.present?
      raise ForbiddenError unless company.is_a?(Company) && actor.is_a?(User)

      TimekeepingPeriodLock.transaction do
        ActiveRecord::Base.uncached do
          CompanyFeatures.without_cache do
            locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
            locked_company = Company.lock("FOR NO KEY UPDATE").find(company.id)
            raise ForbiddenError unless locked_company.organization_id == locked_organization.id
            raise ForbiddenError unless locked_organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?

            locked_company.association(:organization).target = locked_organization
            ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
              fresh_actor = User.lock("FOR SHARE").find_by(id: actor.id)
              raise ForbiddenError unless fresh_actor

              locked_company.company_assignments.where(user_id: fresh_actor.id).lock("FOR SHARE").load
              fresh_actor.association(:organization).target = locked_organization if fresh_actor.organization_id == locked_organization.id
              fresh_actor.association(:company).target = locked_company if fresh_actor.company_id == locked_company.id
              basis = Timekeeping::LockAuthority.basis(audience: @audience, user: fresh_actor, company: locked_company, lock: "FOR SHARE")
              raise ForbiddenError.new(refusal_code, UNAUTHORIZED_MESSAGE) unless basis

              yield locked_company, fresh_actor, basis
            end
          end
        end
      end
    end

    def require_module_on!(company)
      raise ModuleSwitch::Off, SWITCH_KEY unless company && ModuleSwitch.on?(company, SWITCH_KEY)
    end

    def normalize_action_key!(raw)
      text = raw.to_s.strip
      return text if text.match?(Timekeeping::PhoneClock::ACTION_KEY_PATTERN)

      raise ValidationError.new("invalid_action_key", "Supply a valid action key.")
    end

    def normalize_reason!(raw, message)
      text = raw.is_a?(String) ? raw.strip : ""
      return text if text.present? && text.length <= Timekeeping::PhoneClock::MAX_REASON_LENGTH

      raise ValidationError.new("invalid_reason", message)
    end

    def parse_date!(raw, label:)
      text = raw.to_s.strip
      raise ArgumentError unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(text)
    rescue ArgumentError, Date::Error
      raise ValidationError.new("invalid_period", "Enter the #{label} date as YYYY-MM-DD.")
    end

    # Locks as this service's audience may see them, reading who is on the
    # company's own team once.
    def present(company_id, locks)
      actors = locks.flat_map { |lock| [ lock.locked_by_user, lock.unlocked_by_user ] }
      own_team = ActorVisibility.own_team_ids(company_id, actors)
      locks.map { |lock| self.class.serialize(lock, audience: @audience, own_team_ids: own_team) }
    end
  end
end
