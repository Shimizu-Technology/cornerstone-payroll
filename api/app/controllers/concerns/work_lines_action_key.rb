# frozen_string_literal: true

# The action key of a work lines write (p2.03): the Idempotency-Key header or
# the body's action_key, which must agree when both are sent.
module WorkLinesActionKey
  private

  def extract_action_key!
    header_key = request.headers["Idempotency-Key"]
    body_key = request.request_parameters["action_key"]
    header_value = header_key.is_a?(String) ? header_key.strip : ""
    body_value = body_key.is_a?(String) ? body_key.strip : ""
    if header_value.present? && body_value.present? && header_value != body_value
      raise Timekeeping::WorkLines::ValidationError.new("invalid_action_key", "Idempotency-Key header and action_key body must match.")
    end

    body_value.presence || header_value
  end
end
