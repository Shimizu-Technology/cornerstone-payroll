# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Books
        # Which account each category uses, and the saved answers to a payroll
        # entry's open questions. Both are choices, kept with their history.
        class ChoicesController < BaseController
          def index
            render json: {
              categories: ::Books::ChoiceRules::CATEGORIES.map do |category|
                { key: ::Books::ChoiceRules.category_key(category), label: ::Books::ChoiceRules.label(category) }
              end,
              choices: list(BooksAccountChoice.current.where(company_id: current_company.id).order(:choice_key))
            }
          end

          # Every choice ever saved for one key, newest first.
          def history
            render json: { choices: list(BooksAccountChoice.where(company_id: current_company.id, choice_key: params[:key].to_s.delete("\0")).order(id: :desc)) }
          end

          def create
            choice = ::Books::AccountChoices.save!(user: current_user, company: current_company, key: params[:key],
              treatment: params[:treatment], account_id: params[:account_id], expense_account_id: params[:expense_account_id],
              expected_id: params[:expected_id])
            render json: { choice: ::Books::AccountChoices.json(choice) }, status: :created
          end

          private

          def list(choices)
            choices.includes(:account, :expense_account, :chosen_by).map { |choice| ::Books::AccountChoices.json(choice) }
          end
        end
      end
    end
  end
end
