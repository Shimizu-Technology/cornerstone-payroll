# frozen_string_literal: true

module HrOffboarding
  APP_ACCESS_COPY = "App access changes to former-employee access (pay stubs and tax forms for the retention period); unused invites are cancelled."
  module_function

  def seed!(employee, event, switch)
    options = CompanyHrTaskOption.where(company_id: employee.company_id, task_key: %w[property_return support_order_notice]).index_by(&:task_key)
    app_access = seed_task(employee, event, switch, "employee_app_access")
    if employee.employee_account_links.where(company_id: employee.company_id, status: %w[active invited])
        .where(created_at: ..event.created_at).none?
      auto_complete(app_access)
    end

    if portal_user?(employee)
      seed_task(employee, event, switch, "client_portal_access")
    end

    property = options["property_return"]
    if property&.items.present?
      task = seed_task(employee, event, switch, "property_return")
      task.update!(instructions: property.items.map { |item| "• #{item}" }.join("\n"))
    end

    # The credentials track gates reminder eligibility on active employment.
    # This records the end of eligibility for this employment span.
    auto_complete(seed_task(employee, event, switch, "credential_cleanup"))

    if support_order?(employee)
      seed_task(employee, event, switch, "support_order_notice", owner_party: options["support_order_notice"]&.owner_party)
    end

    seed_task(employee, event, switch, "personal_contact_on_file")
  end

  def seed_task(employee, event, switch, key, owner_party: nil)
    HrTaskWriter.seed!(employee: employee, task_key: key, source_type: "status_event", source_id: event.id,
      module_switch_id: switch.id, owner_party: owner_party)
  end

  def auto_complete(task)
    return unless task.open?

    HrTaskWriter.complete!(task: task, actor: nil)
  end

  def portal_user?(employee)
    users = User.active.where(role: "client", organization_id: employee.company.organization_id,
      id: CompanyAssignment.active_access.where(company_id: employee.company_id).select(:user_id))
    users.any? { |user| EmployeeProfileIdentity.strong_own_record_for_client_managed?(employee, user) }
  end

  def support_order?(employee)
    employee.employee_deductions.active.where(company_id: employee.company_id)
      .joins(:deduction_type).merge(DeductionType.active.where(company_id: employee.company_id, sub_category: %w[child_support garnishment]))
      .exists?
  end

  # Reminder jobs can use this at selection and again before authorizing a send.
  def credential_reminders_allowed?(employee)
    employee.active?
  end
end
