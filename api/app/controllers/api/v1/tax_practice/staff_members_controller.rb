# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The firm's active Tax staff directory, for every Tax staff role, so
      # preparer and reviewer pickers can offer any colleague without a
      # Payroll admin endpoint. Each row is only id, name and tax_role, read
      # uncached through tax_staff_grant_lookup so a revoked grant drops off
      # on the next request.
      class StaffMembersController < BaseController
        # GET /api/v1/tax_practice/staff_members
        def index
          rows = ActiveRecord::Base.uncached do
            User.active
              .where(organization_id: tax_organization.id)
              .joins(ActiveRecord::Base.sanitize_sql_array(
                [ "CROSS JOIN LATERAL tax_staff_grant_lookup(users.id, ?) AS tax_grant", tax_organization.id ]
              ))
              .order(Arel.sql("LOWER(users.name), users.id"))
              .pluck(:id, :name, Arel.sql("tax_grant.tax_role"))
          end
          tax_audit("read", resource_type: "TaxStaffAccessGrant", metadata: { result_count: rows.size })
          render json: { staff_members: rows.map { |id, name, tax_role| { id: id, name: name, tax_role: tax_role } } }
        end
      end
    end
  end
end
