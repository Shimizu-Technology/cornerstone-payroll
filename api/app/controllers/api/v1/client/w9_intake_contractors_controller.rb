# frozen_string_literal: true

module Api
  module V1
    module Client
      # Client manager side of onboarding slice 2 (W9IntakeActions). The
      # client namespace already refuses viewer and unentitled writes;
      # ClientManagerPolicy decides the rest, again under the company lock.
      class W9IntakeContractorsController < BaseController
        include W9IntakeActions

        private

        def revalidate_intake_write_access!(_action)
          revalidate_client_company_write_access!
        end
      end
    end
  end
end
