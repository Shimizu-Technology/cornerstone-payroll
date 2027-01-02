# frozen_string_literal: true

# Every web request, whatever controller answers it, knows its own address,
# device and request id from the start, so an activity log entry can't be
# saved without them. A request that can change something also collects what it
# changed (AuditChanges).
#
# Sits after ActionDispatch::Executor (which clears Current between requests),
# RequestId and RemoteIp. Current.set puts back what was there before, so
# nothing reaches the next request.
class AuditRequestContext
  SAFE_METHODS = %w[GET HEAD OPTIONS].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    request = ActionDispatch::Request.new(env)
    changes = AuditChanges.new unless SAFE_METHODS.include?(env["REQUEST_METHOD"])
    Current.set(request_id: request.request_id, ip_address: remote_ip(request), user_agent: request.user_agent,
      audit_changes: changes, practice_session: nil) { @app.call(env) }
  end

  private

  # A spoofed forwarding header is refused by the app itself, not here.
  def remote_ip(request)
    request.remote_ip
  rescue ActionDispatch::RemoteIp::IpSpoofAttackError
    nil
  end
end
