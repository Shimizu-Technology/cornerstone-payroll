# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Books
        class AccountsController < BaseController
          def index
            accounts = BooksAccount.where(company_id: current_company.id).order(Arel.sql("lower(name)"), :id)
            render json: { accounts: accounts.map { |account| ::Books::Accounts.json(account) }, types: BooksAccount::TYPES }
          end

          def create
            account = ::Books::Accounts.create!(user: current_user, company: current_company, attrs: account_params)
            render json: { account: ::Books::Accounts.json(account) }, status: :created
          end

          def update
            account = ::Books::Accounts.update!(user: current_user, company: current_company, id: params[:id],
              attrs: account_params, expected_lock_version: params[:lock_version])
            render json: { account: ::Books::Accounts.json(account) }
          end

          private

          def account_params
            params.permit(:name, :number, :account_type, :active)
          end
        end
      end
    end
  end
end
