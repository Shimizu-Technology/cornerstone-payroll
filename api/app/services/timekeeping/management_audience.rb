# frozen_string_literal: true

module Timekeeping
  # Supplied by the controller, never by request parameters. Services that
  # authorize inside a lock must still check the fresh actor against it.
  module ManagementAudience
    def initialize(audience: :staff)
      @audience = audience
    end

    private

    def client_manager_company_scope?
      @audience == :client
    end
  end
end
