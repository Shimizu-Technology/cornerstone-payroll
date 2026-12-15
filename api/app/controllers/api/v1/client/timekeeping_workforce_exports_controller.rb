# frozen_string_literal: true

module Api
  module V1
    module Client
      class TimekeepingWorkforceExportsController < TimekeepingBaseController
        include ManagedTimekeepingWorkforceExportsActions
      end
    end
  end
end
