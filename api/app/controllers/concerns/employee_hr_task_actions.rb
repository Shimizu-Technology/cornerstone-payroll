# frozen_string_literal: true

module EmployeeHrTaskActions
  extend ActiveSupport::Concern

  included do
    before_action :load_hr_employee!
    rescue_from ActiveRecord::RecordNotFound do
      render json: { error: "Checklist or task unavailable" }, status: :not_found
    end
    rescue_from ModuleSwitch::Off do
      if action_name == "update"
        render json: { code: "hr_checklist_off",
          error: "This checklist was turned off for this client while you were editing. Your change wasn't saved. Reload to see the current state." },
          status: :not_found
      else
        render json: { error: "Checklist or task unavailable" }, status: :not_found
      end
    end
    rescue_from HrTaskWriter::Conflict do |error|
      render json: { error: error.message }, status: :conflict
    end
    rescue_from ModuleSwitch::Forbidden do |error|
      render json: { error: error.message }, status: :forbidden
    end
    rescue_from ActiveRecord::RecordInvalid do |error|
      render json: { error: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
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
    digital = latest[W4HrTasks::KEY]
    general_visible = parent && (!client_audience? || (parent.open? && latest["hr.checklists.client_view"]&.open?))
    return head :no_content unless general_visible || digital&.open?

    tasks = hr_employee_tasks.includes(:module_switch).order(created_at: :desc, id: :asc)
    w4_keys = [ W4HrTasks::COMPLETE, W4HrTasks::COPY ]
    tasks = tasks.where(task_key: w4_keys) unless general_visible
    tasks = tasks.where.not(task_key: w4_keys) unless digital&.open?
    if client_audience?
      tasks = tasks.where.not(task_key: W4HrTasks::COPY).or(tasks.where(task_key: W4HrTasks::COPY, owner_party: "client"))
      tasks = tasks.where(module_switch_id: switches.where(key: latest.values.select(&:open?).map(&:key)).select(:id))
    end

    if params.key?(:report_roster_for)
      roster_task_id = params[:report_roster_for]
      raise ActiveRecord::RecordNotFound unless roster_task_id.is_a?(String) && roster_task_id.match?(/\A[1-9]\d{0,18}\z/)

      task = tasks.where(task_key: NewHireReportTracking::TASK_KEY, status: "open").find(roster_task_id)
      active = latest[HrComplianceTasks::CSED_KEY]
      raise ModuleSwitch::Off unless parent.open? && HrTaskWriter.active?(task, active)
      if Current.view_as_grant || (client_audience? && (current_user.client_viewer? || task.owner_party != "client"))
        raise ModuleSwitch::Forbidden, "You cannot record this submission"
      end

      return render json: { roster: NewHireReportTracking.roster(task, active, staff: !client_audience?) }
    end

    render json: {
      turned_off_at: (parent&.turned_off_at unless digital&.open?),
      tasks: tasks.map do |task|
        active = (task.task_key.in?(w4_keys) || parent&.open?) && HrTaskWriter.active?(task, latest[task.module_switch.key])
        task_json(task, active: active)
      end
    }
  end

  def update
    unless params[:lock_version].is_a?(Integer) && params[:lock_version] >= 0
      raise HrTaskWriter::Invalid, "A checklist version is required"
    end

    EmployeeHrTask.transaction do
      Company.lock.find(current_company_id)
      revalidate_hr_write!
      task = hr_employee_tasks.find(params[:id])
      key = task.task_key == W4HrTasks::COPY ? W4HrTasks::KEY : HrTaskSources::KEY
      ModuleSwitch.with_open!(current_company, key) do
        raise ModuleSwitch::Forbidden, "This task is completed when a W-4 is applied" if task.task_key == W4HrTasks::COMPLETE

        authorize_hr_change!(task)
        if HrComplianceTasks.family_for(task)
          update_compliance!(task)
        else
          HrTaskWriter.complete!(task: task, actor: current_user, status: params[:status],
            note: params[:note], lock_version: params[:lock_version])
        end
        render json: task_json(task, active: true)
      end
    end
  end

  private

  def update_compliance!(task)
    key = HrComplianceTasks.family_for(task)
    ModuleSwitch.with_open!(current_company, key) do |switch|
      HrTaskWriter.assert_active!(task, switch)

      task.lock!
      raise HrTaskWriter::Conflict, "This task changed. Reload the checklist and try again." if task.lock_version != params[:lock_version]

      input = params[:compliance]
      if input.is_a?(ActionController::Parameters)
        Current.prevent_view_as_side_effects!
        HrComplianceTasks.handling(task).save!(task, input, current_user, switch, staff: !client_audience?)
        task.touch
        AuditLog.record!(user: current_user, company_id: current_company_id, organization_id: current_company.organization_id,
          action: "hr_compliance#record", record_type: "EmployeeHrTask", record_id: task.id, event_category: "configuration",
          metadata: { task_key: task.task_key, status: task.status })
      elsif !client_audience? && key == HrComplianceTasks::I9_KEY && params[:status] == "waived"
        HrTaskWriter.complete!(task: task, actor: current_user, note: params[:note], status: "waived")
      else
        raise HrTaskWriter::Invalid, "Use the paperwork fields to record this task"
      end
    end
  end

  def load_hr_employee!
    skip_default_audit_log!
    response.headers["Cache-Control"] = "private, no-store"
    @hr_employee = Employee.where(company_id: current_company_id).find(params[:employee_id])
  end

  def hr_employee_tasks
    tasks = EmployeeHrTask.where(company_id: current_company_id, employee_id: @hr_employee.id)
    HrComplianceTasks.exclude_non_hire_tasks(tasks, current_company_id)
  end

  # How a done "Complete your W-4" was completed: the newest form received
  # (signed online or on paper), so the checklist never calls an online
  # signature paper.
  def w4_completion(task)
    election = @hr_employee.employee_w4_elections.where(source: EmployeeW4Election::RECEIPT_REQUIRED_SOURCES)
      .includes(:employee_w4_signature).order(created_at: :desc, id: :desc).first
    return {} unless election

    { completed_via: W4SigningChannel.for_election(election), completed_signed_on: election.w4_signed_on&.iso8601 }
  end

  def task_json(task, active:)
    definition = HrTaskCatalog.fetch(task.task_key)
    status_only = client_audience? && task.owner_party != "client"
    payload = {
      id: task.id, label: definition.label, task_key: task.task_key, lifecycle_kind: task.lifecycle_kind,
      owner_party: task.owner_party, status: task.status, completed_on: task.completed_on,
      writable: active && task.open? && task.task_key != W4HrTasks::COMPLETE && !Current.view_as_grant &&
        (!client_audience? || (!current_user.client_viewer? && !status_only)),
      lock_version: task.lock_version, activation_ended_on: task.module_switch.turned_off_at
    }
    payload[:description] = HrOffboarding::APP_ACCESS_COPY if task.task_key == "employee_app_access"
    payload.merge!(w4_completion(task)) if task.task_key == W4HrTasks::COMPLETE && task.status == "done"
    unless status_only
      payload.merge!(due_on: task.due_on, due_basis: task.due_basis, note: task.note, instructions: task.instructions)
      if HrComplianceTasks.family_for(task)
        payload[:compliance] = HrComplianceTasks.handling(task).payload(task, staff: !client_audience?)
        permitted = !client_audience? || (!current_user.client_viewer? &&
          !(task.task_key == "i9_section_2" && payload.dig(:compliance, :form_choice).nil?))
        permitted = false if task.task_key == "i9_reverification" && !task.open?
        payload[:writable] = active && payload[:compliance].present? && !Current.view_as_grant && permitted
      end
    end
    payload
  end
end
