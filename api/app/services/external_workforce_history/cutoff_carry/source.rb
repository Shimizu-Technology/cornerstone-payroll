# frozen_string_literal: true

module ExternalWorkforceHistory
  class CutoffCarry
    # Reads the three AIRE record types the carry needs out of their snapshot
    # payloads (docs/EXTERNAL_WORKFORCE_CUTOFF_CARRY.md). Pure: nothing here
    # touches the database. A payload that lacks something the carry needs
    # raises Invalid with a stable code, so the record is skipped by name
    # instead of guessed at.
    module Source
      class Invalid < StandardError
        attr_reader :code

        def initialize(code, message)
          @code = code
          super(message)
        end
      end

      MANAGER_SURFACES = %w[manager staff supervisor].freeze
      WORKER_SURFACES = %w[kiosk phone].freeze

      # One cutoff change AIRE recorded: the values before and after, why, who
      # and when. actor_source_id is the AIRE user, when AIRE names one.
      Change = Data.define(:action, :previous_cutoff_at, :cutoff_at, :policy_cutoff_at, :reason, :set_at,
        :actor_name, :actor_role, :actor_system, :actor_source_id)

      # A revision that changed nothing about the cutoff has no change.
      Revision = Data.define(:source_id, :period_source_id, :schedule_version, :change)

      Acknowledgement = Data.define(:source_id, :period_source_id, :user_source_id, :audience, :surface, :stage,
        :cutoff_at, :acknowledged_at)

      module_function

      # The pay period AIRE's calendar period stands for, by its dates: a demo
      # company holds no AIRE time-tracking source, so nothing else ties them.
      def period_dates(payload)
        dates = %w[start_date end_date pay_date].map { |key| payload[key].is_a?(String) ? Date.iso8601(payload[key]) : nil }
        dates.all? ? dates : nil
      rescue ArgumentError
        nil
      end

      def revision(record_id, payload)
        period_source_id = reference!(payload, "payroll_calendar_period_id", "period_reference_missing")
        version = payload["schedule_version"]
        unless version.is_a?(Integer) && version >= 0
          raise Invalid.new("source_incomplete", "schedule_version must be a whole number")
        end

        override = payload["cutoff_override"]
        if override.nil?
          # A policy revision is a calendar change, not a cutoff change. An
          # override revision with nothing explaining it is not carried.
          if payload["cutoff_source"] == "override"
            raise Invalid.new("source_incomplete", "cutoff_source is override but cutoff_override is missing")
          end

          return Revision.new(source_id: record_id, period_source_id: period_source_id, schedule_version: version, change: nil)
        end
        raise Invalid.new("source_incomplete", "cutoff_override must be an object") unless override.is_a?(Hash)

        action = override["action"].to_s
        unless TimekeepingCutoffEvent::ACTIONS.include?(action)
          raise Invalid.new("source_incomplete", "cutoff_override.action must be lock_now, change or reset")
        end

        reason = override["reason"].to_s.strip
        raise Invalid.new("source_incomplete", "cutoff_override.reason is missing") if reason.empty?

        set_by = override["set_by"].is_a?(Hash) ? override["set_by"] : {}
        change = Change.new(
          action: action,
          previous_cutoff_at: time!(override["previous_cutoff_at"], "cutoff_override.previous_cutoff_at"),
          cutoff_at: time!(payload["cutoff_at"], "cutoff_at"),
          policy_cutoff_at: time!(payload["policy_cutoff_at"], "policy_cutoff_at"),
          reason: reason, set_at: time!(override["set_at"], "cutoff_override.set_at"),
          actor_name: set_by["name"].to_s.strip.presence, actor_role: set_by["role"].to_s.strip.presence,
          actor_system: set_by["system"].to_s.strip.presence,
          actor_source_id: (payload["actor_user_id"] || override["actor_user_id"]).to_s.strip.presence
        )
        Revision.new(source_id: record_id, period_source_id: period_source_id, schedule_version: version, change: change)
      end

      def acknowledgement(record_id, payload)
        period_source_id = reference!(payload, "payroll_calendar_period_id", "period_reference_missing")
        user_source_id = payload["user_id"].to_s.strip
        raise Invalid.new("source_incomplete", "user_id is missing") if user_source_id.empty?

        stage = payload["stage"].to_s
        unless TimekeepingCutoffAcknowledgement::STAGES.include?(stage)
          raise Invalid.new("source_incomplete", "stage must be 24h, 4h or locked")
        end

        surface = payload["surface"].to_s
        audience = if MANAGER_SURFACES.include?(surface) then :manager
        elsif WORKER_SURFACES.include?(surface) then :worker
        else raise Invalid.new("source_incomplete", "surface must be manager, kiosk or phone")
        end

        Acknowledgement.new(
          source_id: record_id, period_source_id: period_source_id, user_source_id: user_source_id, audience: audience,
          surface: surface, stage: stage, cutoff_at: time!(payload["cutoff_at"], "cutoff_at"),
          acknowledged_at: time!(payload["acknowledged_at"], "acknowledged_at")
        )
      end

      def reference!(payload, key, code)
        value = payload[key].to_s.strip
        raise Invalid.new(code, "#{key} is missing") if value.empty?

        value
      end

      def time!(value, name)
        raise ArgumentError unless value.is_a?(String)

        Time.iso8601(value)
      rescue ArgumentError
        raise Invalid.new("source_incomplete", "#{name} must be an ISO 8601 time")
      end
    end
  end
end
