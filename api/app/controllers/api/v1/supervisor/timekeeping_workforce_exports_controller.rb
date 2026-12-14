# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # A time supervisor's workforce hours exports (#883) for its review
      # groups. The files hold no pay rate, pay basis or wage.
      class TimekeepingWorkforceExportsController < BaseController
        include TimekeepingWorkforceExportActions
      end
    end
  end
end
