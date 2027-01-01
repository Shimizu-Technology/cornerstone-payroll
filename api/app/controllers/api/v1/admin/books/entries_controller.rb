# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Books
        # One payroll's accounting entries: the payday, and a reversing entry
        # for each void. The id is the pay period's.
        class EntriesController < BaseController
          def index
            render json: ::Books::PaydayList.call(company: current_company, page: params[:page])
          end

          def show
            entries = ::Books::PaydayEntries.new(user: current_user, company: current_company)
            payroll = entries.payroll(params[:id])
            return render json: { error: payroll.result.reason }, status: :not_found unless payroll.result.pay_period_id

            resolved = entries.resolve(payroll)
            summaries = resolved.map { |entry| ::Books::EntryReview.summary(entry) }
            if params[:summary] == "true"
              return render json: { entries: summaries, refused_reason: payroll.result.reason }
            end

            withdrawn = entries.withdrawn(payroll.result.pay_period_id)
            result = ::Books::PaydayEntries.json(payroll, resolved, withdrawn)
            render json: result.merge(
              can_sign: !Current.impersonated_session?,
              entries: result[:entries].map { |entry| ::Books::EntryReview.display_entry(entry) },
              summaries: summaries, account_setup: ::Books::EntryReview.setup(current_company, resolved),
              withdrawn: withdrawn.map { |copy| ::Books::EntryReview.display_copy(::Books::SignOff.json(copy)) })
          end

          def sign
            entry = ::Books::SignOff.sign!(user: current_user, company: current_company, pay_period_id: params[:id],
              kind: params[:kind], source_id: params[:source_id], fingerprint: params[:fingerprint])
            result = ::Books::EntryReview.display_entry(::Books::PaydayEntries.entry_json(entry))
            render json: result.slice(:status, :message, :missing, :signed), status: :created
          end
        end
      end
    end
  end
end
