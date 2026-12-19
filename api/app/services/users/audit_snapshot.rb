# frozen_string_literal: true

module Users
  # Canonical security audit snapshot of a User record shared across
  # UsersController and TaxStaffAccess::GrantService so before/after values
  # stay identical regardless of which workflow mutates the user.
  module AuditSnapshot
    module_function

    def call(user, assigned_company_ids: nil)
      ids = assigned_company_ids.nil? ? current_assignment_ids_for(user) : Array(assigned_company_ids)
      {
        "id" => user.id,
        "name" => user.name,
        "email" => user.email,
        "role" => user.role,
        "client_access_level" => (user.client_access_level if user.client?),
        "active" => user.active,
        "platform_owner" => user.platform_owner?,
        "invitation_status" => user.invitation_status,
        "invited_at" => user.invited_at&.iso8601,
        "assigned_company_ids" => ids.map(&:to_i).sort
      }
    end

    def changed_fields(before_values, after_values)
      (before_values.keys | after_values.keys).select do |field|
        before_values[field] != after_values[field]
      end
    end

    def current_assignment_ids_for(user)
      if user.association(:company_assignments).loaded?
        user.company_assignments.reject(&:expired?).map(&:company_id)
      else
        user.company_assignments.active_access.pluck(:company_id)
      end
    end
  end
end
