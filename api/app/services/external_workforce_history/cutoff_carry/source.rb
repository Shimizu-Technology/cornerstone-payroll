# frozen_string_literal: true

module ExternalWorkforceHistory
  class CutoffCarry
    # Reads the AIRE record types the carry needs out of their snapshot
    # payloads (docs/EXTERNAL_WORKFORCE_CUTOFF_CARRY.md). Pure: nothing here
    # touches the database. A payload that lacks something the carry needs
    # raises Invalid with a stable code, so the record is skipped by name
    # instead of guessed at.
    #
    # The payloads are AIRE table rows (aire-services db/structure.sql):
    # - payroll_calendar_period_revisions keeps the publication in its own
    #   columns (payroll_calendar_period_id, schedule_version, publication_id,
    #   published_at) and the publication's body, including the cutoff fields,
    #   in its jsonb `payload` column;
    # - payroll_cutoff_acknowledgements has no surface, cutoff time or
    #   acknowledged_at column: it names the publication that was acknowledged
    #   and when the row was created.
    module Source
      class Invalid < StandardError
        attr_reader :code

        def initialize(code, message)
          @code = code
          super(message)
        end
      end

      CUTOFF_SOURCES = %w[policy override].freeze
      # reopen: Payroll reopened a lock AIRE had already reached (AirePayrollCalendar::LockReopen).
      OVERRIDE_ACTIONS = %w[lock_now change reopen].freeze
      ACKNOWLEDGEMENT_STAGES = %w[24h 4h].freeze
      UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

      # The override AIRE stamped on a publication: who set it, why and when.
      # AIRE names the person only by name, system and role.
      Override = Data.define(:override_id, :action, :previous_cutoff_at, :reason, :set_at, :actor_name, :actor_role, :actor_system)

      # One AIRE publication of a pay period. policy_cutoff_at and override are
      # present only when cutoff_source is override.
      Revision = Data.define(:source_id, :period_source_id, :schedule_version, :publication_id, :published_at,
        :cutoff_source, :cutoff_at, :policy_cutoff_at, :override)

      # One acknowledgment of one publication. publication_version is AIRE's
      # own counter for the publication; the publication itself is identified
      # by publication_id.
      Acknowledgement = Data.define(:source_id, :period_source_id, :user_source_id, :publication_id, :publication_version,
        :stage, :acknowledged_at)

      module_function

      # The pay period AIRE's calendar period stands for, by its dates: a demo
      # company holds no AIRE time-tracking source, so nothing else ties them.
      def period_dates(payload)
        dates = %w[start_date end_date pay_date].map { |key| payload[key].is_a?(String) ? Date.iso8601(payload[key]) : nil }
        dates.all? ? dates : nil
      rescue ArgumentError
        nil
      end

      def revision(record_id, row)
        period_source_id = reference!(row, "payroll_calendar_period_id", "period_reference_missing")
        version = row["schedule_version"]
        unless version.is_a?(Integer) && version.positive?
          raise Invalid.new("source_incomplete", "schedule_version must be a positive whole number")
        end

        publication_id = uuid!(row["publication_id"], "publication_id")
        published_at = time!(row["published_at"] || row["created_at"], "published_at")
        body = row["payload"]
        raise Invalid.new("source_incomplete", "payload must be an object") unless body.is_a?(Hash)

        cutoff_source = body["cutoff_source"].to_s
        cutoff_source = "policy" if cutoff_source.empty? && !body.key?("cutoff_override")
        unless CUTOFF_SOURCES.include?(cutoff_source)
          raise Invalid.new("source_incomplete", "payload.cutoff_source must be policy or override")
        end

        cutoff_at = time!(body["cutoff_at"], "payload.cutoff_at")
        policy_cutoff_at = nil
        override = nil
        if cutoff_source == "override"
          policy_cutoff_at = time!(body["policy_cutoff_at"], "payload.policy_cutoff_at")
          override = override!(body["cutoff_override"])
        elsif !body["cutoff_override"].nil?
          raise Invalid.new("source_incomplete", "payload.cutoff_override is present but cutoff_source is policy")
        end

        Revision.new(source_id: record_id, period_source_id: period_source_id, schedule_version: version, publication_id: publication_id,
          published_at: published_at, cutoff_source: cutoff_source, cutoff_at: cutoff_at, policy_cutoff_at: policy_cutoff_at,
          override: override)
      end

      def override!(value)
        raise Invalid.new("source_incomplete", "payload.cutoff_override must be an object") unless value.is_a?(Hash)

        action = value["action"].to_s
        unless OVERRIDE_ACTIONS.include?(action)
          raise Invalid.new("source_incomplete", "payload.cutoff_override.action must be lock_now, change or reopen")
        end

        reason = value["reason"].to_s.strip
        raise Invalid.new("source_incomplete", "payload.cutoff_override.reason is missing") if reason.empty?

        override_id = value["override_id"].to_s.strip.downcase
        raise Invalid.new("source_incomplete", "payload.cutoff_override.override_id must be a UUID") unless override_id.match?(UUID)

        previous = value["previous_cutoff_at"]
        set_by = value["set_by"].is_a?(Hash) ? value["set_by"] : {}
        Override.new(
          override_id: override_id, action: action, reason: reason,
          previous_cutoff_at: previous.nil? ? nil : time!(previous, "payload.cutoff_override.previous_cutoff_at"),
          set_at: time!(value["set_at"], "payload.cutoff_override.set_at"),
          actor_name: set_by["name"].to_s.strip.presence, actor_role: set_by["role"].to_s.strip.presence,
          actor_system: set_by["system"].to_s.strip.presence
        )
      end

      def acknowledgement(record_id, row)
        period_source_id = reference!(row, "payroll_calendar_period_id", "period_reference_missing")
        user_source_id = row["user_id"].to_s.strip
        raise Invalid.new("source_incomplete", "user_id is missing") if user_source_id.empty?

        stage = row["stage"].to_s
        raise Invalid.new("source_incomplete", "stage must be 24h or 4h") unless ACKNOWLEDGEMENT_STAGES.include?(stage)

        # AIRE's publication_version is the period's own counter and is never
        # compared with a schedule version; it starts at 0.
        publication_version = row["publication_version"]
        unless publication_version.is_a?(Integer) && !publication_version.negative?
          raise Invalid.new("source_incomplete", "publication_version must be a whole number")
        end

        Acknowledgement.new(
          source_id: record_id, period_source_id: period_source_id, user_source_id: user_source_id,
          publication_id: uuid!(row["publication_id"], "publication_id"), publication_version: publication_version,
          stage: stage, acknowledged_at: time!(row["created_at"], "created_at")
        )
      end

      def uuid!(value, name)
        text = value.to_s.strip.downcase
        raise Invalid.new("source_incomplete", "#{name} must be a UUID") unless text.match?(UUID)

        text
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
