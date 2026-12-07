# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # The supervisor's companies with the phone clock on, and where their own
      # employee view opens. Needs no current company, so it lists an empty
      # workspace instead of refusing when nothing is switched on yet.
      class ContextController < BaseController
        skip_before_action :require_supervisor_company!, :require_phone_clock!

        def show
          companies = Company.where(id: current_user.supervisor_company_ids).order(:name).to_a
          enabled_ids = ModuleSwitch.enabled_company_ids(companies, Timekeeping::PhoneClock::SWITCH_KEY).to_set
          render json: {
            user: { id: current_user.id, name: current_user.name, email: current_user.email },
            companies: companies.select { |company| enabled_ids.include?(company.id) }.map do |company|
              { id: company.id, name: company.name, demo: company.demo? }
            end,
            employee_app_url: employee_app_url
          }
        end

        private

        def rls_system_reason
          "List a time supervisor's assigned companies and their own employee links"
        end

        def employee_app_url
          companies = current_user.employee_account_links.portal_eligible.includes(company: :organization).filter_map do |link|
            link.company if link.portal_enabled? && EmployeeLinks.demo_boundary_allows?(current_user, link.company)
          end.uniq
          EmployeeLinks::AppUrl.origin_for(companies.first) if companies.one?
        end
      end
    end
  end
end
