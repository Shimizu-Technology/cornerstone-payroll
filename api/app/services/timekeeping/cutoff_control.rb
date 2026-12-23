# frozen_string_literal: true

module Timekeeping
  # Lock now, move or reset a pay period's native timekeeping cutoff (p3.06,
  # #879). Mirrors the AIRE lock-time rules (AirePayrollCalendar::CutoffChange)
  # without the AIRE publication:
  # - lock now: only after the period's last day, while the cutoff is ahead;
  # - change: a time inside the approved window (start of the day after the
  #   period ends to 11:59 PM two days before payday) at least MIN_LEAD ahead;
  # - reset: back to the policy cutoff, while that is at least MIN_LEAD ahead.
  # Nothing changes once the cutoff in effect is under MIN_LEAD away.
  #
  # Each change bumps the notice version (a new notice for everyone), writes
  # an append-only event and an audit log row. A retried request_id replays
  # the first result. expected_notice_version refuses a change made from a
  # stale screen. Lock order: Organization -> Company -> switches (see
  # Cutoff.with_enabled_company) -> actor User and their time-lock grant
  # (FOR SHARE) -> TimekeepingCutoff (FOR UPDATE).
  class CutoffControl
    MIN_LEAD = 15.minutes
    UUID_FORMAT = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

    Result = Data.define(:event, :resolved, :replayed)
    Error = Cutoff::Error

    UNAUTHORIZED_MESSAGE = "You aren't set up to change the time cutoff for this company. Ask a Cornerstone organization admin."

    def self.can_manage?(user:, company:, audience: :staff)
      LockAuthority.allowed?(user: user, company: company, audience: audience)
    end

    def self.bounds(pay_period, now:)
      window = Cutoff.window(pay_period)
      {
        earliest_at: [ window[:earliest_at], earliest_change_at(now) ].max.in_time_zone(window[:earliest_at].time_zone),
        latest_at: window[:latest_at],
        lock_now_available_at: window[:earliest_at]
      }
    end

    # The first whole minute at least MIN_LEAD from now.
    def self.earliest_change_at(now)
      lead = now + MIN_LEAD
      rounded = lead.change(sec: 0, usec: 0)
      rounded < lead ? rounded + 1.minute : rounded
    end

    # Why no change is possible right now, or nil.
    def self.unavailable_reason(resolved, now:)
      return "This pay period's cutoff has passed" if resolved.cutoff_at <= now
      return "The cutoff is less than 15 minutes away, so it can no longer change" if resolved.cutoff_at < now + MIN_LEAD

      window = Cutoff.window(resolved.pay_period)
      # Nothing to choose when the latest allowed time has passed, comes before
      # the earliest time a change could take effect, or the window is empty.
      if window[:latest_at] <= now || window[:latest_at] < earliest_change_at(now) || window[:latest_at] < window[:earliest_at]
        return "It is too close to payday to change the cutoff"
      end

      nil
    end

    def self.capabilities(resolved, now:)
      reason = unavailable_reason(resolved, now: now)
      window = Cutoff.window(resolved.pay_period)
      {
        can_lock_now: reason.nil? && now >= window[:earliest_at],
        can_change: reason.nil?,
        can_reset: reason.nil? && resolved.source == "override" && resolved.policy_cutoff_at.present? &&
          resolved.policy_cutoff_at >= now + MIN_LEAD,
        unavailable_reason: reason
      }
    end

    def initialize(company:, actor:, pay_period_id:, action:, reason:, request_id:, expected_notice_version:,
                   cutoff_at: nil, now: nil, audience: :staff)
      @audience = audience
      @company = company
      @actor = actor
      @pay_period_id = pay_period_id
      @action = action.to_s
      @reason = reason.to_s.strip
      @request_id = request_id.to_s.strip.downcase
      @expected_notice_version = expected_notice_version
      @requested_cutoff_at = cutoff_at
      @now = now
    end

    def call
      # Who may change the cutoff is answered before the payload is looked at,
      # so someone who may not change it gets a 403, never a 422, and is told
      # nothing about the request. Checked again under the locks below.
      authorize!(@actor, @company)
      validate_input!
      Cutoff.with_enabled_company(@company) do |locked_company|
        basis = lock_and_authorize_actor!(locked_company)

        replay = replay_result(locked_company)
        next replay if replay

        pay_period = PayPeriod.where(company_id: locked_company.id).portal_submission_runs.where.not(status: "committed")
          .find_by(id: @pay_period_id)
        raise Error.new("pay_period_not_found", "This pay period is not open for timekeeping.", status: :not_found) unless pay_period
        block = PeriodOwnershipFence.native_period_block(pay_period: pay_period)
        raise Error.new(block.code, block.message, status: :conflict) if block

        row = TimekeepingCutoff.create_or_find_by!(company_id: locked_company.id, pay_period_id: pay_period.id)
        row.lock!
        # A retry that waited on this row's lock behind the request it repeats
        # is that request's replay, not a stale change.
        replay = replay_result(locked_company)
        next replay if replay

        unless row.notice_version == @expected_notice_version
          raise Error.new("cutoff_changed", "Someone else changed this cutoff. Refresh and try again.", status: :conflict)
        end

        resolved = Cutoff.resolve(pay_period, row: row)
        raise Error.new("cutoff_unavailable", "Confirm this pay period's pay schedule before changing its cutoff.") unless resolved

        # The write window is judged now, after the lock waits and the replay
        # checks: a request that waited behind another change must not be
        # accepted on the clock reading from before it queued. An injected now
        # (tests) is used as is.
        now = @now || Time.current
        reason = self.class.unavailable_reason(resolved, now: now)
        raise Error.new("cutoff_unavailable", reason, status: :conflict) if reason

        target = target_cutoff_at(resolved, now)
        previous = resolved.cutoff_at
        if @action == "reset"
          row.update!(cutoff_source: "policy", override_cutoff_at: nil, notice_version: row.notice_version + 1)
        else
          row.update!(cutoff_source: "override", override_cutoff_at: target, notice_version: row.notice_version + 1)
        end
        event = TimekeepingCutoffEvent.create!(
          company_id: locked_company.id, timekeeping_cutoff: row, pay_period: pay_period, actor_user: @actor,
          actor_kind: ActorVisibility.kind_for_write(audience: @audience, user: @actor),
          action: @action, previous_cutoff_at: previous, cutoff_at: target, policy_cutoff_at: resolved.policy_cutoff_at || target,
          reason: @reason, request_id: @request_id, notice_version: row.notice_version
        )
        record_audit!(locked_company, event, resolved.time_zone, basis)
        Result.new(event: event, resolved: Cutoff.resolve(pay_period, row: row), replayed: false)
      end
    rescue ActiveRecord::RecordNotUnique
      replay = Cutoff.with_enabled_company(@company) { |locked_company| replay_result(locked_company) }
      return replay if replay

      raise Error.new("cutoff_changed", "Another cutoff change won the concurrent update. Refresh and try again.", status: :conflict)
    end

    private

    def authorize!(user, company, lock: nil)
      basis = LockAuthority.basis(user: user, company: company, audience: @audience, lock: lock)
      return basis if basis

      raise Error.new("cutoff_forbidden", UNAUTHORIZED_MESSAGE, status: :forbidden)
    end

    # A deactivation, removed assignment or revoked grant either committed
    # before this and is seen here, or waits for the change to finish.
    def lock_and_authorize_actor!(locked_company)
      @actor = User.lock("FOR SHARE").find_by(id: @actor.id)
      locked_company.company_assignments.where(user_id: @actor&.id).lock("FOR SHARE").load
      authorize!(@actor, locked_company, lock: "FOR SHARE")
    end

    def validate_input!
      raise Error.new("invalid_action", "Choose lock now, change, or reset") unless TimekeepingCutoffEvent::ACTIONS.include?(@action)
      raise Error.new("invalid_reason", "Enter a reason for the change") if @reason.blank?
      if @reason.length > TimekeepingCutoffEvent::REASON_MAX
        raise Error.new("invalid_reason", "Keep the reason under #{TimekeepingCutoffEvent::REASON_MAX} characters")
      end
      raise Error.new("invalid_request_id", "Refresh and try again.") unless @request_id.match?(UUID_FORMAT)
      raise Error.new("invalid_pay_period", "Choose a pay period.") unless @pay_period_id.to_s.match?(/\A[1-9]\d{0,18}\z/)

      @expected_notice_version = Integer(@expected_notice_version.to_s, 10)
      raise ArgumentError if @expected_notice_version.negative?
    rescue ArgumentError, TypeError
      raise Error.new("invalid_notice_version", "Refresh and try again.")
    end

    def replay_result(locked_company)
      event = TimekeepingCutoffEvent.find_by(company_id: locked_company.id, request_id: @request_id)
      return unless event

      same = event.pay_period_id == @pay_period_id.to_i && event.action == @action && event.reason == @reason &&
        (@action != "change" || event.cutoff_at == requested_change_time)
      raise Error.new("request_reused", "This request was already used for a different cutoff change.", status: :conflict) unless same

      Result.new(event: event, resolved: Cutoff.resolve(event.pay_period), replayed: true)
    end

    def target_cutoff_at(resolved, now)
      window = Cutoff.window(resolved.pay_period)
      case @action
      when "lock_now"
        if now < window[:earliest_at]
          raise Error.new("lock_now_unavailable", "End cutoff now is available after the period ends (#{window[:earliest_at].strftime('%b %-d')})")
        end

        now.in_time_zone(resolved.time_zone).change(usec: 0)
      when "change"
        time = requested_change_time
        raise Error.new("cutoff_outside_window", "Choose a time after the period ends") if time < window[:earliest_at]
        raise Error.new("cutoff_outside_window", "Choose a time at least two days before payday") if time > window[:latest_at]
        raise Error.new("cutoff_too_soon", "Choose a time at least 15 minutes from now") if time < now + MIN_LEAD
        raise Error.new("cutoff_unchanged", "That is already the cutoff") if time == resolved.cutoff_at

        time
      when "reset"
        raise Error.new("cutoff_already_default", "This pay period already uses the schedule's cutoff") unless resolved.source == "override"
        policy = resolved.policy_cutoff_at
        raise Error.new("cutoff_unavailable", "Confirm this pay period's pay schedule before resetting its cutoff.") unless policy
        raise Error.new("cutoff_too_soon", "The schedule's cutoff is less than 15 minutes away. Use End cutoff now instead.") if policy < now + MIN_LEAD

        policy
      end
    end

    def requested_change_time
      @requested_change_time ||= begin
        text = @requested_cutoff_at.to_s
        raise Error.new("invalid_cutoff_at", "Choose a new cutoff time") if text.blank?
        raise Error.new("invalid_cutoff_at", "Choose a cutoff time with a time zone") unless text.match?(/(?:Z|[+-]\d{2}:\d{2})\z/i)

        Time.iso8601(text).change(sec: 0)
      rescue ArgumentError
        raise Error.new("invalid_cutoff_at", "Choose a valid cutoff time")
      end
    end

    def record_audit!(company, event, zone, basis)
      AuditLog.record!(
        user: @actor,
        company_id: company.id,
        action: "timekeeping_cutoff##{event.action}",
        record_type: "TimekeepingCutoffEvent",
        record_id: event.id,
        subject_name: "Timekeeping cutoff for #{event.pay_period.start_date.iso8601} to #{event.pay_period.end_date.iso8601}",
        event_category: "configuration",
        metadata: {
          pay_period_id: event.pay_period_id,
          change: event.action,
          cutoff_at: Cutoff.format_time(event.cutoff_at, zone),
          previous_cutoff_at: Cutoff.format_time(event.previous_cutoff_at, zone),
          policy_cutoff_at: Cutoff.format_time(event.policy_cutoff_at, zone),
          notice_version: event.notice_version,
          reason: event.reason,
          request_id: event.request_id,
          authority: basis.metadata
        }
      )
    end
  end
end
