# frozen_string_literal: true

module AirePayrollCalendar
  # Reopen a pay period time tracking (AIRE) already locked, so managers can
  # approve more time before it locks again at a new time. Recorded as a
  # "reopen" row in the append-only lock-time history, audited, and
  # republished to AIRE in one transaction, like CutoffChange.
  #
  # Allowed only while nothing can have paid the locked hours: the batch was
  # not imported into a pay run here, no late-hours run started from this
  # period, and AIRE has no paycheck, manual allocation, late-hours payment or
  # settlement change for them (AIRE checks those and refuses otherwise). At
  # most MAX_REOPENS per period. The new lock time has the same bounds as
  # Change lock time.
  #
  # While AIRE has not confirmed it, the batch is treated as replaced: it
  # can't be imported (see AirePayrollCalendarPeriod#superseded_batch_ids). If
  # AIRE refuses, the batch stands and the refusal is shown on the card.
  #
  # Lock order: pay period, then time tracking source, then publications, the
  # same as CutoffChange and Publisher. Applying an import holds the pay period
  # lock too, so an import and a reopen can't both pass their checks.
  class LockReopen
    Error = CutoffChange::Error
    Result = CutoffChange::Result
    SUPERSEDED_WARNING = "batch_superseded"

    LOCK_CHANGED = "This lock changed since you opened it. Reload the page and check it again."

    # expected_payroll_batch_id: the locked batch the admin was shown. If it is
    # no longer the live one (another reopen replaced it), nothing is reopened.
    def initialize(pay_period:, reason:, cutoff_at:, actor:, expected_payroll_batch_id: nil, request_id: nil, now: Time.current)
      @pay_period = pay_period
      @expected_payroll_batch_id = expected_payroll_batch_id.to_s.strip.presence
      @reason = reason.to_s.strip
      @requested_cutoff_at = cutoff_at
      @actor = actor
      @request_id = request_id.presence&.downcase
      @now = now
    end

    def call
      result = PayPeriod.transaction(requires_new: true) do
        # NO KEY UPDATE, as Delivery and Publisher take them: a preview or
        # late-hours run holding the source can still insert rows that
        # reference this pay period, so the two can't deadlock.
        @pay_period.lock!(Delivery::ROW_LOCK)
        replay = replay_result
        next replay if replay

        authorize!
        Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: @pay_period)
        calendar_period = @pay_period.aire_payroll_calendar_period
        raise Error, "Publish this pay period to time tracking first" unless calendar_period
        source = calendar_period.time_tracking_source
        source.lock!(Delivery::ROW_LOCK)
        calendar_period.publications.lock.load

        event = validate_state!(calendar_period, source)
        # Compared under the same locks the batch was chosen with.
        raise Error.new(LOCK_CHANGED, status: :conflict) unless event.payroll_batch_id == @expected_payroll_batch_id
        applied = calendar_period.latest_delivered_publication
        cutoff_at = target_cutoff_at(applied)
        contract = source.connector.calendar_contract(@pay_period)
        override = AirePayrollCutoffOverride.create!(
          company: @pay_period.company,
          pay_period: @pay_period,
          aire_payroll_calendar_period: calendar_period,
          action: "reopen",
          cutoff_at: cutoff_at,
          previous_cutoff_at: applied.cutoff_at,
          policy_cutoff_at: contract.policy_cutoff_at,
          reason: @reason,
          requested_via: "cornerstone_payroll",
          set_by: @actor,
          request_id: @request_id,
          superseded_aire_payroll_event: event,
          superseded_payroll_batch_id: event.payroll_batch_id
        )
        publication = Publisher.new(
          pay_period: @pay_period, source: source, actor: @actor, now: @now, supersede_rejected: true, reopen: true
        ).publish!.publication
        unless publication.payload.dig("cutoff_override", "override_id") == override.override_id
          raise Error.new("The reopen could not be published. Refresh and try again.", status: :conflict)
        end
        flag_replaced_previews!(source, event)
        record_audit!(override, publication, event)
        Result.new(override: override, publication: publication, idempotent: false)
      end
      ActiveRecord.after_all_transactions_commit { Publisher.queue_delivery(result.publication.id, now: @now) } unless result.idempotent
      result
    rescue Contract::Error, Publisher::Error => e
      raise Error.new(e.message, status: e.is_a?(Publisher::ConflictError) ? :conflict : :unprocessable_entity)
    rescue ActiveRecord::RecordNotUnique
      replay = PayPeriod.transaction { replay_result }
      return replay if replay

      raise Error.new("Another lock change won the concurrent update. Refresh and try again.", status: :conflict)
    end

    # Why Reopen lock is unavailable, or nil. Mirrors validate_state! without
    # locks, for the pay-run card.
    def self.unavailable_reason(pay_period, now: Time.current)
      calendar_period = pay_period.aire_payroll_calendar_period
      return "Connected payroll is paused" unless ConnectedPayrollMode.enabled?
      return "Publish this period to time tracking first" unless calendar_period

      new(pay_period: pay_period, reason: "check", cutoff_at: nil, actor: nil, now: now)
        .send(:refusal, calendar_period, calendar_period.time_tracking_source)
    end

    private

    # A preview of the replaced batch holds no hours (only applying it does),
    # and apply, corrections and reconciliation all refuse a replaced batch.
    # The flag tells the operator to preview again after the new lock.
    def flag_replaced_previews!(source, event)
      TimeTrackingImport.where(time_tracking_source_id: source.id, external_batch_id: event.payroll_batch_id, status: "previewed")
        .lock.find_each do |import|
          next if Array(import.warnings).any? { |warning| warning["code"] == SUPERSEDED_WARNING }

          import.update!(warnings: Array(import.warnings) + [ {
            "code" => SUPERSEDED_WARNING,
            "message" => "This preview is from a lock that was reopened. Preview again after the new lock."
          } ])
        end
    end

    def replay_result
      return unless @request_id

      override = AirePayrollCutoffOverride.find_by(request_id: @request_id)
      return unless override
      unless override.pay_period_id == @pay_period.id && override.reopen? && override.reason == @reason &&
             override.cutoff_at == requested_cutoff_at
        raise Error.new("This request ID was already used for a different lock change", status: :conflict)
      end

      Result.new(override: override, publication: override.publication || override.aire_payroll_calendar_period.latest_publication,
                 idempotent: true)
    end

    def authorize!
      raise Error, "Enter a reason for reopening the lock" if @reason.blank?
      raise Error, "Keep the reason under #{AirePayrollCutoffOverride::REASON_MAX} characters" if @reason.length > AirePayrollCutoffOverride::REASON_MAX

      company = @pay_period.company
      allowed = @actor && StaffRolePolicy.allowed?(@actor, :manage_time_tracking_lock, company: company) &&
                @actor.payroll_access_allowed? && @actor.can_access_company?(company.id)
      raise Error.new(StaffRolePolicy.error_message(:manage_time_tracking_lock), status: :forbidden) unless allowed
    end

    def validate_state!(calendar_period, source)
      message = refusal(calendar_period, source)
      raise Error.new(message, status: :conflict) if message

      calendar_period.latest_live_event
    end

    # The plain reason a reopen is refused, or nil when it is allowed.
    def refusal(calendar_period, source)
      event = calendar_period.latest_live_event
      applied = calendar_period.latest_delivered_publication
      return "Only scheduled locks can be reopened" if applied && applied.payload.fetch("lock_mode", "scheduled") != "scheduled"
      return "This pay run is already committed, so the lock can't be reopened. Use Pay late hours instead." unless @pay_period.can_edit?
      if calendar_period.lock_reopens.any? { |reopen| reopen.reopen_state(@now) == "blocked" }
        return "The last reopen couldn't finish because these hours were paid here. Ask Cornerstone to check it with time tracking."
      end
      return "Time tracking hasn't locked this period yet" unless event
      return "Wait until Payroll finishes checking the locked hours" unless event.verified?
      if calendar_period.lock_reopens.any? { |reopen| reopen.reopen_state(@now) == "pending" }
        return "The last reopen is still on its way to time tracking. Try again once it's confirmed."
      end
      used = calendar_period.lock_reopens.count { |reopen| reopen.reopen_state(@now) == "applied" }
      if used >= AirePayrollCutoffOverride::MAX_REOPENS
        return "This period was already reopened #{AirePayrollCutoffOverride::MAX_REOPENS} times. Use Pay late hours for anything else."
      end
      if TimeTrackingImport.where(time_tracking_source_id: source.id, external_batch_id: event.payroll_batch_id)
          .where.not(status: "previewed").exists?
        return "These hours were already added to a pay run, so the lock can't be reopened. Use Pay late hours instead."
      end
      if TimeTrackingCorrectionDisposition.where(time_tracking_source_id: source.id, batch_id: event.payroll_batch_id).exists?
        return "An accounting correction was already recorded for these hours, so the lock can't be reopened. Use Pay late hours instead."
      end
      if TimeTrackingLateHoursRun.where(origin_pay_period_id: @pay_period.id).where.not(state: %w[rejected cancelled]).exists?
        return "Late hours from this period are already being paid, so the lock can't be reopened."
      end
      return "Time tracking hasn't confirmed this period's schedule yet" unless applied
      if CutoffChange.earliest_change_at(@now) > Contract.latest_override_at(@pay_period)
        return "It's too close to payday to lock again, so the lock can't be reopened. Use Pay late hours instead."
      end

      nil
    end

    def target_cutoff_at(applied)
      time = requested_cutoff_at
      raise Error, "Choose a time after the period ends" if time < Contract.earliest_override_at(@pay_period)
      raise Error, "Choose a time at least two days before payday" if time > Contract.latest_override_at(@pay_period)
      raise Error, "Choose a time at least 15 minutes from now" if time < @now + CutoffChange::MIN_LEAD
      raise Error, "Choose a time after the current lock" if time <= applied.cutoff_at

      time
    end

    def requested_cutoff_at
      @requested_cutoff_at_time ||= begin
        text = @requested_cutoff_at.to_s
        raise Error, "Choose a new lock time" if text.blank?
        raise Error, "Choose a lock time with a time zone" unless text.match?(/(?:Z|[+-]\d{2}:\d{2})\z/i)

        Time.iso8601(text).in_time_zone(Contract::TIME_ZONE).change(sec: 0)
      rescue ArgumentError
        raise Error, "Choose a valid lock time"
      end
    end

    def guam(time)
      time.in_time_zone(Contract::TIME_ZONE).iso8601
    end

    def record_audit!(override, publication, event)
      AuditLog.record!(
        user: @actor,
        company_id: @pay_period.company_id,
        action: "aire_payroll_calendar#lock_reopened",
        record_type: "AirePayrollCutoffOverride",
        record_id: override.id,
        subject_name: "Time tracking lock for #{@pay_period.start_date.iso8601} to #{@pay_period.end_date.iso8601}",
        event_category: "payroll",
        metadata: {
          pay_period_id: @pay_period.id,
          external_pay_period_id: override.aire_payroll_calendar_period.external_pay_period_id,
          override_id: override.override_id,
          reason: override.reason,
          cutoff_at: guam(override.cutoff_at),
          previous_cutoff_at: guam(override.previous_cutoff_at),
          superseded_event_id: event.event_id,
          superseded_payroll_batch_id: event.payroll_batch_id,
          request_id: override.request_id,
          schedule_version: publication.schedule_version,
          publication_id: publication.publication_id
        }.compact
      )
    end
  end
end
