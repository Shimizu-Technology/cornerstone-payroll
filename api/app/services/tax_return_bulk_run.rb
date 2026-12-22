# frozen_string_literal: true

# Progress of a large bulk change to Tax returns, kept in Rails.cache
# (Solid Cache in production, shared by web and worker) for a day. The key
# holds the organization ID and a random token, so a run is only ever read
# back for the organization that started it. It stores return IDs, outcome
# codes and counts only, never taxpayer data.
class TaxReturnBulkRun
  TTL = 1.day
  KEY_PREFIX = "tax_return_bulk_run:v1"
  TOKEN_FORMAT = /\A[0-9a-f]{32}\z/

  def self.key(organization_id, token)
    "#{KEY_PREFIX}:#{Integer(organization_id)}:#{token}"
  end

  def self.valid_token?(token)
    token.to_s.match?(TOKEN_FORMAT)
  end

  # Creates a queued run and returns its state, or nil if the cache can't
  # hold it (then the caller runs the change inline instead).
  def self.start!(organization_id:, requested_by_id:, bulk_action:, total:)
    token = SecureRandom.hex(16)
    state = {
      "token" => token, "status" => "queued", "bulk_action" => bulk_action, "total" => total, "processed" => 0,
      "changed" => 0, "unchanged" => 0, "failed" => 0, "results" => [], "requested_by_id" => requested_by_id,
      "started_at" => Time.current.iso8601, "finished_at" => nil
    }
    write(organization_id, token, state)
    read(organization_id, token) ? state : nil
  end

  def self.read(organization_id, token)
    return nil unless valid_token?(token)

    Rails.cache.read(key(organization_id, token))
  rescue StandardError
    nil
  end

  def self.write(organization_id, token, state)
    Rails.cache.write(key(organization_id, token), state, expires_in: TTL)
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :warning, context: { event: "tax_return_bulk_run_write_failed" })
    false
  end

  # Merges progress into the stored run.
  def self.update!(organization_id, token, **changes)
    state = read(organization_id, token) || {}
    write(organization_id, token, state.merge(changes.transform_keys(&:to_s)))
  end

  def self.progress(results)
    counts = TaxReturnBulkUpdate.tally(results)
    { processed: results.size, **counts, results: results.map(&:to_h) }
  end

  # What the API returns for a run.
  def self.payload(state)
    state.slice("token", "status", "bulk_action", "total", "processed", "changed", "unchanged", "failed", "results",
      "started_at", "finished_at", "error")
  end
end
