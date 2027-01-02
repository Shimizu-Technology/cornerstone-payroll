# frozen_string_literal: true

# Who started a piece of background work, and from where: carried with the job
# so the entries it writes keep the address and request of the click behind it.
# Only ids: job arguments are readable outside the firm, and a name may be a
# taxpayer's. The log looks a staff or client login's name up when it is shown.
class AuditRequestOrigin
  KEYS = %w[request_id ip_address user_agent started_by practice_session].freeze

  class << self
    # The current request's, or (when a job starts another job) the one that
    # job was given. nil for work nobody's request started.
    def current
      return Current.audit_origin if Current.audit_origin
      return if Current.request_id.blank?

      person = Current.real_user || Current.user
      actor = person ? AuditActor.for_user(person) : Current.actor
      return unless actor

      {
        "request_id" => Current.request_id, "ip_address" => Current.ip_address, "user_agent" => Current.user_agent,
        "started_by" => { "type" => actor.type, "id" => actor.id }.compact,
        "practice_session" => PracticeSession.running
      }.compact
    end

    # started_by for an entry's metadata. The job isn't that request, so the
    # request's id stays with who started it.
    def starter(origin) = origin["started_by"].to_h.slice("type", "id").merge("request_id" => origin["request_id"]).compact

    # What a queued job carried, or nil if it isn't one.
    def from_job(value)
      value.slice(*KEYS) if value.is_a?(Hash) && value["request_id"].is_a?(String)
    end
  end
end
