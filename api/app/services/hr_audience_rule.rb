# frozen_string_literal: true

module HrAudienceRule
  class Invalid < StandardError; end

  POLICY_SCOPES = %w[all_active employment_types departments job_roles].freeze
  CREDENTIAL_SCOPES = (%w[assigned_only] + POLICY_SCOPES).freeze

  module_function

  def normalize!(raw, company:, allow_assigned_only: false)
    allowed = allow_assigned_only ? CREDENTIAL_SCOPES : POLICY_SCOPES
    data = case raw
    when ActionController::Parameters then raw.to_unsafe_h
    when Hash then raw
    else raise Invalid, "Audience rule must be an object"
    end.deep_stringify_keys

    scope = data["scope"].to_s
    raise Invalid, "Choose a valid audience scope" unless allowed.include?(scope)

    case scope
    when "all_active", "assigned_only"
      { "scope" => scope }
    when "employment_types"
      types = Array(data["employment_types"]).map(&:to_s).uniq
      if types.empty? || (types - Employee::EMPLOYMENT_TYPES).any?
        raise Invalid, "Choose at least one valid employment type"
      end

      { "scope" => scope, "employment_types" => types.sort }
    when "departments"
      ids = positive_integer_ids!(data["department_ids"], "department")
      valid_ids = Department.where(company_id: company.id, id: ids).pluck(:id)
      raise Invalid, "Selected departments must belong to this company" unless valid_ids.size == ids.size

      { "scope" => scope, "department_ids" => ids.sort }
    when "job_roles"
      ids = positive_integer_ids!(data["company_job_role_ids"], "job role")
      valid_ids = CompanyJobRole.where(company_id: company.id, id: ids).pluck(:id)
      raise Invalid, "Selected job roles must belong to this company" unless valid_ids.size == ids.size

      { "scope" => scope, "company_job_role_ids" => ids.sort }
    end
  end

  def employees_scope(company_id, rule)
    rule = (rule || {}).stringify_keys
    base = Employee.where(company_id: company_id, status: "active")
    case rule["scope"]
    when "all_active"
      base
    when "employment_types"
      base.where(employment_type: Array(rule["employment_types"]))
    when "departments"
      base.where(department_id: Array(rule["department_ids"]))
    when "job_roles"
      base.where(company_job_role_id: Array(rule["company_job_role_ids"]))
    else
      base.none
    end
  end

  def matches?(employee, rule)
    return false unless employee&.status == "active"

    rule = (rule || {}).stringify_keys
    case rule["scope"]
    when "all_active"
      true
    when "employment_types"
      Array(rule["employment_types"]).include?(employee.employment_type)
    when "departments"
      employee.department_id.present? && Array(rule["department_ids"]).map(&:to_i).include?(employee.department_id)
    when "job_roles"
      employee.company_job_role_id.present? && Array(rule["company_job_role_ids"]).map(&:to_i).include?(employee.company_job_role_id)
    else
      false
    end
  end

  def positive_integer_ids!(raw, label)
    ids = Array(raw).map do |value|
      int = if value.is_a?(Integer)
        value
      elsif value.is_a?(String) && value.match?(/\A\d+\z/)
        Integer(value, 10)
      else
        raise ArgumentError
      end
      raise Invalid, "Choose valid #{label} IDs" unless int.positive?

      int
    end.uniq
    raise Invalid, "Choose at least one #{label}" if ids.empty?

    ids
  rescue ArgumentError, TypeError
    raise Invalid, "Choose valid #{label} IDs"
  end
end
