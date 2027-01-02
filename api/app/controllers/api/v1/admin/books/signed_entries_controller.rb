# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Books
        class SignedEntriesController < BaseController
          def withdraw
            copy = ::Books::SignOff.withdraw!(
              user: current_user, company: current_company, id: params[:id], reason: params[:reason],
              acknowledge_imported: ActiveModel::Type::Boolean.new.cast(params[:acknowledge_imported]) == true,
              acknowledge_exported: ActiveModel::Type::Boolean.new.cast(params[:acknowledge_exported]) == true,
              expected_export_status: params[:expected_export_status],
              expected_journal_number: params[:expected_journal_number]
            )
            render json: { signed: ::Books::SignOff.json(copy) }
          end
        end
      end
    end
  end
end
