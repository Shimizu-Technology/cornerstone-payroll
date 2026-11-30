# frozen_string_literal: true

module EmployeePolicyActions
  extend ActiveSupport::Concern

  included do
    before_action :load_policy_employee!
    rescue_from ModuleSwitch::Off, ActiveRecord::RecordNotFound do
      render json: { error: "Policy or acknowledgment unavailable" }, status: :not_found
    end
    rescue_from CompanyPolicies::Manager::Forbidden do |error|
      render json: { error: error.message }, status: :forbidden
    end
    rescue_from CompanyPolicies::Manager::Conflict do |error|
      render json: { error: error.message }, status: :conflict
    end
    rescue_from CompanyPolicies::Manager::Invalid do |error|
      render json: { error: error.message }, status: :unprocessable_entity
    end
  end

  def index
    state = employee_policy_switch_state
    return head :no_content unless state

    policies = CompanyPolicy.where(company_id: current_company_id).includes(:versions).order(:title, :id).to_a
    acks = PolicyAcknowledgment.where(company_id: current_company_id, employee_id: @policy_employee.id)
      .includes(:company_policy_version)
      .order(acknowledged_on: :desc, id: :desc)
      .to_a
    acks_by_policy = acks.group_by { |ack| ack.company_policy_version.company_policy_id }
    recorder_names = lookup_recorder_names(acks.map(&:recorded_by_id).uniq)

    relevant = policies.select do |policy|
      (policy.active? && HrAudienceRule.matches?(@policy_employee, policy.audience_rule)) ||
        acks_by_policy.key?(policy.id)
    end

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      guam_today: PayrollBusinessClock.today.iso8601,
      policies: relevant.map do |policy|
        serialize_employee_policy(
          policy,
          policy_acks: acks_by_policy.fetch(policy.id, []),
          active_switch: state[:active],
          recorder_names: recorder_names
        )
      end
    }
  end

  def create_acknowledgment
    ack = CompanyPolicies::Manager.record_acknowledgment!(
      employee: @policy_employee,
      actor: current_user,
      version_id: params[:company_policy_version_id],
      acknowledged_on: params[:acknowledged_on],
      paper_location: params[:paper_location],
      note: params[:note],
      client_audience: client_audience?
    ) { revalidate_policy_write! }

    recorder_names = { current_user.id => current_user.name }
    render json: serialize_acknowledgment(ack, recorder_names: recorder_names, status_only: false),
      status: :created
  end

  private

  def load_policy_employee!
    skip_default_audit_log!
    response.headers["Cache-Control"] = "private, no-store"
    @policy_employee = Employee.where(company_id: current_company_id).find(params[:employee_id])
  end

  def employee_policy_switch_state
    return nil if current_company.practice_copy?

    latest = CompanyModuleSwitch.where(company_id: current_company_id, key: [ "hr.policies", "hr.checklists.client_view" ])
      .select("DISTINCT ON (key) company_module_switches.*")
      .order(:key, id: :desc)
      .index_by(&:key)
    policies_switch = latest["hr.policies"]
    return nil unless policies_switch
    return nil if client_audience? && !(policies_switch.open? && latest["hr.checklists.client_view"]&.open?)

    { active: policies_switch.open?, turned_off_at: policies_switch.turned_off_at }
  end

  def lookup_recorder_names(user_ids)
    return {} if user_ids.empty?

    scope = User.where(id: user_ids)
    scope = scope.where(role: "client") if client_audience?
    scope.pluck(:id, :name).to_h
  end

  def resolve_current_acknowledgment(policy, latest, policy_acks)
    return nil unless latest

    satisfying_ids = policy.satisfying_version_ids_for(latest).to_set
    policy_acks
      .select { |ack| satisfying_ids.include?(ack.company_policy_version_id) }
      .max_by { |ack| [ ack.company_policy_version.version_number, ack.id ] }
  end

  def serialize_employee_policy(policy, policy_acks:, active_switch:, recorder_names:)
    if client_audience?
      serialize_client_employee_policy(
        policy, policy_acks: policy_acks, active_switch: active_switch, recorder_names: recorder_names
      )
    else
      serialize_staff_employee_policy(
        policy, policy_acks: policy_acks, active_switch: active_switch, recorder_names: recorder_names
      )
    end
  end

  def serialize_staff_employee_policy(policy, policy_acks:, active_switch:, recorder_names:)
    latest = policy.latest_version
    current_ack = resolve_current_acknowledgment(policy, latest, policy_acks)
    writable = active_switch && policy.active? && latest.present? && current_ack.nil? && !Current.view_as_grant

    {
      id: policy.id,
      title: policy.title,
      owner_party: policy.owner_party,
      status: policy.status,
      status_only: false,
      writable: writable,
      latest_version: latest && {
        id: latest.id,
        version_number: latest.version_number,
        version_label: latest.version_label,
        effective_on: latest.effective_on,
        summary: latest.summary,
        master_copy_location: latest.master_copy_location,
        published_at: latest.published_at,
        requires_reacknowledgment: latest.requires_reacknowledgment
      },
      current_acknowledgment: serialize_acknowledgment(current_ack, recorder_names: recorder_names, status_only: false),
      acknowledgments: policy_acks.map { |ack| serialize_acknowledgment(ack, recorder_names: recorder_names, status_only: false) }
    }
  end

  def serialize_client_employee_policy(policy, policy_acks:, active_switch:, recorder_names:)
    latest = policy.latest_version
    current_ack = resolve_current_acknowledgment(policy, latest, policy_acks)
    status_only = policy.owner_party != "client"
    writable = active_switch && policy.active? && latest.present? && current_ack.nil? &&
      !Current.view_as_grant && !current_user.client_viewer? && !status_only

    latest_payload = if latest
      base = {
        id: latest.id,
        version_number: latest.version_number,
        version_label: latest.version_label,
        effective_on: latest.effective_on,
        published_at: latest.published_at,
        requires_reacknowledgment: latest.requires_reacknowledgment
      }
      unless status_only
        base[:summary] = latest.summary
        base[:master_copy_location] = latest.master_copy_location
      end
      base
    end

    {
      id: policy.id,
      title: policy.title,
      owner_party: policy.owner_party,
      status: policy.status,
      status_only: status_only,
      writable: writable,
      latest_version: latest_payload,
      current_acknowledgment: serialize_acknowledgment(current_ack, recorder_names: recorder_names, status_only: status_only),
      acknowledgments: policy_acks.map { |ack| serialize_acknowledgment(ack, recorder_names: recorder_names, status_only: status_only) }
    }
  end

  def serialize_acknowledgment(ack, recorder_names:, status_only:)
    return nil unless ack

    payload = {
      id: ack.id,
      company_policy_version_id: ack.company_policy_version_id,
      version_label: ack.company_policy_version.version_label,
      method: ack.method,
      acknowledged_on: ack.acknowledged_on
    }
    unless status_only
      payload[:paper_location] = ack.paper_location
      payload[:note] = ack.note
      payload[:recorded_by_name] = recorder_names[ack.recorded_by_id] if !client_audience? || recorder_names.key?(ack.recorded_by_id)
    end
    payload
  end
end
