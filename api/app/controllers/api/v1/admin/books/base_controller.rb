# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Books
        # Books step 1, part B1: a client's accounts, its account choices and
        # its payroll entries. Every endpoint answers 403 module_off while
        # payroll.accounting_entries is off, and only the client's own firm
        # gets in, whatever else a person may see. Writes check both again
        # under lock (::Books::Write).
        class BaseController < Api::V1::Admin::BaseController
          OFF_MESSAGE = "Payroll accounting entries are off for this client."

          rescue_from ModuleSwitch::Off do
            render json: { code: "module_off", error: OFF_MESSAGE }, status: :forbidden
          end
          rescue_from ::Books::Write::Invalid do |error|
            render json: { error: error.message }, status: :unprocessable_entity
          end
          rescue_from ::Books::Exports::PayrollChanged do |error|
            render json: { error: error.message, code: "payroll_changed", entries: error.entries }, status: :unprocessable_entity
          end
          rescue_from ::Books::Write::Conflict do |error|
            render json: { error: error.message }, status: :conflict
          end
          rescue_from ::Books::Exports::AlreadyExported do |error|
            render json: { error: error.message, code: "already_exported", entries: error.entries }, status: :conflict
          end
          rescue_from ::Books::SignOff::ImportedWarning do |error|
            render json: {
              error: error.message,
              code: error.code,
              journal_number: error.journal_number,
              export_status: error.export_status
            }, status: :conflict
          end
          rescue_from ::Books::Write::Stale do |error|
            render json: { error: error.message, code: "stale" }, status: :conflict
          end
          rescue_from ::Books::Write::Forbidden do |error|
            render json: { error: error.message }, status: :forbidden
          end
          rescue_from ActiveRecord::RecordNotFound do
            render json: { error: "That record could not be found." }, status: :not_found
          end

          before_action :require_books_access!
          # Each change writes its own entry, in the same transaction.
          before_action :skip_default_audit_log!

          private

          def require_books_access!
            return render json: { error: "Select a client first." }, status: :unprocessable_entity unless current_company
            unless ::Books::Access.find(user: current_user, company_id: current_company.id)
              return render json: { error: "You do not have access to this client's accounting entries." }, status: :forbidden
            end
            return if ModuleSwitch.on?(current_company, ::Books::Write::KEY)

            raise ModuleSwitch::Off, OFF_MESSAGE
          end
        end
      end
    end
  end
end
