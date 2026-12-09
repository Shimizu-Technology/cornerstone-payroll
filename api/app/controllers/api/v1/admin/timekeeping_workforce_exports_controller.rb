# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff workforce hours exports (#883) for the review groups the staff
      # reviewer is assigned to. Staff may scope by a pay period's dates.
      class TimekeepingWorkforceExportsController < BaseController
        include TimekeepingWorkforceExportActions

        private

        def workforce_range
          return super if params[:pay_period_id].blank?

          id = Timekeeping::WorkforceAccess.parse_optional_id(params[:pay_period_id], code: "invalid_pay_period_id", message: "Supply a valid pay period ID.")
          period = PayPeriod.where(company_id: current_company.id).find_by(id: id)
          raise Timekeeping::ShiftReview::NotFoundError.new("pay_period_not_found", "Pay period was not found.") unless period

          Timekeeping::WorkforceAccess.parse_range!(period.start_date.iso8601, period.end_date.iso8601,
            max_days: Timekeeping::WorkforceHoursExport::MAX_RANGE_DAYS)
        end

        def workforce_pay_periods
          PayPeriod.where(company_id: current_company.id).order(start_date: :desc, id: :desc).limit(12)
            .map { |period| { "id" => period.id, "start_date" => period.start_date.iso8601, "end_date" => period.end_date.iso8601 } }
        end
      end
    end
  end
end
