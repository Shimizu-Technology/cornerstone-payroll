# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Review exception indexes (p1.08 B3, spec 8.1 M7b), built concurrently on the
# existing exceptions table, so the migration runs outside a transaction and
# can be repeated.
#
# - The meal-waiver index is narrowed to meal waivers (a review exception also
#   has no related shift); the v2 index is built before the old one goes, so
#   uniqueness never has a gap.
# - One long-break review per break.
# - One stale-shift review per action on a shift; a break action also keys on
#   its break, so a stale shift with two breaks gets two rows [R4-B2].
# - A late-delivery review carries its action's derived child key, so the
#   existing scoped-key index allows exactly one per action.
class IndexReviewExceptions < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_shift_exceptions
  REVIEW = "('long_break_review', 'stale_shift_review', 'late_delivery_review')"
  LOCK_TIMEOUT = "5s"
  NEW_INDEXES = {
    idx_timekeeping_shift_exceptions_meal_waiver_v2_unique: [
      %i[company_id shift_id exception_type work_date authority_kind],
      { unique: true, where: "related_shift_id IS NULL AND exception_type = 'meal_waiver'" }
    ],
    idx_timekeeping_shift_exceptions_long_break_unique: [
      "company_id, shift_id, ((metadata ->> 'break_id'))",
      { unique: true, where: "exception_type = 'long_break_review'" }
    ],
    idx_timekeeping_shift_exceptions_stale_review_unique: [
      "company_id, shift_id, ((metadata ->> 'action_kind')), (COALESCE(metadata ->> 'break_id', ''))",
      { unique: true, where: "exception_type = 'stale_shift_review'" }
    ],
    idx_timekeeping_shift_exceptions_kiosk_device: [
      %i[company_id kiosk_device_id],
      { where: "kiosk_device_id IS NOT NULL" }
    ]
  }.freeze
  OLD_MEAL_WAIVER_INDEX = :idx_timekeeping_shift_exceptions_meal_waiver_unique

  def up
    with_session_lock_timeout do
      NEW_INDEXES.each do |name, (columns, options)|
        # An interrupted concurrent build leaves an invalid index; rebuild it.
        remove_index TABLE, name: name, algorithm: :concurrently, if_exists: true if invalid_index?(name)
        add_index TABLE, columns, **options, name: name, algorithm: :concurrently, if_not_exists: true
        if name == :idx_timekeeping_shift_exceptions_meal_waiver_v2_unique
          remove_index TABLE, name: OLD_MEAL_WAIVER_INDEX, algorithm: :concurrently, if_exists: true
        end
      end
    end
  end

  def down
    # LOCK TABLE in the guard needs a transaction block (spec 8.0), and a
    # concurrent index change can't run inside one, so the checks commit first.
    # A review row written after this transaction is still caught by M7a's
    # down, which runs next in one transaction.
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)
      if select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE exception_type IN #{REVIEW})")
        raise ActiveRecord::IrreversibleMigration, "Review exceptions must be retained."
      end
    end
    with_session_lock_timeout do
      remove_index TABLE, name: OLD_MEAL_WAIVER_INDEX, algorithm: :concurrently, if_exists: true if invalid_index?(OLD_MEAL_WAIVER_INDEX)
      add_index TABLE, %i[company_id shift_id exception_type work_date authority_kind],
        unique: true, where: "related_shift_id IS NULL",
        name: OLD_MEAL_WAIVER_INDEX, algorithm: :concurrently, if_not_exists: true
      NEW_INDEXES.each_key do |name|
        remove_index TABLE, name: name, algorithm: :concurrently, if_exists: true
      end
    end
  end

  private

  # CONCURRENTLY runs outside a transaction, so SET LOCAL would have no effect.
  def with_session_lock_timeout
    previous = select_value("SHOW lock_timeout")
    execute "SET lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous || '0')}"
  end

  def invalid_index?(name)
    select_value(<<~SQL).present?
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(name.to_s)}
        AND NOT i.indisvalid
    SQL
  end
end
