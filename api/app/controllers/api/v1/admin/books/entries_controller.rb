# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Books
        # One payroll's accounting entries: the payday, and a reversing entry
        # for each void. The id is the pay period's.
        class EntriesController < BaseController
          def show
            entries = ::Books::PaydayEntries.new(user: current_user, company: current_company)
            payroll = entries.payroll(params[:id])
            return render json: { error: payroll.result.reason }, status: :not_found unless payroll.result.pay_period_id

            render json: ::Books::PaydayEntries.json(payroll, entries.resolve(payroll), entries.withdrawn(payroll.result.pay_period_id))
          end

          def sign
            entry = ::Books::SignOff.sign!(user: current_user, company: current_company, pay_period_id: params[:id],
              kind: params[:kind], source_id: params[:source_id], fingerprint: params[:fingerprint])
            render json: ::Books::PaydayEntries.entry_json(entry).slice(:status, :message, :missing, :signed), status: :created
          end
        end
      end
    end
  end
end
