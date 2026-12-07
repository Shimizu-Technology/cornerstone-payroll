# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Review exceptions (p1.08 B3, spec 8.1 M7a). A long break, a forgotten
# clock-out and a late delivery each record a shift exception for the manager.
# A review exception records what happened: never a consent or an emergency,
# one worker and one shift. Kiosk rows have no actor user and name their
# tablet and session. The checks and keys are NOT VALID here and validated in
# M7c; the indexes are built concurrently in M7b.
class AllowReviewExceptions < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_shift_exceptions
  REVIEW = "('long_break_review', 'stale_shift_review', 'late_delivery_review')"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    change_column_null TABLE, :actor_user_id, true
    add_column TABLE, :kiosk_device_id, :bigint
    add_column TABLE, :kiosk_session_id, :bigint

    remove_check_constraint TABLE, name: :timekeeping_shift_exceptions_type_check
    add_check_constraint TABLE,
      "exception_type IN ('meal_waiver', 'split_shift_emergency', 'long_break_review', 'stale_shift_review', " \
      "'late_delivery_review')",
      name: :timekeeping_shift_exceptions_type_check, validate: false
    remove_check_constraint TABLE, name: :timekeeping_shift_exceptions_channel_check
    add_check_constraint TABLE, "capture_channel IN ('phone', 'manual_recovery', 'employer_review', 'kiosk')",
      name: :timekeeping_shift_exceptions_channel_check, validate: false
    remove_check_constraint TABLE, name: :timekeeping_shift_exceptions_worker_report_check
    add_check_constraint TABLE,
      "authority_kind <> 'worker_report' OR (capture_channel IN ('phone', 'manual_recovery', 'kiosk') " \
      "AND employer_consented = false)",
      name: :timekeeping_shift_exceptions_worker_report_check, validate: false

    add_check_constraint TABLE,
      "exception_type NOT IN #{REVIEW} OR (authority_kind = 'worker_report' AND employee_id IS NOT NULL " \
      "AND related_shift_id IS NULL AND worker_consented = false AND employer_consented = false " \
      "AND extraordinary_emergency = false)",
      name: :timekeeping_shift_exceptions_review_check, validate: false
    # A long-break review names its break; without it two reviews would
    # collide in M7b's unique index. COALESCE because a CHECK passes on NULL,
    # so a missing key would otherwise get through.
    add_check_constraint TABLE,
      "exception_type <> 'long_break_review' OR (capture_channel IN ('kiosk', 'phone', 'manual_recovery') " \
      "AND COALESCE(metadata ->> 'break_id', '') ~ '^[1-9][0-9]*$')",
      name: :timekeeping_shift_exceptions_long_break_check, validate: false
    add_check_constraint TABLE,
      "exception_type NOT IN ('stale_shift_review', 'late_delivery_review') OR capture_channel = 'kiosk'",
      name: :timekeeping_shift_exceptions_kiosk_types_check, validate: false
    # Stale-shift and late-delivery reviews name the action, and a break
    # action also names its break, so two breaks on one shift give two rows.
    add_check_constraint TABLE,
      "exception_type NOT IN ('stale_shift_review', 'late_delivery_review') OR (" \
      "COALESCE(metadata ->> 'action_kind', '') IN ('clock_in', 'clock_out', 'break_start', 'break_end', 'break_end_clock_out') " \
      "AND (COALESCE(metadata ->> 'action_kind', '') IN ('clock_in', 'clock_out') " \
      "OR COALESCE(metadata ->> 'break_id', '') ~ '^[1-9][0-9]*$'))",
      name: :timekeeping_shift_exceptions_review_action_check, validate: false
    add_check_constraint TABLE,
      "capture_channel <> 'kiosk' OR (exception_type IN #{REVIEW} AND kiosk_device_id IS NOT NULL " \
      "AND kiosk_session_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL)",
      name: :timekeeping_shift_exceptions_kiosk_check, validate: false
    # Phone, manual-recovery and employer-review rows can't carry kiosk ids.
    add_check_constraint TABLE, "capture_channel = 'kiosk' OR (kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :timekeeping_shift_exceptions_non_kiosk_ids_check, validate: false
    # Keeps today's guarantee for every other channel.
    add_check_constraint TABLE, "capture_channel = 'kiosk' OR actor_user_id IS NOT NULL",
      name: :timekeeping_shift_exceptions_actor_check, validate: false

    add_foreign_key TABLE, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_shift_exceptions_kiosk_device, on_delete: :restrict, validate: false
    add_foreign_key TABLE, :timekeeping_kiosk_sessions,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id],
      name: :fk_timekeeping_shift_exceptions_kiosk_session, on_delete: :restrict, validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The table forces RLS; without this both checks below would see no rows.
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)
    if select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE exception_type IN #{REVIEW})")
      raise ActiveRecord::IrreversibleMigration, "Review exceptions, including phone long-break reviews, must be retained."
    end

    remove_foreign_key TABLE, name: :fk_timekeeping_shift_exceptions_kiosk_session
    remove_foreign_key TABLE, name: :fk_timekeeping_shift_exceptions_kiosk_device
    %i[
      timekeeping_shift_exceptions_actor_check timekeeping_shift_exceptions_non_kiosk_ids_check
      timekeeping_shift_exceptions_kiosk_check timekeeping_shift_exceptions_review_action_check
      timekeeping_shift_exceptions_kiosk_types_check timekeeping_shift_exceptions_long_break_check
      timekeeping_shift_exceptions_review_check
    ].each { |name| remove_check_constraint TABLE, name: name }

    remove_check_constraint TABLE, name: :timekeeping_shift_exceptions_worker_report_check
    add_check_constraint TABLE,
      "authority_kind <> 'worker_report' OR (capture_channel IN ('phone', 'manual_recovery') AND employer_consented = false)",
      name: :timekeeping_shift_exceptions_worker_report_check
    remove_check_constraint TABLE, name: :timekeeping_shift_exceptions_channel_check
    add_check_constraint TABLE, "capture_channel IN ('phone', 'manual_recovery', 'employer_review')",
      name: :timekeeping_shift_exceptions_channel_check
    remove_check_constraint TABLE, name: :timekeeping_shift_exceptions_type_check
    add_check_constraint TABLE, "exception_type IN ('meal_waiver', 'split_shift_emergency')",
      name: :timekeeping_shift_exceptions_type_check

    remove_column TABLE, :kiosk_session_id
    remove_column TABLE, :kiosk_device_id
    change_column_null TABLE, :actor_user_id, false
  end
end
