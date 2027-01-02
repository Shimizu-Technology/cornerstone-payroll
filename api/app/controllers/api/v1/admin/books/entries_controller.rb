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
            if params[:summary] == "true"
              voids = resolved.select { |entry| entry.kind == "paycheck_reversal" }
              names = review.names(current_company, voids.map { |entry| review.entry_lines(entry) })
              exports = ::Books::Exports.summary_for(current_company, resolved.filter_map { |entry| entry.signed&.id })
              return render json: { entries: resolved.map { |entry| review.summary(entry, names, exports: exports) }, refused_reason: payroll.result.reason }
            end

            withdrawn = entries.withdrawn(payroll.result.pay_period_id)
            names = review.names(current_company, resolved.flat_map { |entry| [ entry.lines, entry.signed&.lines ] } + withdrawn.map(&:lines))
            exports = ::Books::Exports.summary_for(current_company, resolved.filter_map { |entry| entry.signed&.id } + withdrawn.map(&:id))
            result = ::Books::PaydayEntries.json(payroll, resolved, withdrawn)
            render json: result.merge(
              can_sign: !Current.impersonated_session?,
              entries: result[:entries].map { |entry| review.display_entry(entry, names, exports: exports) },
              summaries: resolved.map { |entry| review.summary(entry, names, exports: exports) }, account_setup: review.setup(current_company, resolved, names),
              withdrawn: withdrawn.map { |copy| review.display_copy(::Books::SignOff.json(copy), names, exports: exports) })
          end

          # What to offer next after signing.
          def unsigned
            render json: ::Books::UnsignedEntries.call(company: current_company)
          end

          def sign
            entry = ::Books::SignOff.sign!(user: current_user, company: current_company, pay_period_id: params[:id],
              kind: params[:kind], source_id: params[:source_id], fingerprint: params[:fingerprint])
            result = ::Books::PaydayEntries.entry_json(entry)
            export_summary = ::Books::Exports.summary_for(current_company, [ entry.signed.id ]).fetch(entry.signed.id)
            signed = result[:signed].merge(export_summary).merge(lines: review.display_lines(result[:signed][:lines]))
            render json: result.slice(:status, :message, :missing).merge(signed: signed), status: :created
          end

          private

          def review
            ::Books::EntryReview
          end
        end
      end
    end
  end
end
