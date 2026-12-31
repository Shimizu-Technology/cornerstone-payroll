# frozen_string_literal: true

# Reports an activity log problem without the values involved: a database or
# validation message can quote them, so only the error's class goes out.
class AuditLogFailure < StandardError
  def self.report(error, doing:, action: nil)
    failure = new("#{doing}: #{error.class.name}")
    failure.set_backtrace(error.backtrace) if error.backtrace
    Rails.error.report(failure, handled: true, severity: :error,
      context: { event: "audit_log_failure", action: action, request_id: Current.request_id }.compact)
  rescue StandardError
    nil
  end
end
