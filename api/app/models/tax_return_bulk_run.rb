# frozen_string_literal: true

# One bulk change to Tax returns and how it went (see TaxReturnBulkUpdate).
# Every run is a row, inline or queued: it holds the returns it covers, its
# status (queued, running, done, failed), its counts and each return's
# result, so progress and the outcome never depend on a cache. Only the
# person who started a run reads it back (TaxReturnsController#bulk_status).
class TaxReturnBulkRun < ApplicationRecord
  include TaxPracticeRecord

  STATUSES = %w[queued running done failed].freeze
  TERMINAL_STATUSES = %w[done failed].freeze
  PUBLIC_ID_FORMAT = /\A[0-9a-f]{32}\z/
  # Plain codes for why a run stopped early.
  ERROR_CODES = %w[access_ended stopped enqueue_failed].freeze
  ACTIVE_STATUSES = %w[queued running].freeze
  # A queued or running run saves progress at least every 25 returns. One
  # untouched this long has lost its worker, and stops blocking new runs.
  STALE_AFTER = 30.minutes

  belongs_to :requested_by, class_name: "User"

  before_validation { self.public_id ||= SecureRandom.hex(16) }

  validates :bulk_action, inclusion: { in: TaxReturnBulkUpdate::ACTIONS }
  validates :status, inclusion: { in: STATUSES }
  validates :selection, inclusion: { in: %w[ids filter] }
  validates :return_ids, length: { in: 1..TaxReturnBulkUpdate::MAX_ROWS }

  def self.find_for(organization, public_id)
    return nil unless public_id.to_s.match?(PUBLIC_ID_FORMAT)

    for_organization(organization).find_by(public_id: public_id.to_s)
  end

  # The person's unfinished run in this organization, if any. Each person has
  # at most one (idx_tax_return_bulk_runs_one_active_per_requester); a run
  # whose worker went quiet is closed as stopped first.
  def self.active_for(organization, user)
    scope = for_organization(organization).where(requested_by_id: user.id, status: ACTIVE_STATUSES)
    now = Time.current
    scope.where(updated_at: ...STALE_AFTER.ago).update_all(status: "failed", error_code: "stopped", finished_at: now, updated_at: now)
    scope.order(:created_at).first
  end

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  # Saves where the run stands from the results so far (an array of
  # TaxReturnBulkUpdate::Result), in one UPDATE.
  def record_progress!(results, **attributes)
    counts = TaxReturnBulkUpdate.tally(results)
    update_columns(processed: results.size, changed_count: counts[:changed], unchanged_count: counts[:unchanged],
      failed_count: counts[:failed], results: results.map { |row| row.to_h.compact.stringify_keys }, updated_at: Time.current, **attributes)
  end

  def finish!(results, status:, error_code: nil)
    record_progress!(results, status: status, error_code: error_code, finished_at: Time.current)
  end

  # The returns that didn't change: refused, or never reached because the
  # run stopped. Already-set returns count as done.
  def remaining_ids
    done = results.filter_map { |row| row["id"] if %w[changed unchanged].include?(row["outcome"]) }
    return_ids - done
  end

  def payload
    {
      token: public_id, status: status, bulk_action: bulk_action, total: total, processed: processed,
      changed: changed_count, unchanged: unchanged_count, failed: failed_count, results: results,
      remaining_ids: (remaining_ids if terminal?), error: error_code,
      started_at: started_at&.iso8601, finished_at: finished_at&.iso8601
    }.compact
  end
end
