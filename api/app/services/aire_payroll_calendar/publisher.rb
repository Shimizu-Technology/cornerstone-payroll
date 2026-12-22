# frozen_string_literal: true

module AirePayrollCalendar
  class Publisher
    class Error < StandardError; end
    class ConflictError < Error; end

    Result = Data.define(:calendar_period, :publication, :created)
    # AIRE can deliver a lock-now publication this long after the chosen instant.
    LOCK_NOW_GRACE = 30.minutes

    # integration_authorized: the caller already authenticated an AIRE admin
    # through the source credential (see CutoffChange); no Cornerstone user.
    # supersede_rejected: publish a new version even when AIRE did not apply one
    # with the same contract (a repeated reset changes no contract field), and
    # stop delivering every older undelivered version: the new one replaces it.
    # reopen: LockReopen republishes a period AIRE already locked, with a new
    # cutoff that is still ahead; only that may follow a passed cutoff.
    def initialize(pay_period:, source:, actor:, now: Time.current, integration_authorized: false, supersede_rejected: false,
                   reopen: false)
      @pay_period = pay_period
      @source = source
      @actor = actor
      @now = now
      @integration_authorized = integration_authorized
      @supersede_rejected = supersede_rejected
      @reopen = reopen
    end

    def call
      result = publish_transaction!
      self.class.queue_delivery(result.publication.id, now: @now) if result.created
      result
    end

    # Publishes inside the caller's transaction. Call queue_delivery after commit.
    def publish!
      publish_transaction!
    end

    def self.queue_delivery(publication_id, now: Time.current)
      AirePayrollCalendarPublication.dispatch_one!(publication_id, now: now)
    rescue StandardError => e
      Rails.logger.error("Time tracking calendar publication was retained but could not be queued: #{e.class}: #{e.message}")
    end

    def self.lock_now_deliverable?(payload, now)
      payload.dig("cutoff_override", "action") == "lock_now" && Time.iso8601(payload.fetch("cutoff_at")) >= now - LOCK_NOW_GRACE
    end

    private

    def publish_transaction!
      conflict_attempts = 0

      begin
        # A savepoint, so a unique-key race inside CutoffChange's transaction
        # rolls back only this attempt and the retry runs on a usable connection.
        PayPeriod.transaction(requires_new: true) do
          # NO KEY UPDATE for both rows (see Delivery::ROW_LOCK): exclusive among
          # writers, but a preview or late-hours run holding the source can still
          # insert rows referencing this pay period, so the two can't deadlock.
          @pay_period.lock!(Delivery::ROW_LOCK)
          # Retired history is reference evidence for a period, never its live run.
          raise Error, "Retired payroll history can't be published to time tracking. Publish the period's live pay run instead." if @pay_period.retired_history?
          @source.lock!(Delivery::ROW_LOCK)
          unless @integration_authorized || StaffRolePolicy.allowed?(@actor, :manage_client_configuration, company: @pay_period.company)
            raise Error, "Client configuration access required"
          end
          # A precreated draft, published calendar or delayed delivery cannot
          # claim a period native timekeeping owns (p3.16, #889).
          Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: @pay_period)
          validate_source!
          @source.connector.calendar_contract(@pay_period).validate!

          calendar_period = find_or_create_calendar_period!
          latest = calendar_period.publications.lock.reorder(schedule_version: :desc).first
          contract_fields = @source.connector.calendar_contract(@pay_period).payload

          if latest && same_contract?(latest.payload, contract_fields) && !(@supersede_rejected && latest.supersedable?(@now))
            return Result.new(calendar_period: calendar_period, publication: latest, created: false)
          end
          if contract_fields["lock_mode"] != "manual" && Time.iso8601(contract_fields.fetch("cutoff_at")) <= @now &&
             !self.class.lock_now_deliverable?(contract_fields, @now)
            raise ConflictError, "This period's time tracking cutoff has already passed. Create a correction or supplemental run instead."
          end
          # Judge by the cutoff AIRE applied, even when a newer version is pending or refused.
          applied = latest&.delivered? ? latest : calendar_period.latest_delivered_publication
          if applied && applied.cutoff_at <= @now && !(@reopen && contract_fields.dig("cutoff_override", "action") == "reopen")
            raise ConflictError, "This time tracking cutoff has passed, so its published dates cannot be changed. Create a correction or supplemental run instead."
          end

          version = latest ? latest.schedule_version + 1 : 1
          publication_id = SecureRandom.uuid
          payload = contract_fields.merge(
            "schedule_version" => version,
            "publication_id" => publication_id
          )
          publication = calendar_period.publications.create!(
            created_by: @actor,
            schedule_version: version,
            publication_id: publication_id,
            payload: payload,
            payload_checksum: TimeTracking::CanonicalPayload.checksum(payload),
            next_delivery_attempt_at: @now
          )
          record_audit!(calendar_period, publication)
          supersede_undelivered!(calendar_period, publication) if @supersede_rejected

          Result.new(calendar_period: calendar_period, publication: publication, created: true)
        end
      rescue ActiveRecord::RecordNotUnique
        conflict_attempts += 1
        retry if conflict_attempts < 2

        raise ConflictError, "Another calendar publication won the concurrent update. Refresh and try again."
      end
    end

    # A stale version still retrying could otherwise reach AIRE while this one
    # is delayed, and AIRE would apply the lock time it replaced.
    def supersede_undelivered!(calendar_period, publication)
      calendar_period.publications.lock
        .where(delivery_status: %w[pending failed])
        .where("schedule_version < ?", publication.schedule_version)
        .each do |older|
          older.update!(
            delivery_status: "failed",
            delivery_enqueued_until: nil,
            next_delivery_attempt_at: nil,
            last_error: "Superseded by schedule version #{publication.schedule_version}"
          )
        end
    end

    def validate_source!
      raise Error, Company::DEMO_UNAVAILABLE_MESSAGE if @pay_period.company.demo? || @source.company&.demo?
      raise Error, "This client does not have an active compatible time source" unless @source.active?
      @source.connector.require!(:payroll_calendar_v2)
      raise Error, "The time tracking source does not belong to this client" unless @source.company_id == @pay_period.company_id
      unless @source.historical_reconciliation_complete?
        raise Error, "Approve complete historical payroll reconciliation for this time tracking connection before publishing a calendar"
      end
    rescue ArgumentError => e
      raise Error, e.message
    end

    def find_or_create_calendar_period!
      AirePayrollCalendarPeriod.find_or_create_by!(
        pay_period: @pay_period,
        time_tracking_source: @source
      ) do |period|
        period.company = @pay_period.company
      end
    end

    def same_contract?(payload, contract_fields)
      Contract.comparable(payload).slice(*contract_fields.keys) == contract_fields
    end

    def record_audit!(calendar_period, publication)
      AuditLog.record!(
        user: @actor,
        actor: (AuditActor.source_system(source: @source) if @integration_authorized),
        company_id: @pay_period.company_id,
        action: "aire_payroll_calendar#published",
        record_type: "AirePayrollCalendarPublication",
        record_id: publication.id,
        subject_name: "Time tracking payroll calendar #{calendar_period.external_pay_period_id}",
        event_category: "payroll",
        metadata: {
          pay_period_id: @pay_period.id,
          external_pay_period_id: calendar_period.external_pay_period_id,
          schedule_version: publication.schedule_version,
          publication_id: publication.publication_id,
          cutoff_at: publication.payload.fetch("cutoff_at"),
          lock_mode: publication.payload.fetch("lock_mode", "scheduled"),
          cutoff_source: publication.payload.fetch("cutoff_source", "policy"),
          cutoff_override_id: publication.payload.dig("cutoff_override", "override_id"),
          cutoff_enforcement_starts_on: publication.payload["cutoff_enforcement_starts_on"]
        }
      )
    end
  end
end
