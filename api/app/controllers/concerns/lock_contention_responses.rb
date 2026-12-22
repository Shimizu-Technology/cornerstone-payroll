# frozen_string_literal: true

# A deadlock Postgres broke by rolling this request back changed nothing, so
# it answers 503 "try again" instead of a 500.
module LockContentionResponses
  extend ActiveSupport::Concern

  BUSY_MESSAGE = "Payroll is busy with another change to this pay period. Try again in a moment."

  included do
    rescue_from ActiveRecord::Deadlocked do
      response.set_header("Retry-After", "2")
      render json: { error: BUSY_MESSAGE }, status: :service_unavailable
    end
  end
end
