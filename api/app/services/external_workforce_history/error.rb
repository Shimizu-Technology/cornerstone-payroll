# frozen_string_literal: true

module ExternalWorkforceHistory
  # Every refusal carries a stable code, an HTTP status and safe details, so
  # the API, the rake tasks and the admin page explain the same failure.
  class Error < StandardError
    attr_reader :code, :status, :details

    def initialize(code, message, status: :unprocessable_content, details: {})
      @code = code
      @status = status
      @details = details
      super(message)
    end
  end
end
