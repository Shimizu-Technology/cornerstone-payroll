# frozen_string_literal: true

module EmployeeHrTaskActions
  extend ActiveSupport::Concern

  included do
    before_action :load_hr_employee!
    rescue_from ModuleSwitch::Off, ActiveRecord::RecordNotFound do
      render json: { error: "Checklist or task unavailable" }, status: :not_found
    end
    rescue_from HrTaskWriter::Conflict do |error|
      render json: { error: error.message }, status: :conflict
    end
    rescue_from HrTaskWriter::Invalid do |error|
      render json: { error: error.message }, status: :unprocessable_entity
    end
  end

  def index
    return head :no_content if current_company.practice_copy?

    switches = CompanyModuleSwitch.where(company_id: current_company_id)
    latest = switches.select("DISTINCT ON (key) company_module_switches.*").order(:key, id: :desc).index_by(&:key)
    parent = latest[HrTaskSources::KEY]
    return head :no_content unless parent
    return head :no_content if client_audience? && !(parent.open? && latest["hr.checklists.client_view"]&.open?)

    tasks = hr_employee_tasks.includes(:module_switch).order(created_at: :desc, id: :asc)
    if client_audience?
      tasks = tasks.where(module_switch_id: switches.where(key: latest.values.select(&:open?).map(&:key)).select(:id))
    end

    render json: {
      turned_off_at: parent.turned_off_at,
      tasks: tasks.map { |task| task_json(task, active: latest[task.module_switch.key]&.id == task.module_switch_id && task.module_switch.open?) }
    }
  end

  def update
    unless params[:lock_version].is_a?(Integer) && params[:lock_version] >= 0
      raise HrTaskWriter::Invalid, "A checklist version is required"
    end

    EmployeeHrTask.transaction do
      Company.lock.find(current_company_id)
      revalidate_hr_write!
      ModuleSwitch.with_open!(current_company, HrTaskSources::KEY) do
        task = hr_employee_tasks.find(params[:id])
        authorize_hr_change!(task)
        HrTaskWriter.complete!(task: task, actor: current_user, status: params[:status],
          note: params[:note], lock_version: params[:lock_version])
        render json: task_json(task, active: true)
      end
    end
  end

  private

  def load_hr_employee!
    skip_default_audit_log!
    response.headers["Cache-Control"] = "private, no-store"
    @hr_employee = Employee.where(company_id: current_company_id).find(params[:employee_id])
  end

  def hr_employee_tasks
    EmployeeHrTask.where(company_id: current_company_id, employee_id: @hr_employee.id)
  end

  def task_json(task, active:)
    definition = HrTaskCatalog.fetch(task.task_key)
    status_only = client_audience? && task.owner_party != "client"
    payload = {
      id: task.id, label: definition.label, task_key: task.task_key, lifecycle_kind: task.lifecycle_kind,
      owner_party: task.owner_party, status: task.status, completed_on: task.completed_on,
      writable: active && task.open? && !Current.view_as_grant &&
        (!client_audience? || (!current_user.client_viewer? && !status_only)),
      lock_version: task.lock_version, activation_ended_on: task.module_switch.turned_off_at
    }
    payload[:description] = HrOffboarding::APP_ACCESS_COPY if task.task_key == "employee_app_access"
    payload.merge!(due_on: task.due_on, due_basis: task.due_basis, note: task.note, instructions: task.instructions) unless status_only
    payload
  end
end
