# frozen_string_literal: true

module Timekeeping
  # Central visibility policy shared across manager review queue/detail,
  # corrections, decisions, and employer exception attestation (fresh, error,
  # and idempotent replay).
  #
  # Policy decisions are always evaluated against complete internal effective
  # worker evidence so review-group isolation never creates false meal-waiver
  # approvals or silently erases compensable/overtime evidence. Reviewer-visible
  # totals, breakdowns, exception bundles, decision metadata, and error details
  # are then projected so out-of-group shift IDs, timestamps, and durations are
  # never disclosed.
  module ReviewVisibility
    SCOPE_COMPLETE = "complete"
    SCOPE_REVIEW_GROUPS = "review_group_scoped"

    module_function

    def exception_accessible?(exc, accessible_shift_ids:)
      return false unless accessible_shift_ids.include?(exc.shift_id)
      return true if exc.related_shift_id.nil?

      accessible_shift_ids.include?(exc.related_shift_id)
    end

    def exception_payload_accessible?(exc_hash, accessible_shift_ids:)
      return false unless exc_hash.is_a?(Hash)

      anchor_id = exc_hash["shift_id"].to_s
      return false unless anchor_id.match?(/\A[1-9]\d*\z/) && accessible_shift_ids.include?(anchor_id.to_i)

      related_raw = exc_hash["related_shift_id"]
      return true if related_raw.nil? || related_raw.to_s.strip.empty?

      related_str = related_raw.to_s.strip
      related_str.match?(/\A[1-9]\d*\z/) && accessible_shift_ids.include?(related_str.to_i)
    end

    def inaccessible_day_context?(full_workday_eval:, scoped_workday_eval:)
      full_workday_eval[:dates].any? do |date|
        key = date.iso8601
        full_workday_eval[:rationals].fetch(key, 0r) != scoped_workday_eval[:rationals].fetch(key, 0r)
      end
    end

    def inaccessible_split_context?(full_split:, accessible_shift_ids:)
      full_split[:pairs].any? { |pair| !accessible_shift_ids.include?(pair[:related_shift_id]) }
    end

    def project_policy_summary(full_summary:, scoped_summary:, has_inaccessible_day_context:, has_inaccessible_split_context:)
      projected = deep_dup_json(full_summary)

      if has_inaccessible_day_context
        projected["workday_worked_seconds"] = scoped_summary["workday_worked_seconds"]
        projected["workday_worked_breakdown"] = deep_dup_json(scoped_summary["workday_worked_breakdown"] || {})

        if projected["workday_meal_waivers"].is_a?(Hash)
          projected["workday_meal_waivers"].each do |date_key, state|
            next unless state.is_a?(Hash)

            scoped_worked = scoped_summary.dig("workday_worked_breakdown", date_key)
            date_hidden = state["worked_seconds"] != scoped_worked
            state["worked_seconds"] = scoped_worked
            state["scope"] = date_hidden ? SCOPE_REVIEW_GROUPS : SCOPE_COMPLETE
          end
        end
      elsif projected["workday_meal_waivers"].is_a?(Hash)
        projected["workday_meal_waivers"].each_value do |state|
          state["scope"] = SCOPE_COMPLETE if state.is_a?(Hash)
        end
      end

      if has_inaccessible_split_context
        projected["split_shift_span_seconds"] = scoped_summary["split_shift_span_seconds"]
        projected["overnight_split_shift"] = scoped_summary["overnight_split_shift"]
      end

      scoped = has_inaccessible_day_context || has_inaccessible_split_context
      projected["visibility_scope"] = scoped ? SCOPE_REVIEW_GROUPS : SCOPE_COMPLETE
      projected["includes_out_of_scope_shifts"] = scoped
      projected
    end

    def project_exception_metadata(metadata:, exception_type:, work_date_key:, scoped_workday_breakdown:, has_inaccessible_day_context:)
      projected = deep_dup_json(metadata.is_a?(Hash) ? metadata : {})

      if exception_type == "meal_waiver" && has_inaccessible_day_context
        scoped_day_seconds = scoped_workday_breakdown[work_date_key]
        if scoped_day_seconds.nil?
          projected.delete("workday_worked_seconds_at_capture")
        else
          projected["workday_worked_seconds_at_capture"] = scoped_day_seconds
        end
        projected["workday_worked_breakdown"] = deep_dup_json(scoped_workday_breakdown)
        projected["visibility_scope"] = SCOPE_REVIEW_GROUPS
      end

      projected
    end

    def project_decision_metadata(metadata:, has_inaccessible_week_context:)
      projected = deep_dup_json(metadata.is_a?(Hash) ? metadata : {})

      if has_inaccessible_week_context
        projected.delete("weekly_worked_seconds")
        projected.delete("weekly_overtime_seconds")
        projected["weekly_totals_scope"] = SCOPE_REVIEW_GROUPS
      else
        projected["weekly_totals_scope"] ||= SCOPE_COMPLETE
      end

      projected
    end

    def project_attestation_error_details(code:, details:, accessible_shift_ids:, scoped_workday_eval:, has_inaccessible_day_context:)
      projected = deep_dup_json(details.is_a?(Hash) ? details : {})

      case code
      when "meal_waiver_ineligible_duration"
        if has_inaccessible_day_context
          date_key = projected["work_date"]
          scoped_day_seconds = date_key ? scoped_workday_eval[:breakdown][date_key] : nil
          if scoped_day_seconds.nil?
            projected.delete("workday_worked_seconds")
          else
            projected["workday_worked_seconds"] = scoped_day_seconds
          end
          projected["workday_worked_breakdown"] = deep_dup_json(scoped_workday_eval[:breakdown])
          projected["visibility_scope"] = SCOPE_REVIEW_GROUPS
          projected["includes_out_of_scope_shifts"] = true
        end
      when "ambiguous_split_shift_pair"
        if projected["qualifying_related_shift_ids"].is_a?(Array)
          projected["qualifying_related_shift_ids"] = projected["qualifying_related_shift_ids"].select do |id_str|
            accessible_shift_ids.include?(id_str.to_i)
          end
        end
      end

      projected
    end

    # Safely projects a stored attestation outcome_payload for idempotent replay
    # without mutating the stored TimekeepingClockAction row. Fails closed if the
    # primary attested exception references any shift outside current scope.
    def project_attestation_replay_payload(
      cached_payload:,
      accessible_shift_ids:,
      full_policy_summary:,
      scoped_policy_summary:,
      scoped_workday_breakdown:,
      has_inaccessible_day_context:,
      has_inaccessible_split_context:
    )
      unless cached_payload.is_a?(Hash) && cached_payload["exception"].is_a?(Hash) && cached_payload["shift"].is_a?(Hash)
        raise Timekeeping::PhoneClock::ForbiddenError.new(
          "review_group_unauthorized",
          "Cached attestation response is outside your current review scope."
        )
      end

      unless exception_payload_accessible?(cached_payload["exception"], accessible_shift_ids: accessible_shift_ids)
        raise Timekeeping::PhoneClock::ForbiddenError.new(
          "review_group_unauthorized",
          "You are not assigned to the review group for the paired shift."
        )
      end

      projected = deep_dup_json(cached_payload)
      projected["exception"] = project_serialized_exception_hash(
        projected["exception"],
        scoped_workday_breakdown: scoped_workday_breakdown,
        has_inaccessible_day_context: has_inaccessible_day_context
      )

      shift_hash = projected["shift"]
      if shift_hash["exceptions"].is_a?(Array)
        shift_hash["exceptions"] = shift_hash["exceptions"]
          .select { |exc_row| exception_payload_accessible?(exc_row, accessible_shift_ids: accessible_shift_ids) }
          .map do |exc_row|
            project_serialized_exception_hash(
              exc_row,
              scoped_workday_breakdown: scoped_workday_breakdown,
              has_inaccessible_day_context: has_inaccessible_day_context
            )
          end
      end

      if has_inaccessible_day_context || has_inaccessible_split_context
        shift_hash["policy_summary"] = project_policy_summary(
          full_summary: full_policy_summary,
          scoped_summary: scoped_policy_summary,
          has_inaccessible_day_context: has_inaccessible_day_context,
          has_inaccessible_split_context: has_inaccessible_split_context
        )
      end

      projected
    end

    def project_serialized_exception_hash(exc_hash, scoped_workday_breakdown:, has_inaccessible_day_context:)
      copy = deep_dup_json(exc_hash)
      copy["metadata"] = project_exception_metadata(
        metadata: copy["metadata"],
        exception_type: copy["exception_type"],
        work_date_key: copy["work_date"],
        scoped_workday_breakdown: scoped_workday_breakdown,
        has_inaccessible_day_context: has_inaccessible_day_context
      )
      copy
    end

    def deep_dup_json(obj)
      case obj
      when Hash
        obj.each_with_object({}) { |(k, v), acc| acc[k] = deep_dup_json(v) }
      when Array
        obj.map { |v| deep_dup_json(v) }
      else
        obj
      end
    end
  end
end
