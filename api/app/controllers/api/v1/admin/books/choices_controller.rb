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

          def bulk
            input = params[:choices]
            unless input.is_a?(Array) && input.all? { |row| row.is_a?(ActionController::Parameters) }
              raise ::Books::Write::Invalid, "Choose at least one account before saving."
            end

            rows = input.map { |row| bulk_row(row) }
            choices = ::Books::BulkAccountChoices.save!(user: current_user, company: current_company, choices: rows)
            render json: { choices: with_labels(choices) }, status: :created
          rescue ::Books::BulkAccountChoices::RowError => error
            render json: { row: error.row, error: error.message, code: error.code }.compact, status: error.status
          end

          private

          def bulk_row(row)
            row.permit(:key, :treatment, :expected_id, new_account: %i[name number account_type],
              new_expense_account: %i[name number account_type]).to_h.merge(
                account_id: Integer(row[:account_id].to_s, exception: false),
                expense_account_id: Integer(row[:expense_account_id].to_s, exception: false))
          end

          def list(choices)
            with_labels(choices.includes(:account, :expense_account, :chosen_by).to_a)
          end

          def with_labels(choices)
            labels = ::Books::ChoiceLabels.new(current_company, choices.map(&:choice_key))
            choices.map do |choice|
              ::Books::AccountChoices.json(choice).merge(label: labels.label(choice.choice_key),
                treatments: ::Books::ChoiceRules.treatments_for(choice.choice_key).to_a.index_with { |key| ::Books::ChoiceRules::TREATMENTS[key] })
            end
          end
        end
      end
    end
  end
end
