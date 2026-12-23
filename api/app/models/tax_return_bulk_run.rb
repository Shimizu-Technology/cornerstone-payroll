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
  # A running run's worker touches heartbeat_at for every return, inside the
  # return's own transaction. One silent this long has lost its worker; it
  # is closed as stopped, and the worker's fenced writes can't reopen it.
  STALE_AFTER = 5.minutes
  # A queued run no worker has claimed in this long was lost on its way to the queue.
  QUEUED_STALE_AFTER = 1.hour

  # The run is no longer running under this worker's claim: it was closed
  # (stale, or finished elsewhere). The worker stops and writes nothing more.
  class Fenced < StandardError; end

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
    close_stale!(scope)
    scope.order(:created_at).first
  end

  # Closes the stale runs in scope as failed/stopped. A run whose row is
  # locked has a worker part way through a return right now, so it's
  # skipped; when that return commits, its heartbeat is fresh again.
  def self.close_stale!(scope)
    now = Time.current
    stale = scope.where(status: ACTIVE_STATUSES)
      .where("(status = 'running' AND heartbeat_at < :running) OR (status = 'queued' AND created_at < :queued)",
        running: now - STALE_AFTER, queued: now - QUEUED_STALE_AFTER)
      .lock("FOR UPDATE SKIP LOCKED").select(:id)
    unscoped.where(id: stale).update_all(status: "failed", error_code: "stopped", finished_at: now, updated_at: now)
  end

  # Moves a queued run to running under a new claim, in one UPDATE so two
  # workers can't both take it. The run, or nil when it's gone or taken.
  def self.claim(scope, id)
    now = Time.current
    token = SecureRandom.hex(16)
    claimed = scope.where(id: id, status: "queued")
      .update_all(status: "running", claim_token: token, started_at: now, heartbeat_at: now, updated_at: now)
    scope.find_by(id: id) if claimed == 1
  end

  # Applies the stale rule to this run (as a status check does) and reloads it.
  def close_if_stale!
    self.class.close_stale!(self.class.for_organization(organization_id).where(id: id)) unless terminal?
    reload
  end

  # Marks this worker alive. Called inside each return's transaction, so a
  # return only commits while the run is still running under this claim.
  def heartbeat!
    fenced_update!(heartbeat_at: Time.current)
  end

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  # Saves where the run stands from the results so far (an array of
  # TaxReturnBulkUpdate::Result), in one fenced UPDATE.
  def record_progress!(results, **attributes)
    counts = TaxReturnBulkUpdate.tally(results)
    fenced_update!(processed: results.size, changed_count: counts[:changed], unchanged_count: counts[:unchanged],
      failed_count: counts[:failed], results: results.map { |row| row.to_h.compact.stringify_keys },
      **(status == "running" ? { heartbeat_at: Time.current } : {}), **attributes)
  end

  # Ends the run. Like every write after the claim it is fenced: a run
  # already closed (for example as stale) keeps its terminal state, and this
  # raises Fenced instead of overwriting it.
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

  private

  # One UPDATE that lands only while the run is still active under the claim
  # this copy holds (no claim for a run that was never claimed).
  def fenced_update!(**attributes)
    attributes[:updated_at] = Time.current
    written = self.class.unscoped.where(id: id, organization_id: organization_id, status: ACTIVE_STATUSES, claim_token: claim_token)
      .update_all(attributes)
    raise Fenced, "Bulk run #{id} is no longer running under this claim" unless written == 1

    attributes.each { |name, value| self[name] = value }
    clear_changes_information
    true
  end
end
