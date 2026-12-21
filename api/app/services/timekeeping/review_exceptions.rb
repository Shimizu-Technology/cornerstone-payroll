# frozen_string_literal: true

module Timekeeping
  # Writes review exceptions (kiosk spec 8.1 M7). One review per break, one
  # stale-shift review per action and one row per derived key: a second write
  # of the same review returns the row already recorded instead of failing the
  # punch with a unique violation. The insert runs in a savepoint so a race
  # leaves the caller's transaction usable.
  module ReviewExceptions
    REPLAYABLE_INDEXES = %w[
      idx_timekeeping_shift_exceptions_long_break_unique idx_timekeeping_shift_exceptions_stale_review_unique
      idx_timekeeping_shift_exceptions_scoped_key idx_timekeeping_shift_exceptions_meal_report_unique
    ].freeze

    module_function

    def record!(**attributes)
      TimekeepingShiftException.transaction(requires_new: true) { TimekeepingShiftException.create!(**attributes) }
    rescue ActiveRecord::RecordNotUnique => error
      raise unless REPLAYABLE_INDEXES.any? { |index| error.message.include?(index) }

      existing_review(attributes) || raise
    end

    def existing_review(attributes)
      scope = TimekeepingShiftException.where(company_id: attributes.fetch(:company_id))
      metadata = attributes.fetch(:metadata, {})
      same_review = scope.where(shift_id: attributes.fetch(:shift_id), exception_type: attributes.fetch(:exception_type))
      row = case attributes.fetch(:exception_type)
      when "long_break_review", TimekeepingShiftException::MEAL_INTERRUPTION_REPORT
        same_review.find_by("metadata ->> 'break_id' = ?", metadata["break_id"].to_s)
      when "stale_shift_review"
        same_review.find_by("metadata ->> 'action_kind' = ? AND COALESCE(metadata ->> 'break_id', '') = ?",
          metadata["action_kind"].to_s, metadata["break_id"].to_s)
      end
      row || scope.find_by(clock_subject_id: attributes.fetch(:clock_subject_id),
        client_action_key: attributes.fetch(:client_action_key), exception_type: attributes.fetch(:exception_type))
    end

    def serialize_reference(exception)
      { "id" => exception.id.to_s, "exception_type" => exception.exception_type }
    end
  end
end
